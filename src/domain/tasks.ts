import { randomBytes } from "node:crypto";
import { DateTime } from "luxon";
import type pg from "pg";
import type { z } from "zod";
import type { Clock } from "../clock.ts";
import type { Database, Queryable } from "../db/db.ts";
import { ConflictError, ForbiddenError, NotFoundError, ValidationError } from "./errors.ts";
import { notifyLive } from "./feed.ts";
import {
  addDays,
  isDate,
  local,
  type Moment,
  momentStart,
  momentToColumns,
  toMoment,
  ZONE,
} from "./time.ts";
import {
  type ActivityEntry,
  type Actor,
  type ActorInput,
  AnswerQuestionInput,
  AskQuestionInput,
  AttachInput,
  type Attachment,
  activityFromRow,
  CheckpointInput,
  CLOSED_STATES,
  type ClaimInput,
  CloseInput,
  CompleteInput,
  CreateTaskInput,
  DEFAULT_PRIORITY,
  DetachInput,
  MAX_ATTACHMENTS,
  MAX_EXTERNAL_KEYS,
  MergeInput,
  normalizeArea,
  normalizeQuestionOptions,
  type OffsetRule,
  type Principal,
  type Priority,
  priorityFromRank,
  priorityRank,
  splitAreaTag,
  type Task,
  taskFromRow,
  UpdateTaskInput,
} from "./types.ts";
import { areaFilter, assess, inAreas } from "./views.ts";

export function newId(): string {
  const alphabet = "abcdefghjkmnpqrstuvwxyz23456789";
  const bytes = randomBytes(8);
  let s = "";
  for (const b of bytes) s += alphabet[b % alphabet.length];
  return s;
}

/** SQL predicate: may this principal see task alias `t`? `$n` must bind principal.userId. */
/**
 * A task's open or waiting parts, as a select-list column. Wherever availability is assessed
 * from rows (Now, queues, claiming, dispatch), select this too, or a parent whose parts are
 * still open would look available.
 */
export function openPartsSql(alias: string): string {
  return `(SELECT count(*) FROM tasks k
    WHERE k.parent_id = ${alias}.id AND k.state IN ('open', 'waiting'))::int AS open_parts`;
}

/**
 * The parent's title and deadline, as select-list columns, when the principal may see the
 * parent. `$n` must bind principal.userId. A part with no deadline of its own is ordered by its
 * parent's, so wherever Now or a queue ranks rows, select this too.
 */
export function parentSql(alias: string, param: number): string {
  const parent = (col: string) =>
    `(SELECT pt.${col} FROM tasks pt WHERE pt.id = ${alias}.parent_id AND ${visibleSql("pt", param)})`;
  return `${parent("title")} AS parent_title, ${parent("deadline_date")} AS parent_deadline_date,
    ${parent("deadline_at")} AS parent_deadline_at`;
}

export function visibleSql(alias: string, param: number): string {
  return `(${alias}.visibility = 'household' OR ${alias}.owner_id = $${param}::text)`;
}

/**
 * Every column of task alias `t`, for a row the principal is shown: a shared task's parent or
 * merge target may be private, so its id is null unless the principal may see that task. (pg
 * keeps the last column of a repeated name.) Never select this for a row that is written back:
 * it would erase the hidden link. `$n` must bind principal.userId.
 */
export function shownTaskSql(alias: string, param: number): string {
  const link = (col: string) =>
    `(SELECT l.id FROM tasks l WHERE l.id = ${alias}.${col} AND ${visibleSql("l", param)}) AS ${col}`;
  return `${alias}.*, ${link("parent_id")}, ${link("merged_into")}`;
}

/**
 * The same for the `data` of activity and feed rows, which records those ids when a task is
 * merged or changes parent: null out the ones naming a task the principal may not see.
 */
export async function hideLinks(
  db: Database,
  p: Principal,
  rows: pg.QueryResultRow[],
): Promise<void> {
  const links = rows
    .flatMap(({ data }) => {
      const changes = data.changes as { parent_id?: Record<string, unknown> } | undefined;
      const parent = changes?.parent_id ?? {};
      return [
        { holder: data, key: "merged_into" },
        { holder: parent, key: "from" },
        { holder: parent, key: "to" },
      ];
    })
    .filter(({ holder, key }) => holder[key]);
  if (!links.length) return;
  const r = await db.query<{ id: string }>(
    `SELECT id FROM tasks t WHERE id = ANY($1::text[]) AND ${visibleSql("t", 2)}`,
    [links.map(({ holder, key }) => holder[key]), p.userId],
  );
  const visible = new Set<unknown>(r.rows.map((row) => row.id));
  for (const { holder, key } of links) if (!visible.has(holder[key])) holder[key] = null;
}

/**
 * SQL select item `claim_priority`: the rank of the priority the person an agent acts for
 * (bound as `$n`) gave task alias `t`, P1 when they gave none. Agents claim in this order. A
 * subquery rather than a join, so a FOR UPDATE alongside it locks only the task row.
 */
export function claimPrioritySql(alias: string, param: number): string {
  return `COALESCE((SELECT a.priority FROM attention a
    WHERE a.user_id = $${param}::text AND a.task_id = ${alias}.id), ${priorityRank(DEFAULT_PRIORITY)}) AS claim_priority`;
}

/** Enough of another task to name and link it. */
export interface TaskRef {
  id: string;
  title: string;
  state: string;
}

export interface UserInfo {
  id: string;
  name: string;
  email: string;
}

const TASK_COLUMNS = [
  "title",
  "brief",
  "next_action",
  "done_means",
  "owner_id",
  "visibility",
  "actor_kind",
  "actor_user",
  "actor_agent",
  "actor_since",
  "state",
  "close_reason",
  "closed_at",
  "waiting_kind",
  "waiting_for",
  "waiting_task_id",
  "waiting_since",
  "follow_up_date",
  "follow_up_at",
  "available_from_date",
  "available_from_at",
  "available_rule",
  "target_date",
  "target_at",
  "target_rule",
  "deadline_date",
  "deadline_at",
  "expires_date",
  "expires_at",
  "area",
  "parent_id",
  "merged_into",
  "external_keys",
  "requires",
  "prefers",
  "recurrence",
  "attachments",
  "question",
  "last_done_at",
  "last_skip_at",
  "claim_id",
  "claim_agent",
  "claim_user",
  "claim_expires_at",
  "claim_side_effects",
  "revision",
  "updated_at",
] as const;

function taskColumns(t: Task): unknown[] {
  const [fuDate, fuAt] = momentToColumns(t.waiting?.follow_up ?? null);
  const [afDate, afAt] = momentToColumns(t.available_from);
  const [tDate, tAt] = momentToColumns(t.target);
  const [dDate, dAt] = momentToColumns(t.deadline);
  const [eDate, eAt] = momentToColumns(t.expires);
  return [
    t.title,
    t.brief,
    t.next_action,
    t.done_means,
    t.owner,
    t.visibility,
    t.next_actor.kind,
    t.next_actor.kind === "user" ? t.next_actor.user : null,
    t.next_actor.kind === "agent" ? t.next_actor.agent : null,
    t.actor_since,
    t.state,
    t.close_reason,
    t.closed_at,
    t.waiting?.kind ?? null,
    t.waiting?.for ?? "",
    t.waiting?.task_id ?? null,
    t.waiting?.since ?? null,
    fuDate,
    fuAt,
    afDate,
    afAt,
    t.available_rule ? JSON.stringify(t.available_rule) : null,
    tDate,
    tAt,
    t.target_rule ? JSON.stringify(t.target_rule) : null,
    dDate,
    dAt,
    eDate,
    eAt,
    t.area,
    t.parent_id,
    t.merged_into,
    JSON.stringify(t.external_keys),
    t.requires,
    t.prefers,
    t.recurrence ? JSON.stringify(t.recurrence) : null,
    JSON.stringify(t.attachments),
    t.question ? JSON.stringify(t.question) : null,
    t.last_done_at,
    t.last_skip_at,
    t.claim?.id ?? null,
    t.claim?.agent ?? null,
    t.claim?.user ?? null,
    t.claim?.expires_at ?? null,
    t.claim?.side_effects ?? false,
    t.revision,
    t.updated_at,
  ];
}

export async function writeTask(c: Queryable, t: Task): Promise<void> {
  // Every way of bringing a task back passes through here, so none can keep an old merge link.
  if (!CLOSED_STATES.includes(t.state)) t.merged_into = null;
  const sets = TASK_COLUMNS.map((col, i) => `${col} = $${i + 2}`).join(", ");
  await c.query(`UPDATE tasks SET ${sets} WHERE id = $1`, [t.id, ...taskColumns(t)]);
}

async function insertTask(c: Queryable, t: Task): Promise<void> {
  const cols = ["id", "created_at", "created_by_user", "created_by_agent", ...TASK_COLUMNS];
  const values = [t.id, t.created_at, t.created_by.user, t.created_by.agent, ...taskColumns(t)];
  const ph = values.map((_, i) => `$${i + 1}`).join(", ");
  const r = await c.query<{ seq: number }>(
    `INSERT INTO tasks (${cols.join(", ")}) VALUES (${ph}) RETURNING seq`,
    values,
  );
  t.seq = r.rows[0]?.seq ?? 0;
}

export async function addActivity(
  c: Queryable,
  p: Principal | null,
  taskId: string,
  kind: string,
  body: string,
  now: Date,
  opts: { data?: Record<string, unknown>; happenedAt?: Date } = {},
): Promise<void> {
  await c.query(
    `INSERT INTO activity (task_id, kind, body, data, happened_at, recorded_at, author_user, author_agent)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
    [
      taskId,
      kind,
      body,
      JSON.stringify(opts.data ?? {}),
      opts.happenedAt ?? now,
      now,
      p?.userId ?? null,
      p?.agent ?? null,
    ],
  );
}

export async function addEvent(
  c: Queryable,
  p: Principal | null,
  type: string,
  ids: { taskId?: string; queueId?: string },
  now: Date,
  data: Record<string, unknown> = {},
): Promise<void> {
  // Serialise event writers until commit so seq order equals commit order; otherwise a feed
  // reader could see seq N+1 before a slower transaction commits N, and skip N forever.
  await c.query("SELECT pg_advisory_xact_lock(4242003)");
  // Stamp whose turn the task is as of this write (callers write the task before logging its
  // events), so readers can judge inbox membership as it was then, not as it is when they read.
  await c.query(
    `INSERT INTO events (type, task_id, queue_id, at, data, actor_user, actor_agent,
                         next_actor_kind, next_actor_user, next_actor_agent)
     SELECT $1, $2, $3, $4, $5, $6, $7, t.actor_kind, t.actor_user, t.actor_agent
     FROM (SELECT 1) one LEFT JOIN tasks t ON t.id = $2::text`,
    [
      type,
      ids.taskId ?? null,
      ids.queueId ?? null,
      now,
      JSON.stringify(data),
      p?.userId ?? null,
      p?.agent ?? null,
    ],
  );
  await notifyLive(c);
}

function sameJson(a: unknown, b: unknown): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

function applyExternalKeys(
  current: Record<string, string>,
  patch: Record<string, string | null>,
): Record<string, string> {
  const next: Record<string, string> = { ...current };
  for (const [k, v] of Object.entries(patch)) {
    if (v === null) delete next[k];
    else next[k] = v;
  }
  if (Object.keys(next).length > MAX_EXTERNAL_KEYS) {
    throw new ValidationError(`A task can have at most ${MAX_EXTERNAL_KEYS} external keys`);
  }
  return next;
}

export function actorLabel(a: Actor, users: UserInfo[]): string {
  if (a.kind === "anyone") return "anyone";
  if (a.kind === "agent") return `agent:${a.agent}`;
  return users.find((u) => u.id === a.user)?.name ?? a.user;
}

export function recomputeDerivedDates(t: Task): void {
  const anchorOf = (rule: OffsetRule): Moment | null =>
    rule.anchor === "deadline" ? t.deadline : t.expires;
  if (t.available_rule) {
    const a = anchorOf(t.available_rule);
    t.available_from = a ? addDays(a, t.available_rule.offset_days) : null;
  }
  if (t.target_rule) {
    const a = anchorOf(t.target_rule);
    t.target = a ? addDays(a, t.target_rule.offset_days) : null;
  }
}

/** A link a person can open: http(s) only, and no credentials baked into it. */
export function attachmentUrl(raw: string): URL {
  let url: URL;
  try {
    url = new URL(raw.trim());
  } catch {
    throw new ValidationError("That isn't a link. Paste the file's full address (https://...).");
  }
  if (url.protocol !== "https:" && url.protocol !== "http:") {
    throw new ValidationError("Attachments must be http(s) links");
  }
  if (url.username || url.password) {
    throw new ValidationError("Remove the username or password from the link");
  }
  return url;
}

/** A readable stand-in title when the adder gave none: the host and path, trimmed. */
function titleFromUrl(url: URL): string {
  let path = url.pathname === "/" ? "" : url.pathname;
  try {
    path = decodeURIComponent(path);
  } catch {
    // A malformed escape ("/%E9") is still a valid link; show the path as written.
  }
  const text = `${url.hostname}${path}`;
  return text.length > 80 ? `${text.slice(0, 79)}…` : text;
}

/** "Thursday" as a completion time means that day; record it at local noon. */
function completionInstant(m: Moment): Date {
  if (isDate(m)) return DateTime.fromISO(m.date, { zone: ZONE }).set({ hour: 12 }).toJSDate();
  return new Date(m.at);
}

export class TaskService {
  readonly db: Database;
  readonly clock: Clock;
  private readonly beforeAccess: () => Promise<void>;

  constructor(db: Database, clock: Clock, beforeAccess: () => Promise<void>) {
    this.db = db;
    this.clock = clock;
    this.beforeAccess = beforeAccess;
  }

  async users(): Promise<UserInfo[]> {
    return (await this.db.query<UserInfo>("SELECT id, name, email FROM users ORDER BY id")).rows;
  }

  async resolveActor(input: z.infer<typeof ActorInput>, p: Principal): Promise<Actor> {
    if (typeof input !== "string") {
      if (input.kind === "user") return this.resolveActor(input.user, p);
      if (input.kind === "agent") return this.resolveActor(`agent:${input.agent}`, p);
      return { kind: "anyone" };
    }
    const s = input.trim();
    const lower = s.toLowerCase();
    if (lower === "anyone" || lower === "anyone-capable") return { kind: "anyone" };
    if (lower === "me") {
      if (!p.userId) throw new ValidationError("A display token has no 'me'");
      return { kind: "user", user: p.userId };
    }
    if (lower.startsWith("agent:")) {
      const agent = s.slice(6).trim();
      if (!/^[a-zA-Z0-9_.-]{1,64}$/.test(agent)) throw new ValidationError(`Bad agent "${agent}"`);
      return { kind: "agent", agent };
    }
    const users = await this.users();
    const u = users.find(
      (x) => x.id === lower || x.name.toLowerCase() === lower || x.email.toLowerCase() === lower,
    );
    if (!u) {
      throw new ValidationError(
        `Unknown actor "${s}". Use "me", "anyone", "agent:<name>" or one of: ${users.map((x) => x.id).join(", ")}`,
      );
    }
    return { kind: "user", user: u.id };
  }

  private requireWriter(p: Principal): string {
    if (!p.canWrite || !p.userId) throw new ForbiddenError("This credential is read-only");
    return p.userId;
  }

  /**
   * Run a mutation in one transaction, replaying the stored result when the same principal
   * repeats an idempotency key.
   */
  async mutate<T>(
    p: Principal,
    idempotencyKey: string | undefined,
    body: (c: pg.PoolClient, now: Date) => Promise<T>,
  ): Promise<T> {
    this.requireWriter(p);
    await this.beforeAccess();
    const now = this.clock.now();
    return this.db.tx(async (c) => {
      if (idempotencyKey) {
        await c.query("SELECT pg_advisory_xact_lock(hashtext($1))", [
          `${p.key}\n${idempotencyKey}`,
        ]);
        const prior = await c.query<{ response: T }>(
          "SELECT response FROM idempotency WHERE principal = $1 AND key = $2",
          [p.key, idempotencyKey],
        );
        if (prior.rows[0]) return prior.rows[0].response;
      }
      const result = await body(c, now);
      if (idempotencyKey) {
        await c.query(
          "INSERT INTO idempotency (principal, key, response, created_at) VALUES ($1, $2, $3, $4)",
          [p.key, idempotencyKey, JSON.stringify(result), now],
        );
      }
      return result;
    });
  }

  /**
   * A parent, locked: closing it locks it too, so a part can't be added to a parent that is
   * closing at the same moment and escape the decision about its open parts.
   */
  private async visibleTask(c: Queryable, p: Principal, id: string): Promise<Task> {
    const r = await c.query(
      `SELECT * FROM tasks t WHERE id = $1 AND ${visibleSql("t", 2)} FOR UPDATE`,
      [id, p.userId],
    );
    if (!r.rows[0]) throw new NotFoundError(`No task ${id}`);
    return taskFromRow(r.rows[0]);
  }

  /**
   * The rules for parts, checked whenever a task's parent, visibility or recurrence changes: one
   * level, no routines, and no private part under a household parent (it would reveal the part).
   */
  private async checkParts(
    c: Queryable,
    p: Principal,
    t: Task,
    opts: { parentChanged: boolean },
  ): Promise<void> {
    const kids = await c.query<{ visibility: string }>(
      "SELECT visibility FROM tasks WHERE parent_id = $1",
      [t.id],
    );
    if (t.parent_id) {
      if (t.parent_id === t.id) throw new ValidationError("A task can't be part of itself");
      if (t.recurrence) throw new ValidationError("A routine can't be part of another task");
      if (!opts.parentChanged && !(await this.shownTask(c, p, t.id)).parent_id) {
        throw new ValidationError("This task is part of another task that you can't see");
      }
      const parent = await this.visibleTask(c, p, t.parent_id);
      if (parent.parent_id) {
        throw new ValidationError(
          `"${parent.title}" is itself part of another task, and parts can't have parts`,
        );
      }
      if (kids.rows.length) {
        throw new ValidationError("This task has parts of its own, so it can't be a part");
      }
      if (parent.recurrence) throw new ValidationError("A routine can't have parts");
      if (parent.visibility === "household" && t.visibility === "private") {
        throw new ValidationError(
          "A household task can't have a private part: it would reveal that task",
        );
      }
      if (opts.parentChanged && CLOSED_STATES.includes(parent.state)) {
        throw new ValidationError(`"${parent.title}" is ${parent.state}; reopen it first`);
      }
    }
    if (kids.rows.length) {
      if (t.recurrence) throw new ValidationError("A routine can't have parts");
      if (t.visibility === "household" && kids.rows.some((k) => k.visibility === "private")) {
        throw new ValidationError(
          "A household task can't have a private part: make that part household first",
        );
      }
    }
  }

  private async notePartAdded(
    c: Queryable,
    p: Principal,
    parent: Task,
    part: Task,
    now: Date,
  ): Promise<void> {
    await addActivity(c, p, parent.id, "system", `Part added: ${part.title}`, now, {
      data: { part: part.id },
    });
    await addEvent(c, p, "updated", { taskId: parent.id }, now, { fields: ["parts"] });
  }

  /**
   * Closing a task with open parts needs a decision about them, never a silent one: close them
   * as done, mark them no longer relevant, or keep them as separate tasks.
   */
  private async settleParts(
    c: Queryable,
    p: Principal,
    parent: Task,
    how: "done" | "expire" | "detach" | undefined,
    now: Date,
  ): Promise<void> {
    const r = await c.query(
      "SELECT * FROM tasks WHERE parent_id = $1 AND state IN ('open', 'waiting') ORDER BY seq FOR UPDATE",
      [parent.id],
    );
    if (!r.rows.length) return;
    const claimed = r.rows.map(taskFromRow).find((k) => k.claim);
    if (claimed && how !== "detach" && p.agent) {
      throw new ForbiddenError(
        `Its part "${claimed.title}" is claimed by agent:${claimed.claim?.agent}. Leave it to that worker, or pass open_parts "detach".`,
      );
    }
    // A household part of a private parent mustn't carry the parent's title into its history.
    const parentName = parent.visibility === "private" ? "the task it was part of" : parent.title;
    if (!how) {
      const n = r.rows.length;
      throw new ValidationError(
        `This task has ${n} open part${n === 1 ? "" : "s"}. Say what happens to ${n === 1 ? "it" : "them"}: done too, no longer relevant, or kept as separate tasks (open_parts "done", "expire" or "detach").`,
      );
    }
    for (const row of r.rows) {
      const part = taskFromRow(row);
      const from = part.state;
      if (how === "detach") {
        part.parent_id = null;
      } else {
        part.state = how === "done" ? "done" : "expired";
        part.close_reason =
          how === "done"
            ? ""
            : parent.visibility === "private"
              ? "The task it was part of was closed"
              : `${parent.title} was closed`;
        part.closed_at = now.toISOString();
        part.waiting = null;
        part.question = null;
        part.claim = null;
      }
      this.bump(part, now);
      await writeTask(c, part);
      if (how === "detach") {
        await addActivity(c, p, part.id, "edit", `No longer part of ${parentName}`, now, {
          data: { changes: { parent_id: { from: parent.id, to: null } } },
        });
        await addEvent(c, p, "updated", { taskId: part.id }, now, { fields: ["parent_id"] });
      } else if (how === "done") {
        await addActivity(c, p, part.id, "completion", `Done along with ${parentName}`, now);
        await addEvent(c, p, "completed", { taskId: part.id }, now, {
          at: now.toISOString(),
          recurring: false,
        });
      } else {
        await addActivity(
          c,
          p,
          part.id,
          "state_change",
          `No longer relevant: ${part.close_reason}`,
          now,
          {
            data: { state: { from, to: "expired" } },
          },
        );
        await addEvent(c, p, "expired", { taskId: part.id }, now, { from });
      }
    }
  }

  private async lockTask(
    c: Queryable,
    p: Principal,
    id: string,
    expectedRevision: number | undefined,
    claimId: string | undefined,
    now: Date,
    settled?: (t: Task) => boolean,
  ): Promise<Task> {
    const t = await this.lockTaskUnchecked(c, p, id, expectedRevision, settled);
    await this.recordWriteOverClaim(c, p, t, claimId, now);
    return t;
  }

  /**
   * Without the claim check, for writes that decide about the claim themselves. A task that is
   * already `settled` the way the caller wants passes at any revision: there is nothing to
   * overwrite, so a second "done" from a stale screen isn't a conflict.
   */
  private async lockTaskUnchecked(
    c: Queryable,
    p: Principal,
    id: string,
    expectedRevision: number | undefined,
    settled?: (t: Task) => boolean,
  ): Promise<Task> {
    const r = await c.query(
      `SELECT * FROM tasks t WHERE id = $1 AND ${visibleSql("t", 2)} FOR UPDATE`,
      [id, p.userId],
    );
    if (!r.rows[0]) throw new NotFoundError(`No task ${id}`);
    const t = taskFromRow(r.rows[0]);
    if (expectedRevision !== undefined && expectedRevision !== t.revision && !settled?.(t)) {
      throw new ConflictError(
        `Task ${id} changed since revision ${expectedRevision} (now ${t.revision}). Re-read it and retry.`,
        await this.shownTask(c, p, id),
      );
    }
    return t;
  }

  /**
   * The claim another worker holds, when an agent acts on a claimed task without that claim's id.
   * Several conversations can run as one agent, so the agent name alone can't tell the holder
   * from a bystander. People are never asked for it: they can always step in.
   */
  private claimHeldByOther(p: Principal, t: Task, claimId: string | undefined): Task["claim"] {
    if (!p.agent || !t.claim || t.claim.id === claimId) return null;
    return t.claim;
  }

  /**
   * An agent that doesn't hold the claim may still change the task (it is often acting on a
   * person's instruction), but the change is recorded as made over the claim and the result
   * carries a warning, so neither side mistakes it for the holder's own work.
   */
  private async recordWriteOverClaim(
    c: Queryable,
    p: Principal,
    t: Task,
    claimId: string | undefined,
    now: Date,
  ): Promise<void> {
    const held = this.claimHeldByOther(p, t, claimId);
    if (!held) return;
    t.warning = `Task ${t.id} is claimed by agent:${held.agent} (claim ${held.id}), not by you. Your change went through and is recorded in its history as made over that claim. If you meant only to pass on a correction, a note on its own does that.`;
    await addActivity(
      c,
      p,
      t.id,
      "system",
      `Changed by agent:${p.agent} over agent:${held.agent}'s claim`,
      now,
      { data: { over_claim: held, ...(claimId ? { claim_id_given: claimId } : {}) } },
    );
  }

  /**
   * Releasing a claim is the one thing a non-holder agent may not do: a released claim lets
   * another worker take the task while the holder is still on it. Refusals are logged so they can
   * be counted.
   */
  private refuseRelease(p: Principal, t: Task, held: NonNullable<Task["claim"]>): never {
    console.warn(
      `claim refused: action=release task=${t.id} holder=agent:${held.agent} claim=${held.id} by=agent:${p.agent} user=${p.userId ?? ""}`,
    );
    throw new ForbiddenError(
      `Task ${t.id} is claimed by agent:${held.agent}, and only that claim's holder (passing its claim_id) or a person can release it. To pass on a correction, add a note; other changes go through without the claim id, with a warning.`,
    );
  }

  private bump(t: Task, now: Date): void {
    t.revision += 1;
    t.updated_at = now.toISOString();
  }

  private checkHandoffAllowed(t: Task, actor: Actor): void {
    if (t.visibility === "private" && actor.kind === "user" && actor.user !== t.owner) {
      throw new ValidationError(
        "This task is private. Make it household-visible before handing it to someone else.",
      );
    }
    if (t.visibility === "private" && actor.kind === "anyone") {
      throw new ValidationError("A private task can't be handed to 'anyone'.");
    }
  }

  private async applyActorChange(c: Queryable, t: Task, actor: Actor, now: Date): Promise<boolean> {
    if (sameJson(actor, t.next_actor)) return false;
    this.checkHandoffAllowed(t, actor);
    t.next_actor = actor;
    t.actor_since = now.toISOString();
    if (t.claim && !(actor.kind === "agent" && actor.agent === t.claim.agent)) t.claim = null;
    if (actor.kind === "user") {
      await c.query(
        "UPDATE attention SET snoozed_until = NULL WHERE user_id = $1 AND task_id = $2",
        [actor.user, t.id],
      );
    }
    return true;
  }

  async get(p: Principal, id: string): Promise<Task> {
    await this.beforeAccess();
    return this.shownTask(this.db, p, id);
  }

  private async shownTask(c: Pick<Database, "query">, p: Principal, id: string): Promise<Task> {
    const r = await c.query(
      `SELECT ${shownTaskSql("t", 2)} FROM tasks t WHERE id = $1 AND ${visibleSql("t", 2)}`,
      [id, p.userId],
    );
    if (!r.rows[0]) throw new NotFoundError(`No task ${id}`);
    return taskFromRow(r.rows[0]);
  }

  async activity(p: Principal, id: string): Promise<ActivityEntry[]> {
    await this.get(p, id);
    const r = await this.db.query(
      `SELECT a.* FROM activity a JOIN tasks t ON t.id = a.task_id
       WHERE a.task_id = $1 AND ${visibleSql("t", 2)} ORDER BY a.happened_at, a.id`,
      [id, p.userId],
    );
    await hideLinks(this.db, p, r.rows);
    return r.rows.map(activityFromRow);
  }

  async attention(
    p: Principal,
    taskId: string,
  ): Promise<{ snoozed_until: string | null; priority: Priority }> {
    if (!p.userId) return { snoozed_until: null, priority: DEFAULT_PRIORITY };
    const r = await this.db.query<{ snoozed_until: Date | null; priority: number }>(
      "SELECT snoozed_until, priority FROM attention WHERE user_id = $1 AND task_id = $2",
      [p.userId, taskId],
    );
    const row = r.rows[0];
    return {
      snoozed_until: row?.snoozed_until ? row.snoozed_until.toISOString() : null,
      priority: priorityFromRank(row?.priority),
    };
  }

  async create(p: Principal, raw: unknown): Promise<Task> {
    const input = CreateTaskInput.parse(raw);
    const userId = this.requireWriter(p);
    const actor = input.next_actor
      ? await this.resolveActor(input.next_actor, p)
      : ({ kind: "user", user: userId } as Actor);
    if (input.priority !== undefined && !p.userId) {
      throw new ValidationError("priority needs a household member to hold it");
    }
    if (input.claim && !(p.agent && actor.kind === "agent" && actor.agent === p.agent)) {
      throw new ValidationError(
        "claim only applies when an agent creates a task with itself as next_actor",
      );
    }
    const tagged =
      input.area === undefined
        ? splitAreaTag(input.title.trim())
        : { title: input.title.trim(), area: normalizeArea(input.area) };
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const nowIso = now.toISOString();
      const parent = input.parent_id ? await this.visibleTask(c, p, input.parent_id) : null;
      const t: Task = {
        id: newId(),
        seq: 0,
        title: tagged.title,
        brief: input.brief ?? "",
        next_action: input.next_action ?? "",
        done_means: input.done_means ?? "",
        owner: userId,
        visibility: input.visibility ?? parent?.visibility ?? "household",
        next_actor: actor,
        actor_since: nowIso,
        state: "open",
        close_reason: "",
        closed_at: null,
        waiting: null,
        available_from: toMoment(input.available_from, now),
        available_rule: input.available_rule ?? null,
        target: toMoment(input.target, now),
        target_rule: input.target_rule ?? null,
        deadline: toMoment(input.deadline, now),
        expires: toMoment(input.expires, now),
        area: tagged.area ?? (input.area === undefined ? (parent?.area ?? null) : null),
        parent_id: parent?.id ?? null,
        merged_into: null,
        external_keys: input.external_keys ? { ...input.external_keys } : {},
        requires: input.requires ?? [],
        prefers: input.prefers ?? [],
        recurrence: input.recurrence ?? null,
        attachments: [],
        question: null,
        last_done_at: null,
        last_skip_at: null,
        claim: input.claim ? this.newClaim(p, now, input.claim) : null,
        revision: 1,
        created_at: nowIso,
        updated_at: nowIso,
        created_by: { user: p.userId, agent: p.agent },
      };
      this.checkHandoffAllowed(t, actor);
      recomputeDerivedDates(t);
      if (input.last_done) {
        if (!t.recurrence) throw new ValidationError("last_done only applies to routines");
        t.last_done_at = completionInstant(toMoment(input.last_done, now) as Moment).toISOString();
      }
      if (parent) await this.checkParts(c, p, t, { parentChanged: true });
      await insertTask(c, t);
      if (input.priority !== undefined && input.priority !== DEFAULT_PRIORITY) {
        await c.query("INSERT INTO attention (user_id, task_id, priority) VALUES ($1, $2, $3)", [
          userId,
          t.id,
          priorityRank(input.priority),
        ]);
      }
      await addActivity(c, p, t.id, "created", "", now);
      if (parent) await this.notePartAdded(c, p, parent, t, now);
      if (t.last_done_at) {
        await addActivity(c, p, t.id, "completion", "Recorded when created", now, {
          happenedAt: new Date(t.last_done_at),
        });
      }
      if (t.claim) {
        await addActivity(c, p, t.id, "system", `Claimed by agent:${p.agent} when created`, now, {
          data: { claim: t.claim },
        });
      }
      await addEvent(c, p, "created", { taskId: t.id }, now, {
        next_actor: t.next_actor,
        ...(t.claim ? { claimed: true } : {}),
      });
      return t;
    });
  }

  async update(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = UpdateTaskInput.parse(raw);
    const actor = input.next_actor ? await this.resolveActor(input.next_actor, p) : undefined;
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTask(c, p, id, input.expected_revision, input.claim_id, now);
      const before = structuredClone(t);
      if (input.visibility !== undefined && input.visibility !== t.visibility) {
        if (t.owner !== p.userId) throw new ForbiddenError("Only the owner can change visibility");
        t.visibility = input.visibility;
        if (t.visibility === "private") {
          this.checkHandoffAllowed(t, t.next_actor);
          if (
            t.question &&
            ((t.question.return_to.kind === "user" && t.question.return_to.user !== t.owner) ||
              t.question.return_to.kind === "anyone")
          ) {
            t.question = null;
          }
        }
      }
      if (input.title !== undefined) t.title = input.title.trim();
      if (input.brief !== undefined) t.brief = input.brief;
      if (input.next_action !== undefined) t.next_action = input.next_action;
      if (input.done_means !== undefined) t.done_means = input.done_means;
      if (input.area !== undefined) t.area = normalizeArea(input.area);
      if (input.parent_id !== undefined) t.parent_id = input.parent_id || null;
      if (input.external_keys !== undefined) {
        t.external_keys = applyExternalKeys(t.external_keys, input.external_keys);
      }
      if (input.requires !== undefined) t.requires = input.requires;
      if (input.prefers !== undefined) t.prefers = input.prefers;
      if (input.recurrence !== undefined) t.recurrence = input.recurrence;
      if (input.question === null) t.question = null;
      if (input.deadline !== undefined) t.deadline = toMoment(input.deadline, now);
      if (input.expires !== undefined) t.expires = toMoment(input.expires, now);
      if (input.available_from !== undefined) {
        t.available_from = toMoment(input.available_from, now);
        t.available_rule = null;
      }
      if (input.target !== undefined) {
        t.target = toMoment(input.target, now);
        t.target_rule = null;
      }
      if (input.available_rule !== undefined) t.available_rule = input.available_rule;
      if (input.target_rule !== undefined) t.target_rule = input.target_rule;
      recomputeDerivedDates(t);
      const parentChanged = t.parent_id !== before.parent_id;
      if (
        parentChanged ||
        t.visibility !== before.visibility ||
        !sameJson(t.recurrence, before.recurrence)
      ) {
        await this.checkParts(c, p, t, { parentChanged });
      }
      if (parentChanged && t.parent_id) {
        await this.notePartAdded(c, p, await this.visibleTask(c, p, t.parent_id), t, now);
      }
      const handedOff = actor ? await this.applyActorChange(c, t, actor, now) : false;
      if (handedOff) t.question = null;

      const changed: Record<string, { from: unknown; to: unknown }> = {};
      for (const k of Object.keys(t) as (keyof Task)[]) {
        if (!sameJson(before[k], t[k])) changed[k] = { from: before[k], to: t[k] };
      }
      delete changed.actor_since;
      delete changed.claim;
      if (Object.keys(changed).length === 0) return t;
      this.bump(t, now);
      await writeTask(c, t);
      await addActivity(c, p, t.id, "edit", `Changed ${Object.keys(changed).join(", ")}`, now, {
        data: { changes: changed },
      });
      if (handedOff) {
        await addEvent(c, p, "handed_off", { taskId: t.id }, now, {
          from: before.next_actor,
          to: t.next_actor,
        });
      }
      await addEvent(c, p, "updated", { taskId: t.id }, now, { fields: Object.keys(changed) });
      return t;
    });
  }

  /**
   * Append progress and move the task on in one transaction: the note and the change of hands
   * (or state) either both happen or neither does.
   */
  async checkpoint(
    p: Principal,
    id: string,
    raw: unknown,
    intent: "progress" | "handoff" = "progress",
  ): Promise<Task> {
    const input = CheckpointInput.parse(raw);
    if (p.agent && input.next_actor === undefined) {
      throw new ValidationError(
        "Agents must say whose turn it is next: pass next_actor (use your own agent:<name> to keep it).",
      );
    }
    const actor = input.next_actor ? await this.resolveActor(input.next_actor, p) : undefined;
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTaskUnchecked(c, p, id, input.expected_revision);
      const targetState = input.state ?? (input.waiting ? "waiting" : undefined);
      const held = this.claimHeldByOther(p, t, input.claim_id);
      if (held && input.release_claim) this.refuseRelease(p, t, held);
      const noteOnly =
        input.brief === undefined &&
        input.next_action === undefined &&
        input.external_keys === undefined &&
        targetState === undefined &&
        !input.resurface_in_days &&
        (actor === undefined || (intent === "progress" && sameJson(actor, t.next_actor)));
      if (!noteOnly) await this.recordWriteOverClaim(c, p, t, input.claim_id, now);
      const wasClosed = CLOSED_STATES.includes(t.state);
      const stateBefore = t.state;
      const actorBefore = t.next_actor;
      if (input.brief !== undefined) t.brief = input.brief;
      if (input.next_action !== undefined) t.next_action = input.next_action;
      if (input.external_keys !== undefined) {
        t.external_keys = applyExternalKeys(t.external_keys, input.external_keys);
      }
      const actorChanged = actor ? await this.applyActorChange(c, t, actor, now) : false;
      // Explicit hand_off can delegate to another conversation using the same actor.
      // Merely retaining next_actor in a checkpoint must not produce another wake-up.
      const handedOff = actorChanged || (intent === "handoff" && actor !== undefined);

      if (targetState === "waiting") {
        const w = input.waiting;
        if (!w) throw new ValidationError("state 'waiting' needs a waiting condition");
        const followUp = toMoment(w.follow_up, now);
        if (p.agent && t.next_actor.kind === "user" && w.kind === "reply" && !followUp) {
          // Otherwise an agent could park work "with Alex" where Alex would never see it.
          throw new ValidationError(
            "Handing a person a task that is waiting for a reply needs follow_up, so it resurfaces for them. If they need to act now, leave it open.",
          );
        }
        if (w.kind === "until" && !followUp) {
          throw new ValidationError(
            "waiting kind 'until' needs follow_up (when it becomes actionable)",
          );
        }
        let blockerTitle = "";
        if (w.kind === "task") {
          if (!w.task_id) throw new ValidationError("waiting kind 'task' needs task_id");
          if (w.task_id === t.id) throw new ValidationError("A task can't wait on itself");
          const dep = await c.query(
            `SELECT title, state, visibility FROM tasks t WHERE id = $1 AND ${visibleSql("t", 2)}`,
            [w.task_id, p.userId],
          );
          if (!dep.rows[0]) throw new NotFoundError(`No task ${w.task_id}`);
          if (dep.rows[0].visibility === "private" && t.visibility === "household") {
            throw new ValidationError(
              "A household task can't wait on a private one: it would reveal that task",
            );
          }
          blockerTitle = dep.rows[0].title;
        }
        t.state = "waiting";
        t.waiting = {
          kind: w.kind,
          for: w.for ?? blockerTitle,
          task_id: w.kind === "task" ? (w.task_id ?? null) : null,
          since: now.toISOString(),
          follow_up: followUp,
        };
      } else if (targetState === "open") {
        t.state = "open";
        t.waiting = null;
      }
      if (targetState && wasClosed) {
        t.closed_at = null;
        t.close_reason = "";
      }
      if (handedOff || targetState === "waiting") t.question = null;
      if (input.release_claim || (t.claim && targetState === "waiting")) t.claim = null;

      if (input.resurface_in_days) {
        const who = t.next_actor.kind === "user" ? t.next_actor.user : (p.userId as string);
        await c.query(
          `INSERT INTO attention (user_id, task_id, snoozed_until) VALUES ($1, $2, $3)
           ON CONFLICT (user_id, task_id) DO UPDATE SET snoozed_until = EXCLUDED.snoozed_until`,
          [who, t.id, new Date(now.getTime() + input.resurface_in_days * 86_400_000)],
        );
      }

      this.bump(t, now);
      await writeTask(c, t);
      await addActivity(c, p, t.id, input.kind ?? "note", input.note, now, {
        data: {
          ...(handedOff ? { handed_to: t.next_actor } : {}),
          ...(t.state !== stateBefore ? { state: { from: stateBefore, to: t.state } } : {}),
          ...(t.waiting && t.state !== stateBefore ? { waiting: t.waiting } : {}),
          ...(input.next_action !== undefined ? { next_action: t.next_action } : {}),
          ...(input.brief !== undefined ? { brief_updated: true } : {}),
          ...(input.external_keys !== undefined ? { external_keys_updated: true } : {}),
        },
      });
      await addEvent(c, p, "checkpoint", { taskId: t.id }, now, { kind: input.kind ?? "note" });
      if (handedOff) {
        await addEvent(c, p, "handed_off", { taskId: t.id }, now, {
          from: actorBefore,
          to: t.next_actor,
        });
      }
      if (t.state !== stateBefore) {
        await addEvent(c, p, "state_changed", { taskId: t.id }, now, {
          from: stateBefore,
          to: t.state,
          next_actor: t.next_actor,
        });
      }
      return t;
    });
  }

  /**
   * Hand a task over with a bounded single question. Answering records a decision and hands the
   * task back to `return_to` (which defaults to whoever asked).
   */
  async askQuestion(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = AskQuestionInput.parse(raw);
    const userId = this.requireWriter(p);
    const prompt = input.prompt.trim();
    if (!prompt) throw new ValidationError("Question prompt can't be empty");
    const options = normalizeQuestionOptions(input.options);
    const to = await this.resolveActor(input.to, p);
    const returnTo: Actor = input.return_to
      ? await this.resolveActor(input.return_to, p)
      : p.agent
        ? { kind: "agent", agent: p.agent }
        : { kind: "user", user: userId };
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTask(c, p, id, input.expected_revision, input.claim_id, now);
      this.checkHandoffAllowed(t, to);
      this.checkHandoffAllowed(t, returnTo);
      const stateBefore = t.state;
      const actorBefore = t.next_actor;
      if (input.brief !== undefined) t.brief = input.brief;
      t.next_action = input.next_action !== undefined ? input.next_action.trim() : prompt;
      if (t.state !== "open") {
        t.state = "open";
        t.waiting = null;
        t.closed_at = null;
        t.close_reason = "";
      }
      t.question = {
        prompt,
        options,
        return_to: returnTo,
        asked_at: now.toISOString(),
        asked_by: { user: p.userId, agent: p.agent },
      };
      await this.applyActorChange(c, t, to, now);
      this.bump(t, now);
      await writeTask(c, t);
      const note = input.note?.trim() || prompt;
      await addActivity(c, p, t.id, "note", note, now, {
        data: {
          handed_to: t.next_actor,
          question_asked: {
            prompt,
            options: options.map((o) => o.label),
            return_to: returnTo,
          },
          ...(t.state !== stateBefore ? { state: { from: stateBefore, to: t.state } } : {}),
          ...(input.brief !== undefined ? { brief_updated: true } : {}),
          next_action: t.next_action,
        },
      });
      await addEvent(c, p, "checkpoint", { taskId: t.id }, now, { kind: "note" });
      await addEvent(c, p, "handed_off", { taskId: t.id }, now, {
        from: actorBefore,
        to: t.next_actor,
      });
      if (t.state !== stateBefore) {
        await addEvent(c, p, "state_changed", { taskId: t.id }, now, {
          from: stateBefore,
          to: t.state,
          next_actor: t.next_actor,
        });
      }
      return t;
    });
  }

  /**
   * Answer a task's pending question: records a decision in history, clears the question, and
   * hands the task back to `question.return_to` in one atomic transaction.
   */
  async answerQuestion(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = AnswerQuestionInput.parse(raw);
    const rawAnswer = input.answer.trim();
    if (!rawAnswer) throw new ValidationError("Choose an option or write an answer");
    const note = input.note?.trim() ?? "";
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTask(c, p, id, input.expected_revision, input.claim_id, now);
      if (CLOSED_STATES.includes(t.state)) {
        throw new ValidationError(`This task is ${t.state}; reopen it first`);
      }
      if (!t.question) {
        throw new ValidationError("This task has no pending question to answer");
      }
      const q = t.question;
      this.checkHandoffAllowed(t, q.return_to);
      const matched = q.options.find((o) => o.label.toLowerCase() === rawAnswer.toLowerCase());
      const chosen = matched ? matched.label : rawAnswer;
      const stateBefore = t.state;
      const actorBefore = t.next_actor;
      t.question = null;
      if (t.state !== "open") {
        t.state = "open";
        t.waiting = null;
      }
      t.next_action =
        chosen.length > 180 ? `Decided: ${chosen.slice(0, 179)}…` : `Decided: ${chosen}`;
      await this.applyActorChange(c, t, q.return_to, now);
      this.bump(t, now);
      await writeTask(c, t);
      const body = `Q: ${q.prompt}\nA: ${chosen}${note ? `\n\n${note}` : ""}`;
      await addActivity(c, p, t.id, "decision", body, now, {
        data: {
          handed_to: t.next_actor,
          question_answer: {
            prompt: q.prompt,
            answer: chosen,
            ...(matched ? { option: matched.label } : { custom: true }),
            ...(note ? { note } : {}),
          },
          ...(t.state !== stateBefore ? { state: { from: stateBefore, to: t.state } } : {}),
          next_action: t.next_action,
        },
      });
      await addEvent(c, p, "checkpoint", { taskId: t.id }, now, { kind: "decision" });
      await addEvent(c, p, "handed_off", { taskId: t.id }, now, {
        from: actorBefore,
        to: t.next_actor,
      });
      if (t.state !== stateBefore) {
        await addEvent(c, p, "state_changed", { taskId: t.id }, now, {
          from: stateBefore,
          to: t.state,
          next_actor: t.next_actor,
        });
      }
      return t;
    });
  }

  async complete(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = CompleteInput.parse(raw ?? {});
    // With a note there is something to lose, so a stale one is still refused.
    const settled = (t: Task) => !t.recurrence && t.state === "done" && !input.note;
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTask(
        c,
        p,
        id,
        input.expected_revision,
        input.claim_id,
        now,
        settled,
      );
      const at = input.at ? (toMoment(input.at, now) as Moment) : null;
      const happened = at ? completionInstant(at) : now;
      if (at && isDate(at) && at.date === local(now).toISODate()) {
        // "today" without a time means now, not noon.
        happened.setTime(Math.min(happened.getTime(), now.getTime()));
      }
      if (happened.getTime() > now.getTime() + 5 * 60_000) {
        throw new ValidationError("Completion time is in the future");
      }
      if (t.recurrence) {
        if (CLOSED_STATES.includes(t.state)) {
          throw new ValidationError(`This routine is ${t.state}; reopen it first`);
        }
        const prev = t.last_done_at ? new Date(t.last_done_at) : null;
        if (!prev || happened > prev) t.last_done_at = happened.toISOString();
        t.state = "open";
        t.waiting = null;
      } else {
        if (t.state === "done") return t;
        await this.settleParts(c, p, t, input.open_parts, now);
        t.state = "done";
        t.closed_at = happened.toISOString();
        t.close_reason = "";
        t.waiting = null;
        t.question = null;
      }
      t.claim = null;
      this.bump(t, now);
      await writeTask(c, t);
      await addActivity(c, p, t.id, "completion", input.note ?? "", now, {
        happenedAt: happened,
        data: at ? { reported_as: at } : {},
      });
      await addEvent(c, p, "completed", { taskId: t.id }, now, {
        at: happened.toISOString(),
        recurring: !!t.recurrence,
      });
      return t;
    });
  }

  async skip(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = (raw ?? {}) as {
      note?: string;
      idempotency_key?: string;
      expected_revision?: number;
      claim_id?: string;
    };
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTask(c, p, id, input.expected_revision, input.claim_id, now);
      if (!t.recurrence) throw new ValidationError("Only routines can be skipped");
      t.last_skip_at = now.toISOString();
      this.bump(t, now);
      await writeTask(c, t);
      await addActivity(c, p, t.id, "skip", input.note ?? "", now);
      await addEvent(c, p, "skipped", { taskId: t.id }, now);
      return t;
    });
  }

  /** Attach a link to a file. Attaching a link the task already has changes nothing. */
  async attach(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = AttachInput.parse(raw);
    return this.attachAll(p, id, [input], input);
  }

  /**
   * Attach several links in one transaction, so a batch that can't all be attached (one bad
   * link, or one past the limit) attaches none of them.
   */
  async attachAll(
    p: Principal,
    id: string,
    items: AttachInput[],
    opts: { expected_revision?: number; idempotency_key?: string; claim_id?: string } = {},
  ): Promise<Task> {
    const parsed = items.map((raw) => AttachInput.parse(raw));
    const urls = parsed.map((i) => attachmentUrl(i.url).toString());
    return this.mutate(p, opts.idempotency_key, async (c, now) => {
      const t = await this.lockTask(c, p, id, opts.expected_revision, opts.claim_id, now);
      const added: Attachment[] = [];
      parsed.forEach((input, i) => {
        const url = urls[i] as string;
        if ([...t.attachments, ...added].some((a) => a.url === url)) return;
        added.push({
          id: newId(),
          url,
          title: input.title?.trim() || titleFromUrl(new URL(url)),
          mime_type: input.mime_type?.trim() ?? "",
          added_at: now.toISOString(),
          added_by: { user: p.userId, agent: p.agent },
        });
      });
      if (added.length === 0) return t;
      if (t.attachments.length + added.length > MAX_ATTACHMENTS) {
        throw new ValidationError(
          `A task can have at most ${MAX_ATTACHMENTS} attachments. Link a folder instead.`,
        );
      }
      t.attachments = [...t.attachments, ...added];
      this.bump(t, now);
      await writeTask(c, t);
      for (const a of added) {
        await addActivity(c, p, t.id, "attached", a.title, now, {
          data: { attachment_id: a.id, url: a.url },
        });
      }
      await addEvent(c, p, "updated", { taskId: t.id }, now, { fields: ["attachments"] });
      return t;
    });
  }

  /** Remove a link. The file it points to is untouched; the history keeps the link. */
  async detach(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = DetachInput.parse(raw);
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTask(c, p, id, input.expected_revision, input.claim_id, now);
      const a = t.attachments.find((x) => x.id === input.attachment_id);
      if (!a) throw new NotFoundError(`Task ${id} has no attachment ${input.attachment_id}`);
      t.attachments = t.attachments.filter((x) => x.id !== a.id);
      this.bump(t, now);
      await writeTask(c, t);
      await addActivity(c, p, t.id, "detached", a.title, now, {
        data: { attachment_id: a.id, url: a.url },
      });
      await addEvent(c, p, "updated", { taskId: t.id }, now, { fields: ["attachments"] });
      return t;
    });
  }

  async close(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = CloseInput.parse(raw);
    const settled = (t: Task) => t.state === input.state && !input.reason;
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTask(
        c,
        p,
        id,
        input.expected_revision,
        input.claim_id,
        now,
        settled,
      );
      if (t.state === input.state) return t;
      await this.settleParts(c, p, t, input.open_parts, now);
      const from = t.state;
      t.state = input.state;
      t.close_reason = input.reason ?? "";
      t.closed_at = now.toISOString();
      t.waiting = null;
      t.question = null;
      t.claim = null;
      this.bump(t, now);
      await writeTask(c, t);
      const verb = input.state === "expired" ? "No longer relevant" : "Shelved";
      await addActivity(
        c,
        p,
        t.id,
        "state_change",
        input.reason ? `${verb}: ${input.reason}` : verb,
        now,
        {
          data: { state: { from, to: t.state } },
        },
      );
      await addEvent(
        c,
        p,
        input.state === "expired" ? "expired" : "state_changed",
        { taskId: t.id },
        now,
        {
          from,
          to: t.state,
        },
      );
      return t;
    });
  }

  /**
   * Merge a duplicate task into a surviving target task in one transaction: close the source as
   * expired pointing at the target, union its external_keys onto the target, append a note on the
   * target (without triggering a handoff or touching the target's claim/attachments), and re-point
   * any tasks waiting on the source to wait on the target.
   */
  async merge(p: Principal, id: string, raw: unknown): Promise<{ source: Task; target: Task }> {
    const input = MergeInput.parse(raw);
    const targetId = input.into.trim();
    if (targetId === id) throw new ValidationError("A task can't be merged into itself");
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      // Lock both tasks in deterministic id order so concurrent merges can't deadlock.
      const [firstId, secondId] = id < targetId ? [id, targetId] : [targetId, id];
      const first = await this.lockTaskUnchecked(
        c,
        p,
        firstId,
        firstId === id ? input.expected_revision : input.target_expected_revision,
      );
      const second = await this.lockTaskUnchecked(
        c,
        p,
        secondId,
        secondId === id ? input.expected_revision : input.target_expected_revision,
      );
      const source = first.id === id ? first : second;
      const target = first.id === targetId ? first : second;

      if (source.merged_into === target.id && source.state === "expired") {
        return { source, target };
      }
      if (source.merged_into !== null) {
        const current = await this.shownTask(c, p, source.id);
        throw new ConflictError(
          `"${source.title}" was already merged into ${current.merged_into ?? "another task"}. Reopen it before merging elsewhere.`,
          current,
        );
      }
      if (CLOSED_STATES.includes(target.state)) {
        const { merged_into } = await this.shownTask(c, p, target.id);
        const via = merged_into ? ` (merged into ${merged_into})` : "";
        throw new ValidationError(
          `Can't merge into "${target.title}": it is ${target.state}${via}. Reopen it or merge into an active task.`,
        );
      }
      if (source.visibility === "private" && target.visibility === "household") {
        throw new ValidationError(
          "A private task can't be merged into a household task: make it household first.",
        );
      }
      const openParts = await c.query<{ n: number }>(
        "SELECT count(*)::int AS n FROM tasks WHERE parent_id = $1 AND state IN ('open', 'waiting')",
        [source.id],
      );
      if ((openParts.rows[0]?.n ?? 0) > 0) {
        throw new ValidationError(
          `This task has ${openParts.rows[0]?.n} open part(s). Close or detach them before merging.`,
        );
      }

      await this.recordWriteOverClaim(c, p, source, input.claim_id, now);
      if (input.brief !== undefined || input.next_action !== undefined) {
        await this.recordWriteOverClaim(c, p, target, undefined, now);
      }

      // Union external_keys onto target; target's own value wins on collision.
      const mergedKeys: Record<string, string> = {
        ...source.external_keys,
        ...target.external_keys,
      };
      if (Object.keys(mergedKeys).length > MAX_EXTERNAL_KEYS) {
        throw new ValidationError(
          `Merging would exceed ${MAX_EXTERNAL_KEYS} external keys on the target task`,
        );
      }
      const keysAdded = Object.keys(source.external_keys).filter(
        (k) => !(k in target.external_keys),
      );
      target.external_keys = mergedKeys;
      if (input.brief !== undefined) target.brief = input.brief;
      if (input.next_action !== undefined) target.next_action = input.next_action;

      const from = source.state;
      // Even for a private source: it can be made household later, and its history goes with it.
      const closeReason =
        target.visibility === "private"
          ? "Merged into another task"
          : `Merged into ${target.id} (${target.title})`;
      source.state = "expired";
      source.merged_into = target.id;
      source.close_reason = closeReason;
      source.closed_at = now.toISOString();
      source.waiting = null;
      source.question = null;
      source.claim = null;

      this.bump(source, now);
      this.bump(target, now);
      await writeTask(c, source);
      await writeTask(c, target);

      const extraNote = input.note?.trim();
      const targetBody = extraNote
        ? `Merged ${source.id} (${source.title}): ${extraNote}`
        : `Merged ${source.id} (${source.title})`;
      await addActivity(c, p, target.id, "note", targetBody, now, {
        data: {
          merged_from: source.id,
          ...(keysAdded.length ? { external_keys_added: keysAdded } : {}),
          ...(input.brief !== undefined ? { brief_updated: true } : {}),
          ...(input.next_action !== undefined ? { next_action: target.next_action } : {}),
        },
      });
      await addEvent(c, p, "checkpoint", { taskId: target.id }, now, {
        kind: "note",
        merged_from: source.id,
      });

      const sourceBody = extraNote ? `${closeReason}: ${extraNote}` : closeReason;
      await addActivity(c, p, source.id, "state_change", sourceBody, now, {
        data: {
          state: { from, to: "expired" },
          merged_into: target.id,
        },
      });
      await addEvent(c, p, "expired", { taskId: source.id }, now, {
        from,
        merged_into: target.id,
      });

      // Re-point any active tasks waiting on source to wait on target (respecting visibility:
      // a household task must never wait on a private target, as that would reveal the target).
      const waiters = await c.query(
        `SELECT * FROM tasks
         WHERE waiting_task_id = $1 AND state = 'waiting' AND id <> $2
           AND ($3 = 'household' OR (visibility = 'private' AND owner_id = $4))
         FOR UPDATE`,
        [source.id, target.id, target.visibility, target.owner],
      );
      for (const row of waiters.rows) {
        const w = taskFromRow(row);
        if (!w.waiting) continue;
        w.waiting = { ...w.waiting, task_id: target.id, for: target.title };
        this.bump(w, now);
        await writeTask(c, w);
        await addActivity(
          c,
          p,
          w.id,
          "system",
          `Now waiting on ${target.id} (${source.id} was merged into it)`,
          now,
          { data: { waiting: w.waiting } },
        );
        await addEvent(c, p, "updated", { taskId: w.id }, now, { fields: ["waiting"] });
      }

      return { source, target };
    });
  }

  async reopen(p: Principal, id: string, raw: unknown): Promise<Task> {
    const input = (raw ?? {}) as {
      idempotency_key?: string;
      expected_revision?: number;
      claim_id?: string;
    };
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      const t = await this.lockTask(c, p, id, input.expected_revision, input.claim_id, now);
      if (t.state === "open") return t;
      const from = t.state;
      t.state = "open";
      t.waiting = null;
      t.closed_at = null;
      t.close_reason = "";
      this.bump(t, now);
      await writeTask(c, t);
      await addActivity(c, p, t.id, "state_change", "Reopened", now, {
        data: { state: { from, to: "open" } },
      });
      await addEvent(c, p, "state_changed", { taskId: t.id }, now, {
        from,
        to: "open",
        next_actor: t.next_actor,
      });
      return t;
    });
  }

  async snooze(p: Principal, id: string, until: Moment | string | null): Promise<string | null> {
    const userId = this.requireWriter(p);
    await this.get(p, id);
    const now = this.clock.now();
    const m = toMoment(until, now);
    const at = m ? momentStart(m) : null;
    if (at && at <= now) throw new ValidationError("Snooze time must be in the future");
    // One transaction, so the notification goes out exactly when the change commits.
    await this.db.tx(async (c) => {
      await c.query(
        `INSERT INTO attention (user_id, task_id, snoozed_until) VALUES ($1, $2, $3)
       ON CONFLICT (user_id, task_id) DO UPDATE SET snoozed_until = EXCLUDED.snoozed_until`,
        [userId, id, at],
      );
      await notifyLive(c, userId);
    });
    return at ? at.toISOString() : null;
  }

  /**
   * Set this person's priority for a task. `alongside` runs in the same transaction, so anything
   * it changes is live with the priority.
   */
  async setPriority(
    p: Principal,
    id: string,
    priority: Priority,
    alongside?: (c: Queryable, userId: string) => Promise<void>,
  ): Promise<void> {
    const userId = this.requireWriter(p);
    await this.get(p, id);
    // One transaction, so the notification goes out exactly when the change commits.
    await this.db.tx(async (c) => {
      await c.query(
        `INSERT INTO attention (user_id, task_id, priority) VALUES ($1, $2, $3)
       ON CONFLICT (user_id, task_id) DO UPDATE SET priority = EXCLUDED.priority`,
        [userId, id, priorityRank(priority)],
      );
      await alongside?.(c, userId);
      await notifyLive(c, userId);
    });
  }

  private newClaim(
    p: Principal,
    now: Date,
    input: { lease_minutes?: number; side_effects?: boolean },
  ): NonNullable<Task["claim"]> {
    return {
      id: newId(),
      agent: p.agent as string,
      user: p.userId,
      expires_at: new Date(now.getTime() + (input.lease_minutes ?? 30) * 60_000).toISOString(),
      // Unless told otherwise, assume the work may touch the outside world, so a lapsed
      // claim is reviewed by a person instead of silently retried.
      side_effects: input.side_effects ?? true,
    };
  }

  /**
   * Atomically take the next eligible task handed to this agent. Selection (being in a queue)
   * is not permission; this is the dispatch step, and it records who holds the work.
   */
  async claim(p: Principal, input: ClaimInput): Promise<Task | null> {
    if (!p.agent) throw new ValidationError("Only agent credentials can claim work");
    return this.mutate(p, input.idempotency_key, async (c, now) => {
      // A sweep in another request locks every open task while it runs, and SKIP LOCKED
      // can't tell its locks from a rival claimer's: without waiting it out, a claim could
      // come back empty while work remains.
      await c.query("SELECT pg_advisory_xact_lock_shared(4242002)");
      const eligible = `state = 'open' AND actor_kind = 'agent' AND actor_agent = $1
        AND claim_id IS NULL AND ${visibleSql("t", 2)}`;
      const priority = claimPrioritySql("t", 2);
      const wanted = input.priorities?.map(priorityRank);
      const fitting = (row: pg.QueryResultRow | undefined): Task | null => {
        if (!row || (wanted && !wanted.includes(row.claim_priority))) return null;
        const x = taskFromRow(row);
        const fits =
          assess(x, now, undefined).available && (!input.areas || inAreas(x, input.areas));
        return fits ? x : null;
      };
      const r = await c.query(
        `SELECT t.*, ${openPartsSql("t")}, ${priority} FROM tasks t WHERE ${eligible} ${input.task_id ? "AND id = $3" : ""}
         ORDER BY claim_priority, actor_since, id`,
        input.task_id ? [p.agent, p.userId, input.task_id] : [p.agent, p.userId],
      );
      const candidates = r.rows.map(fitting).filter((x) => x !== null);
      // Lock one row at a time: locking every candidate would make a concurrent claimer skip
      // them all and come back empty while work remains.
      let t: Task | undefined;
      for (const cand of candidates) {
        const locked = await c.query(
          `SELECT t.*, ${openPartsSql("t")}, ${priority} FROM tasks t WHERE id = $3 AND ${eligible} FOR UPDATE SKIP LOCKED`,
          [p.agent, p.userId, cand.id],
        );
        // The area, dates, parts or priority may have changed since the unlocked read. Adding a
        // part locks its parent, so a part still being added makes this skip the parent.
        const row = fitting(locked.rows[0]);
        if (row) {
          t = row;
          break;
        }
      }
      if (!t) return null;
      t.claim = this.newClaim(p, now, input);
      this.bump(t, now);
      await writeTask(c, t);
      await addActivity(c, p, t.id, "system", `Claimed by agent:${p.agent}`, now, {
        data: { claim: t.claim },
      });
      await addEvent(c, p, "claimed", { taskId: t.id }, now, { agent: p.agent });
      return t;
    });
  }

  /**
   * Release a claim. Only the claiming agent, or a person (not some other agent), may do it; a
   * `claimId` makes a retried release harmless once a different worker holds the task.
   */
  async releaseClaim(p: Principal, id: string, claimId?: string): Promise<Task> {
    return this.mutate(p, undefined, async (c, now) => {
      const t = await this.lockTaskUnchecked(c, p, id, undefined);
      // A retried release that finds another claim has taken over leaves that claim alone.
      if (!t.claim || (claimId && t.claim.id !== claimId)) return t;
      const isClaimer = p.agent === t.claim.agent && p.userId === t.claim.user;
      if (p.agent && (!isClaimer || this.claimHeldByOther(p, t, claimId))) {
        this.refuseRelease(p, t, t.claim);
      }
      const was = t.claim;
      t.claim = null;
      this.bump(t, now);
      await writeTask(c, t);
      await addActivity(c, p, t.id, "system", `Released claim by agent:${was.agent}`, now, {
        data: { claim: was },
      });
      await addEvent(c, p, "claim_released", { taskId: t.id }, now);
      return t;
    });
  }

  /**
   * History across every task the caller can see, newest first: what the web feed shows.
   * Visibility is the task's as it is now, so a task made private drops out of others' feeds.
   * `before` pages backwards by entry id; `others` leaves out what the caller did themselves
   * (an agent acting for them counts as someone else, as it does for notifications).
   */
  async recentActivity(
    p: Principal,
    opts: {
      before?: number;
      limit?: number;
      area?: string;
      others?: boolean;
      hideKinds?: string[];
    } = {},
  ): Promise<{ entries: ActivityEntry[]; tasks: Map<string, Task>; more: boolean }> {
    await this.beforeAccess();
    const limit = Math.min(Math.max(opts.limit ?? 50, 1), 200);
    const values: unknown[] = [p.userId];
    const where = [visibleSql("t", 1)];
    const param = (v: unknown) => {
      values.push(v);
      return `$${values.length}`;
    };
    if (opts.before !== undefined) where.push(`a.id < ${param(opts.before)}`);
    if (opts.area !== undefined)
      where.push(`coalesce(t.area, 'none') = ${param(areaFilter(opts.area))}`);
    if (opts.others) {
      where.push(`NOT (a.author_user IS NOT DISTINCT FROM $1::text AND a.author_agent IS NULL)`);
    }
    if (opts.hideKinds?.length) where.push(`a.kind <> ALL(${param(opts.hideKinds)})`);
    const r = await this.db.query(
      `SELECT a.* FROM activity a JOIN tasks t ON t.id = a.task_id
       WHERE ${where.join(" AND ")}
       ORDER BY a.id DESC
       LIMIT ${param(limit + 1)}`,
      values,
    );
    const page = r.rows.slice(0, limit);
    await hideLinks(this.db, p, page);
    const entries = page.map(activityFromRow);
    const ids = [...new Set(entries.map((e) => e.task_id))];
    const tr = ids.length
      ? await this.db.query(
          `SELECT ${shownTaskSql("t", 1)} FROM tasks t WHERE id = ANY($2) AND ${visibleSql("t", 1)}`,
          [p.userId, ids],
        )
      : { rows: [] };
    const tasks = new Map<string, Task>(tr.rows.map((row) => [row.id, taskFromRow(row)]));
    return {
      entries: entries.filter((e) => tasks.has(e.task_id)),
      tasks,
      more: r.rows.length > limit,
    };
  }

  /** Areas on tasks the caller can see, optionally limited to given states, plus whether any lack an area. */
  async areas(p: Principal, states?: string[]): Promise<{ areas: string[]; hasNoArea: boolean }> {
    const r = await this.db.query<{ area: string | null }>(
      `SELECT DISTINCT area FROM tasks t
       WHERE ${visibleSql("t", 1)} ${states ? "AND state = ANY($2)" : ""}
       ORDER BY area NULLS LAST`,
      states ? [p.userId, states] : [p.userId],
    );
    const areas: string[] = [];
    let hasNoArea = false;
    for (const row of r.rows) {
      if (row.area === null) hasNoArea = true;
      else areas.push(row.area);
    }
    return { areas, hasNoArea };
  }

  /** Areas on any task the caller can see, open or closed. */
  async allAreas(p: Principal): Promise<string[]> {
    return (await this.areas(p)).areas;
  }

  /** Text search over everything the caller can see, including closed tasks and notes. */
  async search(
    p: Principal,
    text: string,
    opts: {
      includeClosed?: boolean;
      states?: string[];
      limit?: number;
      area?: string;
      externalKey?: string;
    } = {},
  ): Promise<Task[]> {
    await this.beforeAccess();
    const like = `%${text.replace(/[\\%_]/g, (m) => `\\${m}`)}%`;
    const limit = opts.limit ?? 50;
    const values: unknown[] = [p.userId, like];
    const where = [
      visibleSql("t", 1),
      `(title ILIKE $2 OR brief ILIKE $2 OR next_action ILIKE $2 OR waiting_for ILIKE $2
        OR COALESCE(question->>'prompt', '') ILIKE $2
        OR EXISTS (SELECT 1 FROM activity a WHERE a.task_id = t.id AND a.body ILIKE $2))`,
    ];
    const param = (v: unknown) => {
      values.push(v);
      return `$${values.length}`;
    };
    if (opts.states) where.push(`state = ANY(${param(opts.states)})`);
    else if (opts.includeClosed === false) where.push("state IN ('open','waiting')");
    if (opts.area !== undefined) {
      where.push(`coalesce(area, 'none') = ${param(areaFilter(opts.area))}`);
    }
    if (opts.externalKey !== undefined) {
      where.push(`external_keys ? ${param(opts.externalKey)}`);
    }
    const limitSql = Number.isFinite(limit) ? `LIMIT ${param(limit)}` : "";
    const r = await this.db.query(
      `SELECT ${shownTaskSql("t", 1)}, ${openPartsSql("t")}, ${parentSql("t", 1)} FROM tasks t
       WHERE ${where.join(" AND ")}
       ORDER BY (state IN ('open','waiting')) DESC, updated_at DESC
       ${limitSql}`,
      values,
    );
    return r.rows.map(taskFromRow);
  }

  /** Titles of whichever of these ids name a task the caller may see; the rest are left out. */
  async titles(p: Principal, ids: string[]): Promise<Map<string, TaskRef>> {
    const out = new Map<string, TaskRef>();
    if (!ids.length) return out;
    await this.beforeAccess();
    const r = await this.db.query<TaskRef>(
      `SELECT id, title, state FROM tasks t WHERE id = ANY($1) AND ${visibleSql("t", 2)}`,
      [ids, p.userId],
    );
    for (const row of r.rows) out.set(row.id, row);
    return out;
  }

  /** This task's parts that the caller may see, open ones first. */
  async parts(p: Principal, id: string): Promise<Task[]> {
    await this.beforeAccess();
    const r = await this.db.query(
      `SELECT ${shownTaskSql("t", 2)} FROM tasks t WHERE parent_id = $1 AND ${visibleSql("t", 2)}
       ORDER BY (state IN ('open', 'waiting')) DESC, seq`,
      [id, p.userId],
    );
    return r.rows.map(taskFromRow);
  }

  /** Tasks the caller may see that are waiting on this one. */
  async waitingOn(p: Principal, id: string): Promise<TaskRef[]> {
    await this.beforeAccess();
    const r = await this.db.query<TaskRef>(
      `SELECT id, title, state FROM tasks t
       WHERE waiting_task_id = $1 AND state = 'waiting' AND ${visibleSql("t", 2)}
       ORDER BY created_at`,
      [id, p.userId],
    );
    return r.rows;
  }

  /** Tasks the caller may see that were merged into this one. */
  async mergedFrom(p: Principal, id: string): Promise<TaskRef[]> {
    await this.beforeAccess();
    const r = await this.db.query<TaskRef>(
      `SELECT id, title, state FROM tasks t
       WHERE merged_into = $1 AND state NOT IN ('open', 'waiting') AND ${visibleSql("t", 2)}
       ORDER BY closed_at, seq`,
      [id, p.userId],
    );
    return r.rows;
  }

  /** All tasks visible to the caller, optionally filtered by state, area, and external key. */
  async list(
    p: Principal,
    states?: string[],
    opts: { area?: string; externalKey?: string } = {},
  ): Promise<Task[]> {
    await this.beforeAccess();
    const values: unknown[] = [p.userId];
    const where = [visibleSql("t", 1)];
    const param = (v: unknown) => {
      values.push(v);
      return `$${values.length}`;
    };
    if (states) where.push(`state = ANY(${param(states)})`);
    if (opts.area !== undefined) {
      where.push(`coalesce(area, 'none') = ${param(areaFilter(opts.area))}`);
    }
    if (opts.externalKey !== undefined) {
      where.push(`external_keys ? ${param(opts.externalKey)}`);
    }
    const r = await this.db.query(
      `SELECT ${shownTaskSql("t", 1)}, ${openPartsSql("t")}, ${parentSql("t", 1)} FROM tasks t
       WHERE ${where.join(" AND ")}
       ORDER BY created_at`,
      values,
    );
    return r.rows.map(taskFromRow);
  }
}
