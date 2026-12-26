import type { Clock } from "../clock.ts";
import type { Database } from "../db/db.ts";
import { ConflictError, ForbiddenError, NotFoundError, ValidationError } from "./errors.ts";
import { type FeedPage, listChanges, notifyLive } from "./feed.ts";
import {
  addEvent,
  newId,
  openPartsSql,
  parentSql,
  shownTaskSql,
  type TaskService,
  type UserInfo,
  visibleSql,
} from "./tasks.ts";
import { local, momentFromColumns } from "./time.ts";
import {
  DEFAULT_PRIORITY,
  normalizeArea,
  type Principal,
  type Priority,
  priorityFromRank,
  type Task,
  taskFromRow,
} from "./types.ts";
import {
  type Assessment,
  type Attention,
  areaFilter,
  assess,
  compareBy,
  type Explanation,
  evaluateQueue,
  explainTask,
  hiddenByArea,
  inAreas,
  NO_HIDDEN_AREAS,
  parseQueueConfig,
  type QueueConfig,
  type QueueItem,
  type QueueResult,
  queueChecks,
  statusOf,
  type TaskStatus,
  toItem,
} from "./views.ts";

/** How many tasks the day's list ("Today") is made from each morning. */
export const NOW_PLAN_SIZE = 5;
/** How many of the remaining tasks Now shows before offering more. */
export const NOW_PAGE_SIZE = 50;
// Now shows every eligible task, so as a queue it has no limit worth speaking of.
export const NOW_CONFIG: QueueConfig = parseQueueConfig({
  actor: "me_or_anyone",
  visible_limit: 200,
});
/**
 * A `limit` from a query string: a positive whole number, or "all". Anything else means the
 * default.
 */
export function nowLimit(raw: string | undefined): number | undefined {
  if (raw === "all") return Number.POSITIVE_INFINITY;
  const n = Number(raw);
  return raw && Number.isInteger(n) && n > 0 ? n : undefined;
}

/** "Enough for now" lasts until this local hour tomorrow. */
const DAY_STARTS_AT_HOUR = 4;

export interface Queue {
  id: string;
  name: string;
  owner: string;
  visibility: "household" | "private";
  enabled: boolean;
  config: QueueConfig;
  revision: number;
  created_at: string;
  updated_at: string;
  created_by_agent: string | null;
}

/** Effective area setting for a person, combining household default and personal override. */
export interface AreaSetting {
  area: string;
  /** Effective value for this caller: personal override if set, else household default (false). */
  hidden_by_default: boolean;
  /** Household-wide default for this area, used for anyone without a personal override. */
  default_hidden_by_default: boolean;
  /** This user's personal override, or null when inheriting default_hidden_by_default. */
  user_hidden_by_default: boolean | null;
  updated_at: string | null;
  updated_by: { user: string | null; agent: string | null };
}

export type AreaSettingScope = "user" | "default";

/** A hidden area's tasks that would otherwise be on the person's Now. */
export interface HiddenAreaSummary {
  area: string;
  count: number;
  /** When the longest-waiting of them became the person's (or anyone's) turn. */
  oldest_since: string;
}

export const BROWSE_STATES = [
  "active",
  "open",
  "waiting",
  "closed",
  "done",
  "expired",
  "shelved",
  "all",
] as const;
export type BrowseState = (typeof BROWSE_STATES)[number];

export function parseBrowseState(raw: string | undefined): BrowseState | undefined {
  return raw && (BROWSE_STATES as readonly string[]).includes(raw)
    ? (raw as BrowseState)
    : undefined;
}

/**
 * Area selection for browsing tasks.
 * - `delta`: starts from the user's default-on areas (all non-hidden areas plus "none"), then
 *   adds `include` and removes `exclude`.
 * - `only`: explicitly shows only the listed areas (may be empty when all are toggled off).
 */
export type BrowseAreaFilter =
  | { kind: "delta"; include: string[]; exclude: string[] }
  | { kind: "only"; areas: string[] };

export const DEFAULT_BROWSE_AREA_FILTER: BrowseAreaFilter = {
  kind: "delta",
  include: [],
  exclude: [],
};

function parseAreaList(raw: string | string[] | undefined): string[] {
  if (!raw) return [];
  const parts = (Array.isArray(raw) ? raw : [raw]).flatMap((v) => v.split(","));
  const out = new Set<string>();
  for (const part of parts) {
    const clean = areaFilter(part);
    if (clean && clean !== "-") out.add(clean);
  }
  return [...out].sort();
}

export function parseBrowseAreaFilter(params: {
  area?: string | string[];
  include_area?: string | string[];
  exclude_area?: string | string[];
}): BrowseAreaFilter {
  const rawAreas = Array.isArray(params.area)
    ? params.area
    : params.area !== undefined
      ? [params.area]
      : [];
  const trimmed = rawAreas.map((v) => v.trim()).filter(Boolean);
  if (trimmed.length > 0) {
    if (trimmed.length === 1 && trimmed[0] === "-") {
      return { kind: "only", areas: [] };
    }
    return { kind: "only", areas: parseAreaList(trimmed) };
  }
  return {
    kind: "delta",
    include: parseAreaList(params.include_area),
    exclude: parseAreaList(params.exclude_area),
  };
}

export function toggleBrowseAreaFilter(
  filter: BrowseAreaFilter,
  target: string,
  opts: { hiddenByDefault: ReadonlySet<string>; allAreas: string[]; hasNoArea: boolean },
): BrowseAreaFilter {
  const key = areaFilter(target);
  const allKeys = [...opts.allAreas, ...(opts.hasNoArea ? ["none"] : [])];
  const defaultOn = new Set(allKeys.filter((k) => k === "none" || !opts.hiddenByDefault.has(k)));

  if (filter.kind === "only") {
    const next = new Set(filter.areas);
    if (next.has(key)) next.delete(key);
    else next.add(key);
    if (next.size === defaultOn.size && [...next].every((k) => defaultOn.has(k))) {
      return DEFAULT_BROWSE_AREA_FILTER;
    }
    return { kind: "only", areas: [...next].sort() };
  }

  const include = new Set(filter.include);
  const exclude = new Set(filter.exclude);
  const isHidden = key !== "none" && opts.hiddenByDefault.has(key);
  if (isHidden) {
    if (include.has(key)) include.delete(key);
    else {
      include.add(key);
      exclude.delete(key);
    }
  } else {
    if (exclude.has(key)) exclude.delete(key);
    else {
      exclude.add(key);
      include.delete(key);
    }
  }
  return { kind: "delta", include: [...include].sort(), exclude: [...exclude].sort() };
}

export function applyBrowseAreaFilterParams(
  params: URLSearchParams,
  filter: BrowseAreaFilter,
): void {
  if (filter.kind === "only") {
    params.set("area", filter.areas.length > 0 ? filter.areas.join(",") : "-");
    return;
  }
  if (filter.include.length > 0) params.set("include_area", filter.include.join(","));
  if (filter.exclude.length > 0) params.set("exclude_area", filter.exclude.join(","));
}

export interface BrowseItem {
  task: Task;
  assessment: Assessment | null;
}

export interface BrowseResult {
  state: BrowseState;
  /** Backwards-compatible single explicit area, or null when browsing multiple/default areas. */
  area: string | null;
  area_filter: BrowseAreaFilter;
  q: string;
  items: BrowseItem[];
  total: number;
  more_count: number;
  areas: string[];
  has_no_area: boolean;
  /** Which of `areas` (plus any named filter areas) are hidden by default for this caller. */
  hidden_by_default: string[];
  /** Effective areas currently turned ON (named areas, plus "none" when No area is ON). */
  selected_areas: string[];
  /** True when the area filter matches the caller's defaults (no custom on/off overrides). */
  is_default_areas: boolean;
}

export interface NowView {
  date: string;
  /** The area this view is narrowed to, if any. */
  area: string | null;
  /** Whether that area is hidden by default for this caller (so it shows only when named, as now). */
  area_hidden: boolean;
  /** Whether that area's household default is hidden. */
  area_default_hidden: boolean;
  /** Caller's personal override for that area, or null when inheriting the household default. */
  area_user_hidden: boolean | null;
  /**
   * Active tasks visible to the person in the narrowed area that aren't on their Now
   * (with others or agents, waiting, snoozed, resting, claimed, or held by open parts).
   */
  area_other_count: number;
  /** Areas with active tasks the person can see, for filtering. */
  areas: string[];
  /** Which of `areas` are hidden by default: their tasks show only when the area is named. */
  hidden_by_default: string[];
  /**
   * One line per hidden area holding tasks that would otherwise be on Now (unnarrowed Now only),
   * so a hidden area can't quietly pile up.
   */
  hidden_areas: HiddenAreaSummary[];
  plan: { item: QueueItem; done: boolean }[];
  new_items: QueueItem[];
  /** The other eligible tasks, beyond today's plan and what's new, in order (one page of them). */
  also: QueueItem[];
  /** How many more tasks follow `also`, for a client to page through with a larger limit. */
  more_count: number;
  urgent: QueueItem[];
  enough_until: string | null;
  waiting_count: number;
  /** Items hidden because "enough for now" is on. */
  resting_count: number;
  away: { since: string; expired: number; handed_to_you: number; became_due: number } | null;
}

// biome-ignore lint/suspicious/noExplicitAny: raw pg row
function queueFromRow(r: any): Queue {
  return {
    id: r.id,
    name: r.name,
    owner: r.owner_id,
    visibility: r.visibility,
    enabled: r.enabled,
    config: parseQueueConfig(r.config),
    revision: r.revision,
    created_at: r.created_at.toISOString(),
    updated_at: r.updated_at.toISOString(),
    created_by_agent: r.created_by_agent,
  };
}

// biome-ignore lint/suspicious/noExplicitAny: raw pg row
function areaSettingFromRow(r: any): AreaSetting {
  const defaultHidden = Boolean(r.default_hidden_by_default);
  const userHidden: boolean | null =
    r.user_hidden_by_default === null || r.user_hidden_by_default === undefined
      ? null
      : Boolean(r.user_hidden_by_default);
  const userAt: Date | null = r.user_updated_at ?? null;
  const defAt: Date | null = r.default_updated_at ?? null;
  const useUser = userAt !== null && (defAt === null || userAt >= defAt);
  const updatedAt = useUser ? userAt : defAt;
  return {
    area: r.area,
    hidden_by_default: userHidden ?? defaultHidden,
    default_hidden_by_default: defaultHidden,
    user_hidden_by_default: userHidden,
    updated_at: updatedAt ? updatedAt.toISOString() : null,
    updated_by: useUser
      ? { user: r.user_id ?? null, agent: r.user_updated_by_agent ?? null }
      : { user: r.default_updated_by_user ?? null, agent: r.default_updated_by_agent ?? null },
  };
}

interface PlanRow {
  task_ids: string[];
  seen_ids: string[];
  enough_until: Date | null;
}

/** The list's day starts at 4am local time, so a late night still belongs to the day before. */
function planDay(at: Date): string {
  const l = local(at);
  return (l.hour < DAY_STARTS_AT_HOUR ? l.minus({ days: 1 }) : l).toISODate() as string;
}

export class Board {
  private readonly db: Database;
  private readonly clock: Clock;
  private readonly tasks: TaskService;
  private readonly beforeAccess: () => Promise<void>;

  constructor(db: Database, clock: Clock, tasks: TaskService, beforeAccess: () => Promise<void>) {
    this.db = db;
    this.clock = clock;
    this.tasks = tasks;
    this.beforeAccess = beforeAccess;
  }

  async assessments(p: Principal, now: Date): Promise<Assessment[]> {
    const r = await this.db.query(
      `SELECT ${shownTaskSql("t", 1)}, a.snoozed_until AS att_snoozed_until, a.priority AS att_priority,
         ${openPartsSql("t")}, ${parentSql("t", 1)}
       FROM tasks t LEFT JOIN attention a ON a.task_id = t.id AND a.user_id = $1::text
       WHERE t.state IN ('open', 'waiting') AND ${visibleSql("t", 1)}`,
      [p.userId],
    );
    return r.rows.map((row) => {
      const att: Attention = {
        snoozed_until: row.att_snoozed_until,
        priority: priorityFromRank(row.att_priority),
      };
      return assess(taskFromRow(row), now, att);
    });
  }

  private async users(): Promise<UserInfo[]> {
    return this.tasks.users();
  }

  // ---- Area settings

  /** Effective areas hidden by default for this caller (personal override, else household default). */
  async hiddenAreas(p: Principal): Promise<Set<string>> {
    if (!p.userId) {
      const r = await this.db.query<{ area: string }>(
        "SELECT area FROM area_settings WHERE hidden_by_default",
      );
      return new Set(r.rows.map((x) => x.area));
    }
    const r = await this.db.query<{ area: string }>(
      `SELECT area FROM (
         SELECT area, hidden_by_default FROM user_area_settings WHERE user_id = $1
         UNION ALL
         SELECT s.area, s.hidden_by_default FROM area_settings s
         WHERE NOT EXISTS (
           SELECT 1 FROM user_area_settings u WHERE u.user_id = $1 AND u.area = s.area
         )
       ) eff
       WHERE hidden_by_default`,
      [p.userId],
    );
    return new Set(r.rows.map((x) => x.area));
  }

  /**
   * Settings for areas this person can see on a task, or that no task uses yet; an area only on
   * someone else's private tasks stays unnamed. Pass `includeAll: true` to include visible areas
   * that are still at defaults (for Settings UI).
   */
  async areaSettings(p: Principal, opts: { includeAll?: boolean } = {}): Promise<AreaSetting[]> {
    const sources = opts.includeAll
      ? `SELECT area FROM area_settings
         UNION
         SELECT area FROM user_area_settings WHERE user_id = $1::text
         UNION
         SELECT DISTINCT area FROM tasks t WHERE area IS NOT NULL AND ${visibleSql("t", 1)}`
      : `SELECT area FROM area_settings
         UNION
         SELECT area FROM user_area_settings WHERE user_id = $1::text`;
    const r = await this.db.query(
      `WITH candidate AS (${sources})
       SELECT c.area,
         COALESCE(s.hidden_by_default, false) AS default_hidden_by_default,
         s.updated_at AS default_updated_at,
         s.updated_by_user AS default_updated_by_user,
         s.updated_by_agent AS default_updated_by_agent,
         u.hidden_by_default AS user_hidden_by_default,
         u.user_id AS user_id,
         u.updated_at AS user_updated_at,
         u.updated_by_agent AS user_updated_by_agent
       FROM candidate c
       LEFT JOIN area_settings s ON s.area = c.area
       LEFT JOIN user_area_settings u ON u.area = c.area AND u.user_id = $1::text
       WHERE EXISTS (SELECT 1 FROM tasks t WHERE t.area = c.area AND ${visibleSql("t", 1)})
          OR NOT EXISTS (SELECT 1 FROM tasks t WHERE t.area = c.area)
       ORDER BY c.area`,
      [p.userId],
    );
    return r.rows.map(areaSettingFromRow);
  }

  async setArea(
    p: Principal,
    rawArea: string,
    input: {
      hidden_by_default: boolean | null;
      scope?: AreaSettingScope;
      idempotency_key?: string;
    },
  ): Promise<AreaSetting> {
    const area = normalizeArea(rawArea);
    if (!area) throw new ValidationError("Name an area");
    const scope: AreaSettingScope = input.scope ?? "user";
    if (scope === "default" && input.hidden_by_default === null) {
      throw new ValidationError("Area default must be true or false");
    }
    if (scope === "user" && !p.userId) {
      throw new ForbiddenError("Only a person can change their own area setting");
    }
    return this.tasks.mutate(p, input.idempotency_key, async (c, now) => {
      if (scope === "default") {
        await c.query(
          `INSERT INTO area_settings (area, hidden_by_default, updated_at, updated_by_user, updated_by_agent)
           VALUES ($1, $2, $3, $4, $5)
           ON CONFLICT (area) DO UPDATE SET hidden_by_default = EXCLUDED.hidden_by_default,
             updated_at = EXCLUDED.updated_at, updated_by_user = EXCLUDED.updated_by_user,
             updated_by_agent = EXCLUDED.updated_by_agent`,
          [area, input.hidden_by_default, now, p.userId, p.agent],
        );
        // Household default changed: every open page redraws.
        await notifyLive(c);
      } else if (input.hidden_by_default === null) {
        await c.query("DELETE FROM user_area_settings WHERE user_id = $1 AND area = $2", [
          p.userId,
          area,
        ]);
        await notifyLive(c, p.userId as string);
      } else {
        await c.query(
          `INSERT INTO user_area_settings (user_id, area, hidden_by_default, updated_at, updated_by_agent)
           VALUES ($1, $2, $3, $4, $5)
           ON CONFLICT (user_id, area) DO UPDATE SET hidden_by_default = EXCLUDED.hidden_by_default,
             updated_at = EXCLUDED.updated_at, updated_by_agent = EXCLUDED.updated_by_agent`,
          [p.userId, area, input.hidden_by_default, now, p.agent],
        );
        await notifyLive(c, p.userId as string);
      }
      const r = await c.query(
        `SELECT $2::text AS area,
           COALESCE(s.hidden_by_default, false) AS default_hidden_by_default,
           s.updated_at AS default_updated_at,
           s.updated_by_user AS default_updated_by_user,
           s.updated_by_agent AS default_updated_by_agent,
           u.hidden_by_default AS user_hidden_by_default,
           u.user_id AS user_id,
           u.updated_at AS user_updated_at,
           u.updated_by_agent AS user_updated_by_agent
         FROM (SELECT 1) _
         LEFT JOIN area_settings s ON s.area = $2::text
         LEFT JOIN user_area_settings u ON u.area = $2::text AND u.user_id = $1::text`,
        [p.userId, area],
      );
      return areaSettingFromRow(r.rows[0]);
    });
  }

  /** The change feed, after bringing time-driven events up to date. */
  async changes(p: Principal, after: string | undefined, limit?: number): Promise<FeedPage> {
    await this.beforeAccess();
    return listChanges(this.db, p, after, limit);
  }

  /** A task with its time-derived status for this viewer. */
  async view(p: Principal, taskId: string): Promise<{ task: Task; status: TaskStatus }> {
    const t = await this.tasks.get(p, taskId);
    const openParts = (await this.tasks.parts(p, taskId)).filter(
      (k) => k.state === "open" || k.state === "waiting",
    ).length;
    if (openParts) t.open_parts = openParts;
    if (t.parent_id && !t.deadline) {
      const r = await this.db.query(
        `SELECT deadline_date, deadline_at FROM tasks pt WHERE id = $2 AND ${visibleSql("pt", 1)}`,
        [p.userId, t.parent_id],
      );
      const d = r.rows[0]
        ? momentFromColumns(r.rows[0].deadline_date, r.rows[0].deadline_at)
        : null;
      if (d) t.parent_deadline = d;
    }
    const att = await this.tasks.attention(p, taskId);
    const a = assess(t, this.clock.now(), {
      snoozed_until: att.snoozed_until ? new Date(att.snoozed_until) : null,
      priority: att.priority,
    });
    return { task: t, status: statusOf(a) };
  }

  /** Why is (or isn't) a task in Now or a queue. */
  async explain(p: Principal, taskId: string, queueId?: string): Promise<Explanation> {
    await this.beforeAccess();
    const now = this.clock.now();
    const cfg = queueId ? (await this.getQueue(p, queueId)).config : NOW_CONFIG;
    const all = await this.assessments(p, now);
    const hidden = await this.hiddenAreas(p);
    let target = all.find((a) => a.task.id === taskId);
    if (!target) {
      const t = await this.tasks.get(p, taskId);
      target = assess(t, now, undefined);
    }
    return explainTask(cfg, all, target, p, now, await this.users(), hidden);
  }

  /**
   * Now for this person. While "enough for now" is on, only urgent items come back; the rest is
   * counted in `resting_count` so a client can offer "show anyway". `limit` is how many of the
   * remaining tasks (`also`) to return; the rest are counted in `more_count`.
   */
  async now(p: Principal, opts: { area?: string | null; limit?: number } = {}): Promise<NowView> {
    const view = await this.fullNow(p, opts.area ? areaFilter(opts.area) : null);
    if (!view.enough_until) {
      // Every eligible task is already loaded and ranked, so a large limit costs only the response.
      const limit = Math.max(1, opts.limit ?? NOW_PAGE_SIZE);
      return {
        ...view,
        also: view.also.slice(0, limit),
        more_count: Math.max(0, view.also.length - limit),
      };
    }
    const hidden = [
      ...view.plan.filter((x) => !x.done).map((x) => x.item),
      ...view.new_items,
      ...view.also,
    ];
    // Urgent items already in the list must not disappear along with it.
    const urgent = [...hidden.filter((i) => i.urgent), ...view.urgent];
    return {
      ...view,
      plan: [],
      new_items: [],
      also: [],
      more_count: 0,
      urgent,
      resting_count: hidden.filter((i) => !i.urgent).length,
    };
  }

  /**
   * Narrowing to an area filters what is shown; it never changes the day's plan, which is made
   * from everything that isn't hidden, so switching areas can't reshuffle the list. Tasks in an
   * area hidden by default stay eligible, so naming the area shows them, but never join the plan
   * and show unnarrowed only when urgent.
   */
  private async fullNow(p: Principal, area: string | null = null): Promise<NowView> {
    await this.beforeAccess();
    const now = this.clock.now();
    const users = await this.users();
    const all = await this.assessments(p, now);
    const hidden = await this.hiddenAreas(p);
    const today = planDay(now);
    const eligible = all
      .filter((a) => onNow(a, p, now))
      .sort(compareBy(NOW_CONFIG.order, NOW_CONFIG, now));
    const byId = new Map(eligible.map((a) => [a.task.id, a]));
    const isHidden = (t: Task) => hiddenByArea(NOW_CONFIG, t, hidden);
    // P2 tasks stay on Now, at the bottom, but are never picked for the day's plan.
    const planCandidates = () =>
      eligible
        .filter((a) => !isHidden(a.task) && a.priority !== "P2")
        .slice(0, NOW_PLAN_SIZE)
        .map((a) => a.task.id);

    let plan: PlanRow | undefined;
    // Only the person themself fixes their day's list; an agent peeking at Now mustn't.
    if (p.userId && !p.agent) {
      const r = await this.db.query<PlanRow>(
        "SELECT task_ids, seen_ids, enough_until FROM day_plans WHERE user_id = $1 AND local_date = $2",
        [p.userId, today],
      );
      plan = r.rows[0];
      if (!plan) {
        const ids = planCandidates();
        await this.db.query(
          `INSERT INTO day_plans (user_id, local_date, task_ids, seen_ids, created_at) VALUES ($1, $2, $3, $4, $5)
           ON CONFLICT (user_id, local_date) DO NOTHING`,
          [p.userId, today, ids, eligible.map((a) => a.task.id), now],
        );
        const again = await this.db.query<PlanRow>(
          "SELECT task_ids, seen_ids, enough_until FROM day_plans WHERE user_id = $1 AND local_date = $2",
          [p.userId, today],
        );
        plan = again.rows[0];
      }
    }
    const planIds = [...new Set(plan?.task_ids ?? planCandidates())];
    const seen = new Set(plan?.seen_ids ?? eligible.map((a) => a.task.id));

    const missing = planIds.filter((id) => !byId.has(id));
    const finished = new Map<string, Task>();
    if (missing.length) {
      const r = await this.db.query(
        `SELECT ${shownTaskSql("t", 1)} FROM tasks t WHERE id = ANY($2) AND ${visibleSql("t", 1)}`,
        [p.userId, missing],
      );
      for (const row of r.rows) {
        const t = taskFromRow(row);
        const doneToday =
          (t.state === "done" && planDay(new Date(t.updated_at)) === today) ||
          (!!t.recurrence &&
            !!t.last_done_at &&
            planDay(new Date(t.updated_at)) === today &&
            planDay(new Date(t.last_done_at)) === today);
        if (doneToday) finished.set(t.id, t);
      }
    }
    // The plan fixes which tasks are on today's list, not their order: open ones follow the
    // current ranking, so a priority or a deadline coming close moves them, and ticked ones sink.
    const planView: NowView["plan"] = [
      ...planIds
        .flatMap((id) => byId.get(id) ?? [])
        .sort(compareBy(NOW_CONFIG.order, NOW_CONFIG, now))
        .map((a) => ({ item: toItem(a, now, users), done: false })),
      ...planIds
        .flatMap((id) => finished.get(id) ?? [])
        .map((t) => ({ item: toItem(assess(t, now, undefined), now, users), done: true })),
    ];
    const inPlan = new Set(planIds);
    const rest = eligible.filter((a) => !inPlan.has(a.task.id));
    // A P2 task sorts last, so it never shows as new above everything else.
    const fresh = rest.filter((a) => !seen.has(a.task.id) && a.priority !== "P2");
    const freshIds = new Set(fresh.map((a) => a.task.id));
    // Only what the lists will really show: a hidden-area task left out of them must still be
    // able to show as urgent.
    const listed = (t: Task) => area !== null || !isHidden(t);
    const shownIds = new Set([
      ...planView.filter((x) => !x.done && listed(x.item.task)).map((x) => x.item.task.id),
      ...fresh.filter((a) => listed(a.task)).map((a) => a.task.id),
    ]);

    const urgent = all
      .filter((a) => a.urgent && !shownIds.has(a.task.id))
      .filter((a) => {
        const t = a.task;
        const mine = t.next_actor.kind === "user" && t.next_actor.user === p.userId;
        return mine || t.next_actor.kind === "anyone" || t.owner === p.userId || !p.userId;
      })
      .sort(compareBy(["urgency"], NOW_CONFIG, now));

    const waiting = all.filter(
      (a) =>
        a.task.state === "waiting" &&
        ((a.task.next_actor.kind === "user" && a.task.next_actor.user === p.userId) ||
          a.task.owner === p.userId),
    ).length;

    let away: NowView["away"] = null;
    if (p.userId) {
      const u = await this.db.query<{ last_seen_at: Date | null }>(
        "SELECT last_seen_at FROM now_seen WHERE principal = $1",
        [p.key],
      );
      const lastSeen = u.rows[0]?.last_seen_at;
      if (lastSeen && now.getTime() - lastSeen.getTime() > 3 * 86_400_000) {
        const ev = await this.db.query<{
          type: string;
          data: { to?: { user?: string } };
          n: number;
        }>(
          `SELECT e.type, e.data, count(*)::int AS n FROM events e JOIN tasks t ON t.id = e.task_id
           WHERE e.at > $2 AND ${visibleSql("t", 1)}
             AND e.type IN ('expired', 'handed_off', 'routine_due', 'routine_stale')
           GROUP BY e.type, e.data`,
          [p.userId, lastSeen],
        );
        const count = (pred: (r: (typeof ev.rows)[number]) => boolean) =>
          ev.rows.filter(pred).reduce((s, r) => s + r.n, 0);
        away = {
          since: lastSeen.toISOString(),
          expired: count((r) => r.type === "expired"),
          handed_to_you: count((r) => r.type === "handed_off" && r.data.to?.user === p.userId),
          became_due: count((r) => r.type === "routine_due" || r.type === "routine_stale"),
        };
      }
      await this.db.query(
        `INSERT INTO now_seen (principal, last_seen_at) VALUES ($1, $2)
         ON CONFLICT (principal) DO UPDATE SET last_seen_at = EXCLUDED.last_seen_at`,
        [p.key, now],
      );
    }

    const areaRows = await this.db.query<{ area: string }>(
      `SELECT DISTINCT area FROM tasks t WHERE state IN ('open', 'waiting') AND area IS NOT NULL
         AND ${visibleSql("t", 1)} ORDER BY area`,
      [p.userId],
    );
    const inArea = (t: Task) => (area === null ? !isHidden(t) : inAreas(t, [area]));
    const areas = areaRows.rows.map((r) => r.area);
    const hiddenAreas: HiddenAreaSummary[] = [];
    if (area === null) {
      for (const h of areas.filter((a) => hidden.has(a))) {
        const since = eligible
          .filter((a) => a.task.area === h)
          .map((a) => a.task.actor_since)
          .sort();
        if (since[0]) hiddenAreas.push({ area: h, count: since.length, oldest_since: since[0] });
      }
    }
    const planInArea = planView.filter((x) => inArea(x.item.task));
    const freshInArea = fresh.filter((a) => inArea(a.task));
    const alsoInArea = rest.filter((a) => !freshIds.has(a.task.id) && !a.urgent && inArea(a.task));
    const urgentInArea = urgent.filter((a) => area === null || inAreas(a.task, [area]));
    let areaOtherCount = 0;
    if (area !== null) {
      const shownInArea = new Set([
        ...planInArea.filter((x) => !x.done).map((x) => x.item.task.id),
        ...freshInArea.map((a) => a.task.id),
        ...alsoInArea.map((a) => a.task.id),
        ...urgentInArea.map((a) => a.task.id),
      ]);
      areaOtherCount = all.filter(
        (a) => inAreas(a.task, [area]) && !shownInArea.has(a.task.id),
      ).length;
    }
    let areaDefaultHidden = false;
    let areaUserHidden: boolean | null = null;
    if (area !== null && area !== "none") {
      const ar = await this.db.query<{
        default_hidden: boolean | null;
        user_hidden: boolean | null;
      }>(
        `SELECT s.hidden_by_default AS default_hidden, u.hidden_by_default AS user_hidden
         FROM (SELECT 1) _
         LEFT JOIN area_settings s ON s.area = $2::text
         LEFT JOIN user_area_settings u ON u.area = $2::text AND u.user_id = $1::text`,
        [p.userId, area],
      );
      areaDefaultHidden = Boolean(ar.rows[0]?.default_hidden);
      areaUserHidden =
        ar.rows[0]?.user_hidden === null || ar.rows[0]?.user_hidden === undefined
          ? null
          : Boolean(ar.rows[0]?.user_hidden);
    }
    return {
      date: today,
      area,
      area_hidden: area !== null && hidden.has(area),
      area_default_hidden: areaDefaultHidden,
      area_user_hidden: areaUserHidden,
      area_other_count: areaOtherCount,
      areas,
      hidden_by_default: areas.filter((a) => hidden.has(a)),
      hidden_areas: hiddenAreas,
      plan: planInArea,
      new_items: freshInArea.map((a) => toItem(a, now, users)),
      // Urgent ones already show in the urgent list, which is built from everything.
      also: alsoInArea.map((a) => toItem(a, now, users)),
      more_count: 0,
      // Urgent always shows, hidden area or not.
      urgent: urgentInArea.map((a) => toItem(a, now, users)),
      enough_until:
        plan?.enough_until && plan.enough_until > now ? plan.enough_until.toISOString() : null,
      waiting_count: waiting,
      resting_count: 0,
      away,
    };
  }

  async enoughForNow(p: Principal, on: boolean): Promise<string | null> {
    if (!p.userId || p.agent) throw new ForbiddenError("Only the person can change their own list");
    const view = await this.fullNow(p);
    const now = this.clock.now();
    let until: Date | null = null;
    if (on) {
      const l = local(now);
      const base = l.hour < DAY_STARTS_AT_HOUR ? l : l.plus({ days: 1 });
      until = base
        .set({ hour: DAY_STARTS_AT_HOUR, minute: 0, second: 0, millisecond: 0 })
        .toJSDate();
    }
    // One transaction, so the notification goes out exactly when the change commits.
    const userId = p.userId;
    await this.db.tx(async (c) => {
      await c.query(
        "UPDATE day_plans SET enough_until = $3 WHERE user_id = $1 AND local_date = $2",
        [p.userId, view.date, until],
      );
      await notifyLive(c, userId);
    });
    return until ? until.toISOString() : null;
  }

  /**
   * Set this person's priority for a task. P0 is an explicit "this one first", so it also puts
   * the task on today's list if one has been made, where it then sorts first. P2 is never on the
   * day's plan, so it leaves today's list.
   */
  async setPriority(p: Principal, id: string, priority: Priority): Promise<void> {
    const now = this.clock.now();
    const day = planDay(now);
    // Only a task Now would show goes to the top: one finished today would come back ticked.
    const eligible =
      priority === "P0" &&
      (await this.assessments(p, now)).some((a) => a.task.id === id && onNow(a, p, now));
    await this.tasks.setPriority(p, id, priority, async (c, userId) => {
      if (eligible) {
        await c.query(
          `UPDATE day_plans SET task_ids = array_prepend($3::text, array_remove(task_ids, $3::text)),
             seen_ids = array_append(array_remove(seen_ids, $3::text), $3::text)
           WHERE user_id = $1 AND local_date = $2`,
          [userId, day, id],
        );
      } else if (priority === "P2") {
        await c.query(
          `UPDATE day_plans SET task_ids = array_remove(task_ids, $3::text)
           WHERE user_id = $1 AND local_date = $2`,
          [userId, day, id],
        );
      }
    });
  }

  /**
   * The pin, as the iOS app still sends it: pinning sets P0, and unpinning a P0 task sets P1
   * (unpinning anything else leaves its priority alone).
   */
  async pin(p: Principal, id: string, pinned: boolean): Promise<void> {
    if (pinned) return this.setPriority(p, id, "P0");
    if ((await this.tasks.attention(p, id)).priority === "P0") {
      await this.setPriority(p, id, DEFAULT_PRIORITY);
    }
  }

  // ---- Queues ----

  private queueVisible = "(q.visibility = 'household' OR q.owner_id = $1::text)";

  async listQueues(p: Principal): Promise<Queue[]> {
    const r = await this.db.query(
      `SELECT * FROM queues q WHERE ${this.queueVisible} ORDER BY enabled DESC, name`,
      [p.userId],
    );
    return r.rows.map(queueFromRow);
  }

  async getQueue(p: Principal, id: string): Promise<Queue> {
    const r = await this.db.query(`SELECT * FROM queues q WHERE id = $2 AND ${this.queueVisible}`, [
      p.userId,
      id,
    ]);
    if (!r.rows[0]) throw new NotFoundError(`No queue ${id}`);
    return queueFromRow(r.rows[0]);
  }

  async saveQueue(
    p: Principal,
    input: {
      id?: string;
      name?: string;
      visibility?: "household" | "private";
      enabled?: boolean;
      config?: unknown;
      expected_revision?: number;
      idempotency_key?: string;
    },
  ): Promise<Queue> {
    return this.tasks.mutate(p, input.idempotency_key, async (c, now) => {
      if (!input.id) {
        if (!input.name?.trim()) throw new ValidationError("A queue needs a name");
        const q: Queue = {
          id: newId(),
          name: input.name.trim(),
          owner: p.userId as string,
          visibility: input.visibility ?? "household",
          enabled: input.enabled ?? true,
          config: parseQueueConfig(input.config),
          revision: 1,
          created_at: now.toISOString(),
          updated_at: now.toISOString(),
          created_by_agent: p.agent,
        };
        await c.query(
          `INSERT INTO queues (id, name, owner_id, visibility, enabled, config, revision, created_at, updated_at, created_by_agent)
           VALUES ($1, $2, $3, $4, $5, $6, 1, $7, $7, $8)`,
          [q.id, q.name, q.owner, q.visibility, q.enabled, JSON.stringify(q.config), now, p.agent],
        );
        await addEvent(c, p, "queue_created", { queueId: q.id }, now);
        return q;
      }
      const r = await c.query(
        `SELECT * FROM queues q WHERE id = $2 AND ${this.queueVisible} FOR UPDATE`,
        [p.userId, input.id],
      );
      if (!r.rows[0]) throw new NotFoundError(`No queue ${input.id}`);
      const q = queueFromRow(r.rows[0]);
      if (input.expected_revision !== undefined && input.expected_revision !== q.revision) {
        throw new ConflictError(`Queue changed since revision ${input.expected_revision}`, q);
      }
      if (input.visibility && input.visibility !== q.visibility && q.owner !== p.userId) {
        throw new ForbiddenError("Only the queue's owner can change its visibility");
      }
      const next: Queue = {
        ...q,
        name: input.name?.trim() || q.name,
        visibility: input.visibility ?? q.visibility,
        enabled: input.enabled ?? q.enabled,
        config: input.config !== undefined ? parseQueueConfig(input.config) : q.config,
        revision: q.revision + 1,
        updated_at: now.toISOString(),
      };
      await c.query(
        "UPDATE queues SET name = $2, visibility = $3, enabled = $4, config = $5, revision = $6, updated_at = $7 WHERE id = $1",
        [
          q.id,
          next.name,
          next.visibility,
          next.enabled,
          JSON.stringify(next.config),
          next.revision,
          now,
        ],
      );
      await addEvent(c, p, "queue_updated", { queueId: q.id }, now);
      return next;
    });
  }

  async runQueue(p: Principal, id: string): Promise<{ queue: Queue; result: QueueResult }> {
    await this.beforeAccess();
    const queue = await this.getQueue(p, id);
    const now = this.clock.now();
    const result = evaluateQueue(
      queue.config,
      await this.assessments(p, now),
      p,
      now,
      await this.users(),
      await this.hiddenAreas(p),
    );
    return { queue, result };
  }

  async previewQueue(p: Principal, config: unknown): Promise<QueueResult> {
    await this.beforeAccess();
    const now = this.clock.now();
    return evaluateQueue(
      parseQueueConfig(config),
      await this.assessments(p, now),
      p,
      now,
      await this.users(),
      await this.hiddenAreas(p),
    );
  }

  /**
   * Everything visible to the person — regardless of whose turn it is, snooze, or resting —
   * filtered by state, on/off area selection (defaulting to non-hidden areas for this person),
   * and search text. Pass `includeHidden: true` to ignore hidden-by-default areas (e.g. Everything open).
   */
  async browse(
    p: Principal,
    opts: {
      q?: string;
      state?: BrowseState;
      area?: string | null;
      areaFilter?: BrowseAreaFilter;
      includeHidden?: boolean;
      limit?: number;
    } = {},
  ): Promise<BrowseResult> {
    await this.beforeAccess();
    const now = this.clock.now();
    const q = (opts.q ?? "").trim();
    const state: BrowseState = opts.state ?? (q ? "all" : "active");
    const filter: BrowseAreaFilter =
      opts.areaFilter ??
      (opts.area ? parseBrowseAreaFilter({ area: opts.area }) : DEFAULT_BROWSE_AREA_FILTER);
    const limit = Math.max(1, opts.limit ?? NOW_PAGE_SIZE);

    const statesFor = (s: BrowseState): string[] | undefined => {
      if (s === "active") return ["open", "waiting"];
      if (s === "closed") return ["done", "expired", "shelved"];
      if (s === "all") return undefined;
      return [s];
    };
    const isActiveOnly = state === "active" || state === "open" || state === "waiting";
    const isClosedOnly =
      state === "closed" || state === "done" || state === "expired" || state === "shelved";
    const targetStates = statesFor(state);
    const [areaInfo, hidden] = await Promise.all([
      this.tasks.areas(p, isActiveOnly ? ["open", "waiting"] : undefined),
      opts.includeHidden ? Promise.resolve(NO_HIDDEN_AREAS) : this.hiddenAreas(p),
    ]);

    const explicitSet = filter.kind === "only" ? new Set(filter.areas) : null;
    const includeSet = filter.kind === "delta" ? new Set(filter.include) : null;
    const excludeSet = filter.kind === "delta" ? new Set(filter.exclude) : null;

    const matchesArea = (t: Task): boolean => {
      const key = t.area ?? "none";
      if (explicitSet) return explicitSet.has(key);
      if (key === "none") return !excludeSet?.has("none");
      return (Boolean(includeSet?.has(key)) || !hidden.has(key)) && !excludeSet?.has(key);
    };

    const singleExplicitArea =
      filter.kind === "only" && filter.areas.length === 1 ? (filter.areas[0] ?? null) : null;
    const emptyExplicit = filter.kind === "only" && filter.areas.length === 0;

    const browseCfg = parseQueueConfig({ actor: "all" });
    const cmpActive = compareBy(["urgency", "priority", "target", "oldest"], browseCfg, now);
    const cmpClosed = (a: Task, b: Task) =>
      (b.closed_at ?? b.updated_at).localeCompare(a.closed_at ?? a.updated_at);

    let items: BrowseItem[];
    let total: number;
    if (emptyExplicit) {
      items = [];
      total = 0;
    } else if (q) {
      const matched = (
        await this.tasks.search(p, q, {
          states: targetStates,
          area: singleExplicitArea ?? undefined,
          limit: Number.POSITIVE_INFINITY,
        })
      ).filter(matchesArea);
      total = matched.length;
      const page = matched.slice(0, limit);
      const hasActive = page.some((t) => t.state === "open" || t.state === "waiting");
      const activeById = hasActive
        ? new Map((await this.assessments(p, now)).map((a) => [a.task.id, a]))
        : new Map<string, Assessment>();
      items = page.map((t) => ({ task: t, assessment: activeById.get(t.id) ?? null }));
    } else if (isActiveOnly) {
      const wanted = new Set(targetStates);
      const allItems = (await this.assessments(p, now))
        .filter((a) => wanted.has(a.task.state) && matchesArea(a.task))
        .sort(cmpActive)
        .map((a) => ({ task: a.task, assessment: a }));
      total = allItems.length;
      items = allItems.slice(0, limit);
    } else if (isClosedOnly) {
      const closed = (
        await this.tasks.list(p, targetStates, { area: singleExplicitArea ?? undefined })
      ).filter(matchesArea);
      closed.sort(cmpClosed);
      total = closed.length;
      items = closed.slice(0, limit).map((task) => ({ task, assessment: null }));
    } else {
      const active = (await this.assessments(p, now))
        .filter((a) => matchesArea(a.task))
        .sort(cmpActive)
        .map((a) => ({ task: a.task, assessment: a }));
      const closed = (
        await this.tasks.list(p, ["done", "expired", "shelved"], {
          area: singleExplicitArea ?? undefined,
        })
      ).filter(matchesArea);
      closed.sort(cmpClosed);
      const allItems = [...active, ...closed.map((task) => ({ task, assessment: null }))];
      total = allItems.length;
      items = allItems.slice(0, limit);
    }

    const extraNamed =
      filter.kind === "only"
        ? filter.areas.filter((a) => a !== "none")
        : filter.include.filter((a) => a !== "none");
    const knownNamed = [...new Set([...areaInfo.areas, ...extraNamed])].sort();
    const hiddenByDefault = knownNamed.filter((a) => hidden.has(a));
    const selectedAreas: string[] = explicitSet
      ? [...explicitSet].sort()
      : [
          ...knownNamed.filter(
            (a) => (Boolean(includeSet?.has(a)) || !hidden.has(a)) && !excludeSet?.has(a),
          ),
          ...(areaInfo.hasNoArea && !excludeSet?.has("none") ? ["none"] : []),
        ];
    const isDefaultAreas =
      filter.kind === "delta" && filter.include.length === 0 && filter.exclude.length === 0;

    return {
      state,
      area: singleExplicitArea,
      area_filter: filter,
      q,
      items,
      total,
      more_count: Math.max(0, total - items.length),
      areas: areaInfo.areas,
      has_no_area: areaInfo.hasNoArea,
      hidden_by_default: hiddenByDefault,
      selected_areas: selectedAreas,
      is_default_areas: isDefaultAreas,
    };
  }

  /** Queues (enabled ones, plus Now) where this task currently appears, for the inspect view. */
  async membership(
    p: Principal,
    taskId: string,
  ): Promise<{ queue: string; id: string | null; explanation: Explanation }[]> {
    const out: { queue: string; id: string | null; explanation: Explanation }[] = [
      { queue: "Now", id: null, explanation: await this.explain(p, taskId) },
    ];
    for (const q of await this.listQueues(p)) {
      if (!q.enabled) continue;
      out.push({ queue: q.name, id: q.id, explanation: await this.explain(p, taskId, q.id) });
    }
    return out;
  }
}

// Hidden areas are left out where Now is shown, not here, so naming an area still finds them.
function onNow(a: Assessment, p: Principal, now: Date): boolean {
  return (
    queueChecks(NOW_CONFIG, a, p, now, NO_HIDDEN_AREAS).every((c) => c.ok) ||
    (a.claim_lapsed && a.task.owner === p.userId)
  );
}
