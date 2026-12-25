import { z } from "zod";
import { ValidationError } from "./errors.ts";
import type { Moment } from "./time.ts";
import { momentFromColumns } from "./time.ts";

/**
 * Per-person priority. Three levels only, P1 by default. Order is banded: every P0 task sorts
 * before every P1, and P1 before P2; dates and the rest sort only inside a band.
 */
export const PRIORITIES = ["P0", "P1", "P2"] as const;
export type Priority = (typeof PRIORITIES)[number];
export const DEFAULT_PRIORITY: Priority = "P1";
export const PriorityInput = z.enum(PRIORITIES);
export const priorityFromRank = (n: number | null | undefined): Priority =>
  PRIORITIES[n ?? 1] ?? DEFAULT_PRIORITY;
export const priorityRank = (p: Priority): number => PRIORITIES.indexOf(p);

/**
 * Who is calling. Derived only from a verified session or token, never from client input.
 * `userId` is null for a household display token, which sees household items only.
 */
export interface Principal {
  userId: string | null;
  agent: string | null;
  canWrite: boolean;
  /** Stable key for idempotency scoping. */
  key: string;
}

export type Actor =
  | { kind: "user"; user: string }
  | { kind: "agent"; agent: string }
  | {
      kind: "anyone";
    };

export type TaskState = "open" | "waiting" | "done" | "expired" | "shelved";
export const CLOSED_STATES: TaskState[] = ["done", "expired", "shelved"];

export interface OffsetRule {
  anchor: "deadline" | "expires";
  offset_days: number;
}

export interface Recurrence {
  mode: "after_completion" | "since_done";
  every_days: number;
}

export interface Waiting {
  kind: "reply" | "until" | "task";
  for: string;
  task_id: string | null;
  since: string;
  follow_up: Moment | null;
}

/** A link to a file kept elsewhere. Tuit stores the reference, never the file. */
export interface Attachment {
  id: string;
  url: string;
  title: string;
  /** Empty when the adder didn't say. */
  mime_type: string;
  added_at: string;
  added_by: { user: string | null; agent: string | null };
}

export interface QuestionOption {
  label: string;
  description?: string;
  recommended?: boolean;
}

/** A pending bounded question on a task. Answering records a decision and hands it back. */
export interface Question {
  prompt: string;
  options: QuestionOption[];
  return_to: Actor;
  asked_at: string;
  asked_by: { user: string | null; agent: string | null };
}

export interface Task {
  id: string;
  /** Capture order; a stable tie-breaker when timestamps are equal. */
  seq: number;
  title: string;
  brief: string;
  next_action: string;
  done_means: string;
  owner: string;
  visibility: "household" | "private";
  next_actor: Actor;
  actor_since: string;
  state: TaskState;
  close_reason: string;
  closed_at: string | null;
  waiting: Waiting | null;
  available_from: Moment | null;
  available_rule: OffsetRule | null;
  target: Moment | null;
  target_rule: OffsetRule | null;
  deadline: Moment | null;
  expires: Moment | null;
  /** Which part of life it belongs to ("home", "tuit"). Flat, one per task, optional. */
  area: string | null;
  /** The task this is a part of. One level: a part has no parts of its own. */
  parent_id: string | null;
  /** The surviving task this task was merged into, if closed via merge. Always null while active. */
  merged_into: string | null;
  /** Machine-managed correlation keys (key -> value), stored out-of-band from the brief. */
  external_keys: Record<string, string>;
  /** Parts still open or waiting; only where a view loaded it. */
  open_parts?: number;
  /** The parent's title, where a view loaded it and the reader may see the parent. */
  parent_title?: string;
  /** The parent's deadline, where a view loaded it and the reader may see the parent. */
  parent_deadline?: Moment;
  requires: string[];
  prefers: string[];
  recurrence: Recurrence | null;
  attachments: Attachment[];
  question: Question | null;
  last_done_at: string | null;
  last_skip_at: string | null;
  claim: {
    id: string;
    agent: string;
    user: string | null;
    expires_at: string;
    side_effects: boolean;
  } | null;
  revision: number;
  created_at: string;
  updated_at: string;
  /** Set only on the result of a write that an agent made over another claim; never stored. */
  warning?: string;
  created_by: { user: string | null; agent: string | null };
}

export interface ActivityEntry {
  id: number;
  task_id: string;
  kind: string;
  body: string;
  data: Record<string, unknown>;
  happened_at: string;
  recorded_at: string;
  author: { user: string | null; agent: string | null };
}

const iso = (d: Date | null): string | null => (d ? d.toISOString() : null);

export function actorFromColumns(kind: string, user: string | null, agent: string | null): Actor {
  if (kind === "user") return { kind: "user", user: user as string };
  if (kind === "agent") return { kind: "agent", agent: agent as string };
  return { kind: "anyone" };
}

// biome-ignore lint/suspicious/noExplicitAny: raw pg row
export function taskFromRow(r: any): Task {
  const actor = actorFromColumns(r.actor_kind, r.actor_user, r.actor_agent);
  return {
    id: r.id,
    seq: r.seq,
    title: r.title,
    brief: r.brief,
    next_action: r.next_action,
    done_means: r.done_means,
    owner: r.owner_id,
    visibility: r.visibility,
    next_actor: actor,
    actor_since: r.actor_since.toISOString(),
    state: r.state,
    close_reason: r.close_reason,
    closed_at: iso(r.closed_at),
    waiting: r.waiting_kind
      ? {
          kind: r.waiting_kind,
          for: r.waiting_for,
          task_id: r.waiting_task_id,
          since: r.waiting_since.toISOString(),
          follow_up: momentFromColumns(r.follow_up_date, r.follow_up_at),
        }
      : null,
    available_from: momentFromColumns(r.available_from_date, r.available_from_at),
    available_rule: r.available_rule,
    target: momentFromColumns(r.target_date, r.target_at),
    target_rule: r.target_rule,
    deadline: momentFromColumns(r.deadline_date, r.deadline_at),
    expires: momentFromColumns(r.expires_date, r.expires_at),
    area: r.area,
    parent_id: r.parent_id ?? null,
    // Rows reactivated before writeTask cleared the link may still hold a stale one.
    merged_into: CLOSED_STATES.includes(r.state) ? (r.merged_into ?? null) : null,
    external_keys: r.external_keys ?? {},
    ...(r.open_parts ? { open_parts: r.open_parts } : {}),
    ...(r.parent_title != null ? { parent_title: r.parent_title } : {}),
    ...(r.parent_deadline_date != null || r.parent_deadline_at != null
      ? {
          parent_deadline: momentFromColumns(
            r.parent_deadline_date,
            r.parent_deadline_at,
          ) as Moment,
        }
      : {}),
    requires: r.requires,
    prefers: r.prefers,
    recurrence: r.recurrence,
    attachments: r.attachments,
    question: r.question ?? null,
    last_done_at: iso(r.last_done_at),
    last_skip_at: iso(r.last_skip_at),
    claim: r.claim_id
      ? {
          id: r.claim_id,
          agent: r.claim_agent,
          user: r.claim_user,
          expires_at: r.claim_expires_at.toISOString(),
          side_effects: r.claim_side_effects,
        }
      : null,
    revision: r.revision,
    created_at: r.created_at.toISOString(),
    updated_at: r.updated_at.toISOString(),
    created_by: { user: r.created_by_user, agent: r.created_by_agent },
  };
}

// biome-ignore lint/suspicious/noExplicitAny: raw pg row
export function activityFromRow(r: any): ActivityEntry {
  return {
    id: r.id,
    task_id: r.task_id,
    kind: r.kind,
    body: r.body,
    data: r.data,
    happened_at: r.happened_at.toISOString(),
    recorded_at: r.recorded_at.toISOString(),
    author: { user: r.author_user, agent: r.author_agent },
  };
}

// ---- Input schemas (shared by REST, MCP and CLI) ----

/** A moment: rough text ("sat", "tomorrow 9am", "2026-10-03") or {date} / {at}. */
export const MomentInput = z.union([
  z.string(),
  z.object({ date: z.string() }).strict(),
  z.object({ at: z.string() }).strict(),
]);

/**
 * Next actor as text: "me", "anyone", a household user id ("sam"), or "agent:<name>".
 * Structured form is also accepted.
 */
export const ActorInput = z.union([
  z.string(),
  z.object({ kind: z.literal("user"), user: z.string() }),
  z.object({ kind: z.literal("agent"), agent: z.string() }),
  z.object({ kind: z.literal("anyone") }),
]);

export const OffsetRuleInput = z
  .object({ anchor: z.enum(["deadline", "expires"]), offset_days: z.number().int() })
  .strict();

export const RecurrenceInput = z
  .object({
    mode: z.enum(["after_completion", "since_done"]),
    every_days: z.number().int().min(1).max(3650),
  })
  .strict();

const nullable = <T extends z.ZodType>(t: T) => t.nullable().optional();

const COLLAPSE_HOW =
  "<details><summary>Label</summary>, then a blank line, the Markdown, a blank line, </details> (without the blank lines the inside shows as plain text)";

/** Advertised to agents through the MCP schemas, so the web view they write for stays readable. */
export const BRIEF_DESCRIPTION = `Short current situation, rendered as Markdown (GitHub-flavoured; no images). Keep it scannable on a phone: lead with a 1-2 line status summary, separate paragraphs with blank lines, use bullet lists for findings or options instead of one dense paragraph, and wrap paths/globs/metric names/commands in backticks so * and _ don't trigger italics. Put long detail (research, dossiers, pasted email) in a note, or collapse it at the end of the brief with ${COLLAPSE_HOW}.`;
/**
 * The id from your own claim. An agent changing a task that is claimed must pass the claim's id,
 * so a second conversation running as the same agent can't move on work another one holds.
 */
export const ClaimIdInput = z
  .string()
  .max(100)
  .optional()
  .describe(
    "The claim id your own claim_next returned, when you hold the task's claim. Without it (or with another claim's id) an agent's change still goes through, but is recorded as made over that claim and comes back with a warning; a note alone needs none. Releasing a claim you don't hold is refused.",
  );

export const NOTE_DESCRIPTION = `Rendered as Markdown (GitHub-flavoured; no images). Lead with the finding in a line or two, use short bullets for multi-point updates, and wrap paths/globs/identifiers in backticks; collapse long supporting material with ${COLLAPSE_HOW}.`;

const AREA_PATTERN = /^[a-z0-9][a-z0-9_-]{0,39}$/;

/** An area name: one word, case-insensitive, a leading "#" allowed; "" clears it. */
export const AreaInput = z.string().max(41);

/** The stored form of an area, or null to clear it. */
export function normalizeArea(v: string | null): string | null {
  const a = v?.trim().replace(/^#/, "").toLowerCase() || null;
  if (a === "none") throw new ValidationError('"none" means no area, so it can\'t be one');
  if (a !== null && !AREA_PATTERN.test(a)) {
    throw new ValidationError(
      `"${v}" isn't an area: use one word of letters, digits, - or _ (e.g. home, tuit, cluster)`,
    );
  }
  return a;
}

/**
 * A capture like "#tuit fix the feed" or "fix the feed #tuit" names its area. Only a single
 * leading or trailing tag counts, so "#123" inside a title stays text.
 */
export function splitAreaTag(title: string): { title: string; area: string | null } {
  const t = title.trim();
  const lead = /^#([a-z0-9][a-z0-9_-]{0,39})\s+(\S.*)$/i.exec(t);
  if (lead?.[1] && lead[2] && !/^(\d+|none)$/i.test(lead[1])) {
    return { title: lead[2], area: lead[1].toLowerCase() };
  }
  const trail = /^(.*\S)\s+#([a-z0-9][a-z0-9_-]{0,39})$/i.exec(t);
  if (trail?.[1] && trail[2] && !/^(\d+|none)$/i.test(trail[2])) {
    return { title: trail[1], area: trail[2].toLowerCase() };
  }
  return { title, area: null };
}

export const TaskFieldsInput = z
  .object({
    title: z.string().min(1).max(500),
    brief: z.string().max(20_000).describe(BRIEF_DESCRIPTION),
    next_action: z.string().max(2000),
    done_means: z.string().max(2000),
    visibility: z.enum(["household", "private"]),
    next_actor: ActorInput,
    available_from: nullable(MomentInput),
    available_rule: nullable(OffsetRuleInput),
    target: nullable(MomentInput),
    target_rule: nullable(OffsetRuleInput),
    deadline: nullable(MomentInput),
    expires: nullable(MomentInput),
    area: nullable(AreaInput),
    parent_id: nullable(z.string().max(40)).describe(
      "Make this a part of another task (null to detach). One level only: a part can't have parts, and routines can't be parents or parts. A new part takes its parent's area and visibility unless given.",
    ),
    requires: z.array(z.string().min(1).max(50)).max(20),
    prefers: z.array(z.string().min(1).max(50)).max(20),
    recurrence: nullable(RecurrenceInput),
    question: z.null().optional(),
  })
  .partial()
  .strict();

export const MAX_EXTERNAL_KEYS = 50;

export const ExternalKeyName = z.string().min(1).max(200);
export const ExternalKeyValue = z.string().max(2000);

export const ExternalKeysInput = z
  .record(ExternalKeyName, ExternalKeyValue)
  .refine((m) => Object.keys(m).length <= MAX_EXTERNAL_KEYS, {
    message: `A task can have at most ${MAX_EXTERNAL_KEYS} external keys`,
  })
  .describe(
    "Machine-managed correlation keys (key -> short string value) kept out-of-band from the human brief. Unioned onto the surviving task on merge.",
  );

export const ExternalKeysPatchInput = z
  .record(ExternalKeyName, ExternalKeyValue.nullable())
  .describe(
    "Patch external_keys: string values add or update keys; null removes a key. Unmentioned keys stay untouched.",
  );

export const CreateTaskInput = TaskFieldsInput.extend({
  title: z.string().min(1).max(500),
  /** For routines: when it was last actually done, so it doesn't appear due immediately. */
  last_done: MomentInput.optional(),
  /**
   * Create the task already claimed by the calling agent, for work it starts on at once. Only
   * when next_actor is that agent: nobody else can claim it, and its own inbox isn't woken.
   */
  claim: z
    .object({
      lease_minutes: z
        .number()
        .int()
        .min(1)
        .max(24 * 60)
        .optional(),
      side_effects: z.boolean().optional(),
    })
    .strict()
    .optional()
    .describe(
      "Agents only, with next_actor your own agent: create it already claimed by you (lease and side_effects as for claim_next), for work you start on now in this conversation. It doesn't wake your own inbox. Keep the returned task.claim.id and pass it as claim_id on every later change.",
    ),
  priority: PriorityInput.optional().describe(
    "The priority for it of the person you act for (P1 if left out), set as it is created. As with set_priority, only on that person's say-so.",
  ),
  external_keys: ExternalKeysInput.optional(),
  idempotency_key: z.string().max(200).optional(),
}).strict();
export type CreateTaskInput = z.infer<typeof CreateTaskInput>;

export const UpdateTaskInput = TaskFieldsInput.extend({
  external_keys: ExternalKeysPatchInput.optional(),
  expected_revision: z.number().int().optional(),
  claim_id: ClaimIdInput,
  idempotency_key: z.string().max(200).optional(),
}).strict();
export type UpdateTaskInput = z.infer<typeof UpdateTaskInput>;

export const WaitingInput = z
  .object({
    kind: z.enum(["reply", "until", "task"]),
    for: z.string().max(500).optional(),
    task_id: z.string().optional(),
    follow_up: MomentInput.optional(),
  })
  .strict();

export const NOTE_KINDS = ["note", "research", "decision", "attempt"] as const;

export const CheckpointInput = z
  .object({
    note: z.string().min(1).max(20_000).describe(NOTE_DESCRIPTION),
    kind: z.enum(NOTE_KINDS).optional(),
    brief: z.string().max(20_000).optional().describe(BRIEF_DESCRIPTION),
    next_action: z.string().max(2000).optional(),
    next_actor: ActorInput.optional(),
    state: z.enum(["open", "waiting"]).optional(),
    waiting: WaitingInput.optional(),
    external_keys: ExternalKeysPatchInput.optional(),
    resurface_in_days: z.number().int().min(1).max(365).optional(),
    release_claim: z.boolean().optional(),
    expected_revision: z.number().int().optional(),
    claim_id: ClaimIdInput,
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type CheckpointInput = z.infer<typeof CheckpointInput>;

export const MAX_ATTACHMENTS = 50;
export const MIN_QUESTION_OPTIONS = 2;
export const MAX_QUESTION_OPTIONS = 6;

export const QuestionOptionInput = z.union([
  z.string().min(1).max(120),
  z
    .object({
      label: z.string().min(1).max(120),
      description: z.string().max(300).optional(),
      recommended: z.boolean().optional(),
    })
    .strict(),
]);

export function normalizeQuestionOptions(
  raw: z.infer<typeof QuestionOptionInput>[],
): QuestionOption[] {
  const seen = new Set<string>();
  const out: QuestionOption[] = [];
  for (const item of raw) {
    const label = (typeof item === "string" ? item : item.label).trim();
    if (!label) throw new ValidationError("Each option needs a non-empty label");
    const key = label.toLowerCase();
    if (seen.has(key)) throw new ValidationError(`Duplicate option "${label}"`);
    seen.add(key);
    if (typeof item === "string") {
      out.push({ label });
    } else {
      const desc = item.description?.trim();
      out.push({
        label,
        ...(desc ? { description: desc } : {}),
        ...(item.recommended ? { recommended: true } : {}),
      });
    }
  }
  return out;
}

export const AskQuestionInput = z
  .object({
    to: ActorInput,
    prompt: z.string().min(1).max(500),
    options: z.array(QuestionOptionInput).min(MIN_QUESTION_OPTIONS).max(MAX_QUESTION_OPTIONS),
    return_to: ActorInput.optional(),
    note: z.string().max(20_000).optional().describe(NOTE_DESCRIPTION),
    brief: z.string().max(20_000).optional().describe(BRIEF_DESCRIPTION),
    next_action: z.string().max(2000).optional(),
    expected_revision: z.number().int().optional(),
    claim_id: ClaimIdInput,
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type AskQuestionInput = z.infer<typeof AskQuestionInput>;

export const AnswerQuestionInput = z
  .object({
    answer: z.string().min(1).max(2000),
    note: z.string().max(20_000).optional().describe(NOTE_DESCRIPTION),
    expected_revision: z.number().int().optional(),
    claim_id: ClaimIdInput,
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type AnswerQuestionInput = z.infer<typeof AnswerQuestionInput>;

export const ATTACH_URL_DESCRIPTION =
  "An http(s) link to the file, e.g. a Google Drive share link. Tuit keeps only the link: upload the file with your own tools first. Anyone who can see the task sees the link, but opening it depends on the file's own sharing settings.";

export const AttachInput = z
  .object({
    url: z.string().min(1).max(2048).describe(ATTACH_URL_DESCRIPTION),
    title: z
      .string()
      .max(300)
      .optional()
      .describe("What the file is, as a person would name it (defaults to the link's address)"),
    mime_type: z.string().max(200).optional(),
    expected_revision: z.number().int().optional(),
    claim_id: ClaimIdInput,
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type AttachInput = z.infer<typeof AttachInput>;

export const DetachInput = z
  .object({
    attachment_id: z.string().min(1).max(100),
    expected_revision: z.number().int().optional(),
    claim_id: ClaimIdInput,
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type DetachInput = z.infer<typeof DetachInput>;

/** What happens to a task's open parts when it is closed. */
export const OpenPartsInput = z
  .enum(["done", "expire", "detach"])
  .optional()
  .describe(
    'Required when the task has open parts: "done" closes them as done too, "expire" marks them no longer relevant, "detach" keeps them as separate tasks.',
  );

export const CompleteInput = z
  .object({
    /** When it was actually done ("yesterday", "thu", an ISO instant). Defaults to now. */
    at: MomentInput.optional(),
    note: z.string().max(20_000).optional().describe(NOTE_DESCRIPTION),
    open_parts: OpenPartsInput,
    expected_revision: z.number().int().optional(),
    claim_id: ClaimIdInput,
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type CompleteInput = z.infer<typeof CompleteInput>;

export const CloseInput = z
  .object({
    state: z.enum(["expired", "shelved"]),
    reason: z.string().max(2000).optional(),
    open_parts: OpenPartsInput,
    expected_revision: z.number().int().optional(),
    claim_id: ClaimIdInput,
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type CloseInput = z.infer<typeof CloseInput>;

export const MergeInput = z
  .object({
    into: z.string().min(1).max(40).describe("Surviving task id that absorbs this task"),
    note: z.string().max(20_000).optional().describe(NOTE_DESCRIPTION),
    brief: z.string().max(20_000).optional().describe(BRIEF_DESCRIPTION),
    next_action: z.string().max(2000).optional(),
    expected_revision: z.number().int().optional(),
    target_expected_revision: z.number().int().optional(),
    claim_id: ClaimIdInput,
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type MergeInput = z.infer<typeof MergeInput>;

export const SnoozeInput = z.object({ until: MomentInput.nullable() }).strict();

export const ClaimInput = z
  .object({
    lease_minutes: z
      .number()
      .int()
      .min(1)
      .max(24 * 60)
      .optional(),
    side_effects: z.boolean().optional(),
    task_id: z.string().optional(),
    areas: z.array(AreaInput).min(1).max(20).optional(),
    priorities: z
      .array(PriorityInput)
      .min(1)
      .max(PRIORITIES.length)
      .optional()
      .describe(
        'Only tasks the person you act for has at one of these priorities (unset counts as P1), e.g. ["P0"] for a lane kept free for P0 work.',
      ),
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();
export type ClaimInput = z.infer<typeof ClaimInput>;
