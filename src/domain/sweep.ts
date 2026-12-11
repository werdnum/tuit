import type pg from "pg";
import type { Database } from "../db/db.ts";
import { addActivity, addEvent, writeTask } from "./tasks.ts";
import { describeMoment, momentEnd, momentStart } from "./time.ts";
import { type Task, taskFromRow } from "./types.ts";
import { assess, URGENT_DEADLINE_HOURS } from "./views.ts";

/** Insert a once-only marker; true if this is the first time. */
async function firstTime(
  c: pg.PoolClient,
  taskId: string,
  mark: string,
  key: string,
): Promise<boolean> {
  const r = await c.query(
    "INSERT INTO sweep_marks (task_id, mark, mark_key) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING",
    [taskId, mark, key],
  );
  return r.rowCount === 1;
}

async function reopen(c: pg.PoolClient, t: Task, now: Date, note: string): Promise<void> {
  t.state = "open";
  t.waiting = null;
  t.revision += 1;
  t.updated_at = now.toISOString();
  await writeTask(c, t);
  await addActivity(c, null, t.id, "system", note, now, {
    data: { state: { from: "waiting", to: "open" } },
  });
  await addEvent(c, null, "became_available", { taskId: t.id }, now, { reason: note });
}

/**
 * The single owner of time-driven behaviour. Runs before every request and on a timer, so
 * results depend only on the clock, never on whether a background tick happened to run.
 */
export async function sweep(db: Database, now: Date): Promise<void> {
  await db.tx(async (c) => {
    await c.query("SELECT pg_advisory_xact_lock(4242002)");
    const rows = await c.query(
      "SELECT * FROM tasks WHERE state IN ('open', 'waiting') ORDER BY id FOR UPDATE",
    );
    const tasks = rows.rows.map(taskFromRow);
    const states = new Map<string, string>();
    const depIds = tasks.flatMap((t) => (t.waiting?.task_id ? [t.waiting.task_id] : []));
    if (depIds.length) {
      const deps = await c.query<{ id: string; state: string; title: string }>(
        "SELECT id, state, title FROM tasks WHERE id = ANY($1)",
        [depIds],
      );
      for (const d of deps.rows) states.set(d.id, d.state);
    }
    // last_close is the latest closing event on any part. Keying the "all parts closed" marker
    // on it (not on closed_at, which a backdated completion can leave unchanged) brings the
    // parent back after every closing of its last part.
    const parts = new Map<string, { active: number; last_close: string | null }>();
    const partRows = await c.query<{
      parent_id: string;
      active: number;
      last_close: string | null;
    }>(
      `SELECT k.parent_id, count(*) FILTER (WHERE k.state IN ('open', 'waiting'))::int AS active,
              max(e.last)::text AS last_close
       FROM tasks k
       LEFT JOIN LATERAL (
         SELECT max(seq) AS last FROM events
         WHERE task_id = k.id AND type IN ('completed', 'expired', 'state_changed')
       ) e ON true
       WHERE k.parent_id = ANY($1) GROUP BY k.parent_id`,
      [tasks.map((t) => t.id)],
    );
    for (const r of partRows.rows) parts.set(r.parent_id, r);
    for (const t of tasks) {
      const active = parts.get(t.id)?.active;
      if (active) t.open_parts = active;
    }

    for (const t of tasks) {
      if (t.expires && momentEnd(t.expires) <= now) {
        const from = t.state;
        t.state = "expired";
        t.close_reason = `Expired ${describeMoment(t.expires, now)}`;
        t.closed_at = momentEnd(t.expires).toISOString();
        t.waiting = null;
        t.question = null;
        t.claim = null;
        t.revision += 1;
        t.updated_at = now.toISOString();
        await writeTask(c, t);
        await addActivity(
          c,
          null,
          t.id,
          "state_change",
          "Expired: its time passed without it being done",
          now,
          {
            data: { state: { from, to: "expired" } },
          },
        );
        await addEvent(c, null, "expired", { taskId: t.id }, now, { from });
        continue;
      }

      if (t.state === "waiting" && t.waiting?.kind === "until" && t.waiting.follow_up) {
        if (momentStart(t.waiting.follow_up) <= now) {
          await reopen(c, t, now, `The wait ended (${describeMoment(t.waiting.follow_up, now)})`);
        }
      } else if (t.state === "waiting" && t.waiting?.kind === "task" && t.waiting.task_id) {
        const depState = states.get(t.waiting.task_id);
        if (depState === "done") {
          await reopen(c, t, now, "The task this was waiting on is done");
        } else if (depState === "expired" || depState === "shelved") {
          await reopen(
            c,
            t,
            now,
            `The task this was waiting on was ${depState}, not done — check whether this still makes sense`,
          );
        }
      }

      const p = parts.get(t.id);
      if (t.state === "open" && p && p.active === 0 && p.last_close) {
        // The parent was held out of Now while it had open parts; it comes back, once per
        // closing of its last part, for someone to decide whether it's done.
        if (await firstTime(c, t.id, "parts_closed", p.last_close)) {
          await addActivity(
            c,
            null,
            t.id,
            "system",
            "All its parts are closed: is it done, or is there more to do?",
            now,
          );
          // Another hold (a later available_from) still applies; the date-driven path below
          // announces it when that arrives.
          if (assess(t, now, undefined).available) {
            await addEvent(c, null, "became_available", { taskId: t.id }, now, {
              reason: "all its parts are closed",
            });
          }
        }
      }

      const a = assess(t, now, undefined);
      if (
        t.state === "open" &&
        t.available_from &&
        a.available &&
        momentStart(t.available_from) <= now
      ) {
        if (await firstTime(c, t.id, "available", JSON.stringify(t.available_from))) {
          await addEvent(c, null, "became_available", { taskId: t.id }, now, {
            reason: "available_from reached",
          });
        }
      }
      if (a.routine && a.available && t.recurrence) {
        const key = a.routine.due_at.toISOString();
        if (await firstTime(c, t.id, "routine_due", key)) {
          await addEvent(
            c,
            null,
            t.recurrence.mode === "since_done" ? "routine_stale" : "routine_due",
            { taskId: t.id },
            now,
            {
              label: a.routine.label,
            },
          );
        }
      }
      if (
        t.deadline &&
        (momentEnd(t.deadline).getTime() - now.getTime()) / 3_600_000 <= URGENT_DEADLINE_HOURS
      ) {
        if (await firstTime(c, t.id, "deadline", JSON.stringify(t.deadline))) {
          await addEvent(c, null, "deadline_approaching", { taskId: t.id }, now, {
            deadline: t.deadline,
          });
        }
      }
      if (a.follow_up_due && t.waiting?.follow_up) {
        if (await firstTime(c, t.id, "follow_up", JSON.stringify(t.waiting.follow_up))) {
          await addEvent(c, null, "follow_up_due", { taskId: t.id }, now);
        }
      }
      if (t.claim && new Date(t.claim.expires_at) <= now) {
        if (await firstTime(c, t.id, "claim_lapsed", t.claim.id)) {
          const claim = t.claim;
          if (!claim.side_effects) {
            t.claim = null;
            t.revision += 1;
            t.updated_at = now.toISOString();
            await writeTask(c, t);
          }
          await addActivity(
            c,
            null,
            t.id,
            "system",
            claim.side_effects
              ? `agent:${claim.agent}'s claim lapsed. It may have taken external actions — check before retrying.`
              : `agent:${claim.agent}'s claim lapsed; returned to the pool`,
            now,
            { data: { claim } },
          );
          await addEvent(c, null, "claim_lapsed", { taskId: t.id }, now, {
            agent: claim.agent,
            needs_review: claim.side_effects,
          });
        }
      }
    }
  });
}
