import { DateTime } from "luxon";
import type { TaskRef, UserInfo } from "./tasks.ts";
import { isDate, type Moment, ZONE } from "./time.ts";
import type { ActivityEntry, Actor, Task } from "./types.ts";
import type { TaskStatus } from "./views.ts";

export interface TaskExportInput {
  task: Task;
  status: TaskStatus;
  activity: ActivityEntry[];
  users: Pick<UserInfo, "id" | "name">[];
  url?: string | null;
  parts?: Task[];
  partOf?: TaskRef | null;
  mergedInto?: TaskRef | null;
  mergedFrom?: TaskRef[];
  waitingOnThis?: TaskRef[];
  waitingOnTask?: TaskRef | null;
  zone?: string;
}

function fmtInstant(iso: string, zone: string): string {
  const dt = DateTime.fromISO(iso, { zone });
  return dt.isValid ? dt.toFormat("yyyy-LL-dd HH:mm ZZ") : iso;
}

function fmtMoment(m: Moment, zone: string): string {
  return isDate(m) ? `${m.date} (all day)` : fmtInstant(m.at, zone);
}

function displayUser(id: string | null, names: Map<string, string>): string {
  if (!id) return "system";
  return names.get(id) ?? id;
}

function displayActor(a: Actor, names: Map<string, string>): string {
  if (a.kind === "anyone") return "anyone";
  if (a.kind === "agent") return `agent:${a.agent}`;
  return displayUser(a.user, names);
}

function displayAuthor(
  a: { user: string | null; agent: string | null },
  names: Map<string, string>,
): string {
  if (a.agent) {
    return a.user ? `agent:${a.agent} (for ${displayUser(a.user, names)})` : `agent:${a.agent}`;
  }
  return displayUser(a.user, names);
}

function activityContext(e: ActivityEntry, names: Map<string, string>): string[] {
  const data = e.data as {
    handed_to?: Actor;
    state?: { from?: string; to?: string };
    waiting?: { for?: string };
    question_asked?: { prompt?: string };
    question_answer?: { prompt?: string; answer?: string };
  };
  const bits: string[] = [];
  if (data.question_answer) bits.push("answered");
  if (data.question_asked && data.handed_to) {
    bits.push(`asked ${displayActor(data.handed_to, names)}`);
  } else if (data.handed_to) {
    bits.push(`handed to ${displayActor(data.handed_to, names)}`);
  }
  if (data.state?.to === "waiting") {
    bits.push(`waiting${data.waiting?.for ? ` for ${data.waiting.for}` : ""}`);
  } else if (data.state?.to === "open" && e.kind !== "state_change") {
    bits.push("back in play");
  }
  return bits;
}

/**
 * Formats a complete task (metadata, question, brief, parts, attachments, and full history)
 * as self-contained plain text suitable for copy-pasting into an agent or external tool.
 * Uses real household display names rather than "you", and explicit timestamps in the
 * household timezone so the pasted context stays unambiguous outside Tuit.
 */
export function formatTaskPlainText(input: TaskExportInput): string {
  const { task: t, status: s } = input;
  const zone = input.zone ?? ZONE;
  const names = new Map(input.users.map((u) => [u.id, u.name]));
  const closed = t.state === "done" || t.state === "expired" || t.state === "shelved";

  const sections: string[] = [`# ${t.title}`];

  const meta: string[] = [];
  meta.push(`ID: ${t.id} (rev ${t.revision})`);
  if (input.url) meta.push(`URL: ${input.url}`);

  if (closed) {
    const details = [
      t.closed_at ? `closed ${fmtInstant(t.closed_at, zone)}` : "",
      t.close_reason,
    ].filter(Boolean);
    meta.push(`State: ${t.state}${details.length ? ` (${details.join(" — ")})` : ""}`);
  } else {
    meta.push(`State: ${t.state}`);
  }

  if (t.area) meta.push(`Area: #${t.area}`);
  if (t.visibility === "private") meta.push("Visibility: private");
  if (s.priority !== "P1") meta.push(`Priority: ${s.priority}`);

  if (!closed) {
    const statusBits = [s.urgent ?? s.label, s.held && s.held !== t.state ? s.held : ""].filter(
      Boolean,
    );
    if (statusBits.length) meta.push(`Status: ${statusBits.join(" · ")}`);
  }
  if (s.snoozed_until) meta.push(`Snoozed until: ${fmtInstant(s.snoozed_until, zone)}`);

  if (!closed) {
    meta.push(
      `Next: ${displayActor(t.next_actor, names)}${t.next_action ? ` — ${t.next_action}` : ""}`,
    );
  }
  meta.push(`Owner: ${displayUser(t.owner, names)}`);
  if (t.done_means) meta.push(`Done means: ${t.done_means}`);

  if (t.waiting) {
    const w = t.waiting;
    let what: string;
    if (w.kind === "task") {
      what = input.waitingOnTask
        ? `on ${input.waitingOnTask.title} (${input.waitingOnTask.id})`
        : w.task_id
          ? `on task ${w.task_id}`
          : "on another task";
    } else if (w.kind === "until") {
      what = w.follow_up ? `until ${fmtMoment(w.follow_up, zone)}` : "until later";
    } else {
      what = w.for ? `for ${w.for}` : "for reply";
    }
    const detail = [
      `since ${fmtInstant(w.since, zone)}`,
      w.kind !== "until" && w.follow_up ? `follow up ${fmtMoment(w.follow_up, zone)}` : "",
    ]
      .filter(Boolean)
      .join("; ");
    meta.push(`Waiting: ${what} (${detail})`);
  }

  if (input.partOf) {
    meta.push(`Part of: ${input.partOf.title} (${input.partOf.id})`);
  } else if (t.parent_id && t.parent_title) {
    meta.push(`Part of: ${t.parent_title} (${t.parent_id})`);
  }

  if (input.mergedInto) {
    meta.push(`Merged into: ${input.mergedInto.title} (${input.mergedInto.id})`);
  }
  if (input.mergedFrom?.length) {
    meta.push(`Merged from: ${input.mergedFrom.map((m) => `${m.title} (${m.id})`).join(", ")}`);
  }
  if (input.waitingOnThis?.length) {
    meta.push(
      `Waiting on this: ${input.waitingOnThis.map((b) => `${b.title} (${b.id})`).join(", ")}`,
    );
  }

  if (t.recurrence) {
    const cadence =
      t.recurrence.mode === "since_done"
        ? `every ${t.recurrence.every_days} days since done`
        : `every ${t.recurrence.every_days} days after completion`;
    const extra = [
      t.last_done_at ? `last done ${fmtInstant(t.last_done_at, zone)}` : "",
      s.routine?.label ?? "",
    ].filter(Boolean);
    meta.push(`Routine: ${cadence}${extra.length ? ` (${extra.join(" · ")})` : ""}`);
  }

  if (t.requires.length) meta.push(`Requires: ${t.requires.join(", ")}`);
  if (t.prefers.length) meta.push(`Prefers: ${t.prefers.join(", ")}`);

  if (t.available_from) meta.push(`Available from: ${fmtMoment(t.available_from, zone)}`);
  if (t.target) meta.push(`Target: ${fmtMoment(t.target, zone)}`);
  if (t.deadline) meta.push(`Deadline: ${fmtMoment(t.deadline, zone)}`);
  if (t.expires) meta.push(`Expires: ${fmtMoment(t.expires, zone)}`);

  if (t.claim) {
    meta.push(
      `Claim: agent:${t.claim.agent} until ${fmtInstant(t.claim.expires_at, zone)}${t.claim.side_effects ? " (side effects)" : ""}`,
    );
  }

  const extKeys = Object.entries(t.external_keys ?? {}).sort(([a], [b]) =>
    a < b ? -1 : a > b ? 1 : 0,
  );
  if (extKeys.length) {
    meta.push("External keys:");
    for (const [k, v] of extKeys) {
      meta.push(v ? `- ${k}: ${v}` : `- ${k}`);
    }
  }

  meta.push(`Created: ${fmtInstant(t.created_at, zone)} by ${displayAuthor(t.created_by, names)}`);
  if (t.updated_at !== t.created_at) {
    meta.push(`Updated: ${fmtInstant(t.updated_at, zone)}`);
  }
  sections.push(meta.join("\n"));

  if (t.question) {
    const q = t.question;
    const qLines = [
      "## Question",
      "",
      q.prompt,
      `Returns to: ${displayActor(q.return_to, names)}`,
      "",
      "Options:",
      ...q.options.map((opt) => {
        const rec = opt.recommended ? " (recommended)" : "";
        const desc = opt.description ? ` — ${opt.description}` : "";
        return `- ${opt.label}${rec}${desc}`;
      }),
    ];
    sections.push(qLines.join("\n"));
  }

  const brief = t.brief.trim();
  if (brief) {
    sections.push(`## Brief\n\n${brief}`);
  }

  if (input.parts?.length) {
    const partLines = input.parts.map((p) => {
      const box =
        p.state === "done" ? "[x]" : p.state === "expired" || p.state === "shelved" ? "[-]" : "[ ]";
      const closedPart = p.state === "done" || p.state === "expired" || p.state === "shelved";
      const detail = closedPart
        ? `${p.id}, ${p.state}${p.close_reason ? `: ${p.close_reason}` : ""}`
        : `${p.id}, ${p.state}, next: ${displayActor(p.next_actor, names)}${p.next_action ? ` — ${p.next_action}` : ""}`;
      return `- ${box} ${p.title} (${detail})`;
    });
    sections.push(`## Parts\n\n${partLines.join("\n")}`);
  }

  if (t.attachments.length) {
    const attLines = t.attachments.map((a) =>
      a.title && a.title !== a.url ? `- ${a.title}: ${a.url}` : `- ${a.url}`,
    );
    sections.push(`## Attachments\n\n${attLines.join("\n")}`);
  }

  if (input.activity.length) {
    const entries = input.activity.map((e) => {
      const when = fmtInstant(e.happened_at, zone);
      const late =
        Math.abs(Date.parse(e.recorded_at) - Date.parse(e.happened_at)) > 3_600_000
          ? ` (recorded ${fmtInstant(e.recorded_at, zone)})`
          : "";
      const author = displayAuthor(e.author, names);
      const ctx = activityContext(e, names);
      const suffix = ctx.length ? ` (${ctx.join(" · ")})` : "";
      const head = `### ${when}${late} · ${author} · ${e.kind}${suffix}`;
      const body = e.body.trim();
      return body ? `${head}\n${body}` : head;
    });
    sections.push(`## History\n\n${entries.join("\n\n")}`);
  }

  return sections.join("\n\n");
}
