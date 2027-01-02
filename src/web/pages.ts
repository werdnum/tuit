import { html, raw } from "hono/html";
import type { DateTime } from "luxon";
import type { TokenInfo } from "../api/auth.ts";
import type { Config } from "../config.ts";
import {
  type AreaSetting,
  applyBrowseAreaFilterParams,
  type BrowseAreaFilter,
  type BrowseItem,
  type BrowseResult,
  type BrowseState,
  DEFAULT_BROWSE_AREA_FILTER,
  NOW_PAGE_SIZE,
  type NowView,
  type Queue,
  toggleBrowseAreaFilter,
} from "../domain/board.ts";
import type { TaskRef, UserInfo } from "../domain/tasks.ts";
import { describeMoment, local, type Moment } from "../domain/time.ts";
import {
  type ActivityEntry,
  PRIORITIES,
  type Principal,
  type Priority,
  type Task,
} from "../domain/types.ts";
import type { Explanation, QueueItem, QueueResult, TaskStatus } from "../domain/views.ts";
import type { Device } from "../notify/channels.ts";
import type { LogEntry, NotifySettings } from "../notify/notifier.ts";
import { CATEGORIES, CATEGORY_LABELS, describeRule } from "../notify/rules.ts";
import {
  activityText,
  actorText,
  agoText,
  areaBadge,
  areaBadgeLink,
  authorHtml,
  momentEditText,
  momentHtml,
  privateBadge,
  QUIET_KINDS,
  stateBadge,
  whenText,
} from "./format.ts";
import { backLink, type Flash, type Html, type LiveMark, page, settingsLink } from "./layout.ts";
import { markdownHtml } from "./markdown.ts";

export interface Ctx {
  me: Principal;
  users: UserInfo[];
  now: Date;
  flash: Flash | null;
  /** Where this page was rendered, for live updates: the feed cursor and the server time. */
  live: LiveMark;
}

const back = (to: string) => html`<input type="hidden" name="back" value="${to}">`;

function doneForm(t: Task, backTo: string): Html {
  // Closing a task with open parts needs a choice about them, which its page asks.
  if (t.open_parts)
    return html`<a class="tick" href="/tasks/${t.id}" aria-label="Done: ${t.title}" title="Done…"></a>`;
  return html`<form class="tickform" method="post" action="/tasks/${t.id}/done">${back(backTo)}<button class="tick" aria-label="Done: ${t.title}" title="Done"></button></form>`;
}

function itemRow(
  item: { task: Task; why: string; urgent?: boolean },
  opts: {
    done?: boolean;
    tick?: boolean;
    backTo: string;
    badge?: boolean;
    area?: boolean;
    menu?: Html;
    /** Show one-tap answer buttons directly in the row when the task has a pending question. */
    inlineQuestion?: boolean;
    /** Give the row an id, so a link can scroll back to it. */
    anchor?: boolean;
  },
): Html {
  const t = item.task;
  const menu = opts.done ? undefined : opts.menu;
  const q = !opts.done && opts.inlineQuestion ? t.question : null;
  const cls = [
    opts.done ? "done" : "",
    item.urgent ? "urgent" : "",
    menu ? "has-menu" : "",
    q ? "has-question" : "",
  ]
    .join(" ")
    .trim();
  const tick = opts.tick !== false;
  const tickHtml = opts.done
    ? html`<span class="tick" role="img" aria-label="Done"></span>`
    : tick
      ? doneForm(t, opts.backTo)
      : "";
  const qBlock = q
    ? html`<div class="row-question ${tick ? "" : "solo"}" data-row-question>
        <div class="row-q-prompt">${q.prompt}</div>
        <form class="row-q-options" method="post" action="/tasks/${t.id}/answer">
          ${back(opts.backTo)}
          <input type="hidden" name="expected_revision" value="${t.revision}">
          ${q.options.map(
            (opt) =>
              html`<button class="${opt.recommended ? "rec" : ""}" name="answer" value="${opt.label}" data-q-option>${opt.label}</button>`,
          )}
        </form>
      </div>`
    : "";
  return html`<li class="${cls}" data-task="${t.id}"${opts.anchor ? raw(` id="t-${t.id}"`) : ""}>
    ${tickHtml}
    <a class="row-main ${tick ? "" : "solo"}" href="/tasks/${t.id}">
      <span class="row-title">${t.title} ${opts.badge ? stateBadge(t) : ""} ${opts.area === false ? "" : areaBadge(t)} ${privateBadge(t)}</span>
      ${item.why || t.parent_title ? html`<span class="row-why">${t.parent_title ? html`<span data-row-part-of>Part of ${t.parent_title}</span>${item.why ? " · " : ""}` : ""}${item.why}</span>` : ""}
    </a>
    ${menu ? html`${qBlock}${menu}` : html`<span class="chev" aria-hidden="true">›</span>${qBlock}`}
  </li>`;
}

const PRIORITY_HINTS: Record<Priority, string> = { P0: "Top", P1: "Normal", P2: "Low" };

/** P0 / P1 / P2 for this person as a segmented control, the current one selected. */
function priorityForm(action: string, backTo: string, current: Priority): Html {
  return html`<form method="post" action="${action}/priority" class="priority" aria-label="Priority" data-priority="${current}">${back(backTo)}<span class="small muted">Priority</span><div class="seg">${PRIORITIES.map(
    (v) =>
      html`<button name="priority" value="${v}" data-p="${v}" aria-pressed="${v === current ? "true" : "false"}" aria-label="Priority ${v}"><b>${v}</b><span>${PRIORITY_HINTS[v]}</span></button>`,
  )}</div></form>`;
}

/**
 * The everyday verbs for a row on Now, so a task can be snoozed, prioritised or filed without
 * opening it. Anything that needs more than a tap (waiting, hand off, notes) stays on its page.
 */
function rowMenu(item: QueueItem, opts: { backTo: string; now: Date; listId: string }): Html {
  const t = item.task;
  const action = `/tasks/${t.id}`;
  const b = back(opts.backTo);
  return html`<details class="rowmenu" name="rowmenu" data-row-menu>
    <summary aria-label="Actions: ${t.title}" title="Actions"></summary>
    <div class="menu">
      <div class="small muted">Snooze until</div>
      <form method="post" action="${action}/snooze" class="presets" aria-label="Snooze">
        ${b}
        ${snoozePresets(opts.now).map((p) => html`<button name="until" value="${p.at}" aria-label="Snooze: ${p.label}">${p.label}</button>`)}
      </form>
      ${priorityForm(action, opts.backTo, item.priority)}
      <div class="menu-verbs">
        ${
          t.recurrence
            ? html`<form method="post" action="${action}/skip">${b}<button>Skip this time</button></form>`
            : ""
        }
        ${
          t.open_parts
            ? html`<form method="get" action="${action}"><button class="danger">No longer relevant…</button></form>`
            : html`<form method="post" action="${action}/close">${b}<input type="hidden" name="expected_revision" value="${t.revision}"><input type="hidden" name="state" value="expired"><button class="danger">No longer relevant</button></form>`
        }
      </div>
      <form method="post" action="${action}/area" class="menu-area">
        ${b}<input type="hidden" name="expected_revision" value="${t.revision}">
        <input type="text" name="area" value="${t.area ?? ""}" list="${opts.listId}" aria-label="Area" placeholder="Area (e.g. home)" autocapitalize="off" autocomplete="off" maxlength="41">
        <button>Set area</button>
      </form>
    </div>
  </details>`;
}

/** "next: Alex" says nothing to Alex about his own list; inline questions show their own prompt. */
function quiet(ctx: Ctx, items: QueueItem[]): QueueItem[] {
  const mine = ctx.users.find((u) => u.id === ctx.me.userId)?.name;
  return items.map((i) => {
    if (mine && i.why === `next: ${mine}`) return { ...i, why: "" };
    if (i.task.question && i.why === `decision: ${i.task.question.prompt}`)
      return { ...i, why: "" };
    return i;
  });
}

function list(rows: Html[], label: string): Html {
  return html`<ul class="list" aria-label="${label}">${rows}</ul>`;
}

function urgentStrip(
  items: QueueItem[],
  backTo: string,
  label = "Time-critical",
  menu?: (i: QueueItem) => Html,
  inlineQuestion = false,
): Html {
  if (items.length === 0) return html``;
  return html`<section class="strip" aria-label="Urgent">
    <h2>${label}</h2>
    ${list(
      items.map((i) => itemRow(i, { backTo, menu: menu?.(i), inlineQuestion })),
      "Urgent",
    )}
  </section>`;
}

function topTitle(title: string, sub?: string): Html {
  return html`<div><div class="title">${title}</div>${sub ? html`<div class="date">${sub}</div>` : ""}</div>${settingsLink()}`;
}

// ---------------------------------------------------------------- Now

function awayBanner(away: NonNullable<NowView["away"]>, ctx: Ctx): Html {
  const bits: Html[] = [];
  if (away.expired) {
    bits.push(html`<a href="/queues/closed">${away.expired} expired</a>`);
  }
  if (away.handed_to_you) bits.push(html`${away.handed_to_you} handed to you`);
  if (away.became_due) {
    bits.push(html`${away.became_due} ${away.became_due === 1 ? "routine" : "routines"} came due`);
  }
  const days = Math.max(
    1,
    Math.round((ctx.now.getTime() - new Date(away.since).getTime()) / 86_400_000),
  );
  return html`<div class="banner" role="status" data-away>
    <strong>Welcome back.</strong>
    ${
      bits.length
        ? html`While you were away (${days} days): ${bits.map((b, i) => html`${i ? ", " : ""}${b}`)}.`
        : html`Nothing slipped while you were away.`
    }
    Here's what matters now.
  </div>`;
}

/** `limit` is how many of "everything else" were asked for, when more than the first page. */
export function nowPage(ctx: Ctx, v: NowView, limit?: number): Html {
  const isUrgentOpen = (x: { item: QueueItem; done: boolean }) => x.item.urgent && !x.done;
  const urgentIds = new Set(v.urgent.map((i) => i.task.id));
  const urgent = [...v.urgent];
  for (const i of [...v.plan.filter(isUrgentOpen).map((x) => x.item), ...v.new_items]) {
    if (i.urgent && !urgentIds.has(i.task.id)) {
      urgentIds.add(i.task.id);
      urgent.push(i);
    }
  }
  const plan = v.plan
    .filter((x) => !isUrgentOpen(x))
    .map((x) => ({ ...x, item: quiet(ctx, [x.item])[0] as QueueItem }));
  const fresh = quiet(
    ctx,
    v.new_items.filter((i) => !i.urgent),
  );
  const enough = v.enough_until !== null;
  const resting = (v as { resting_count?: number }).resting_count ?? 0;
  const also = quiet(ctx, v.also);
  const allDone = plan.length > 0 && plan.every((x) => x.done) && also.length === 0;
  const nothing =
    plan.length === 0 && fresh.length === 0 && urgent.length === 0 && also.length === 0;
  const nowHref = (limit: number | null) => {
    const q = new URLSearchParams({
      ...(v.area ? { area: v.area } : {}),
      ...(limit ? { limit: Number.isFinite(limit) ? String(limit) : "all" } : {}),
    }).toString();
    return q ? `/?${q}` : "/";
  };
  // Acting on a row returns here, so a list expanded past the first page stays expanded.
  const shownLimit = limit && limit > NOW_PAGE_SIZE ? limit : null;
  const self = nowHref(shownLimit);
  const lastShown = v.also[v.also.length - 1];
  const moreHref = `${nowHref((shownLimit ?? NOW_PAGE_SIZE) + NOW_PAGE_SIZE)}${lastShown ? `#t-${lastShown.task.id}` : ""}`;
  const areaName = (a: string) => (a === "none" ? "no area" : `#${a}`);
  const alsoHeading = v.area
    ? `${plan.length || fresh.length ? "Also in" : "In"} ${areaName(v.area)}`
    : plan.length || fresh.length
      ? "Everything else"
      : "Everything";
  // Captures made while narrowed land in that area; "none" is a filter, not an area to file in.
  const fileTo = v.area && v.area !== "none" ? v.area : null;
  const menu = (i: QueueItem) => rowMenu(i, { backTo: self, now: ctx.now, listId: "area-names" });
  const row = (i: QueueItem, done = false) =>
    itemRow(i, { done, backTo: self, area: v.area === null, menu: menu(i), inlineQuestion: true });
  const areaNames = html`<datalist id="area-names">${v.areas
    .filter((a) => a !== "none")
    .map((a) => html`<option value="${a}"></option>`)}</datalist>`;

  const capture = html`<form class="capture" method="post" action="/capture" data-capture>
    ${back(self)}
    ${fileTo ? html`<input type="hidden" name="area" value="${fileTo}">` : ""}
    <input type="text" name="title" aria-label="Capture a task" placeholder="${fileTo ? `Add to #${fileTo}…` : "Add something…"}" autocomplete="off" autocapitalize="sentences" enterkeyhint="done" required maxlength="500">
    <button class="primary" aria-label="Add">Add</button>
  </form>`;

  const hiddenSet = new Set([
    ...v.hidden_by_default,
    ...(v.area && v.area !== "none" && v.area_hidden ? [v.area] : []),
  ]);
  const allNamed = [
    ...new Set([...v.areas, ...(v.area && v.area !== "none" ? [v.area] : [])]),
  ].sort();
  const visibleAreas = allNamed.filter((a) => !hiddenSet.has(a));
  const moreAreas = allNamed.filter((a) => hiddenSet.has(a));
  const activeMoreArea = v.area && hiddenSet.has(v.area) ? v.area : null;
  const chips =
    allNamed.length || v.area
      ? html`<nav class="chips-bar" aria-label="Areas" data-areas>
          <div class="chips-scroll">
            <a href="/" aria-current="${v.area === null ? "true" : "false"}">All</a>
            ${visibleAreas.map(
              (a) =>
                html`<a href="/?area=${encodeURIComponent(a)}" aria-current="${v.area === a ? "true" : "false"}">${areaName(a)}</a>`,
            )}
            ${v.area === "none" ? html`<a href="/?area=none" aria-current="true">no area</a>` : ""}
          </div>
          ${
            moreAreas.length
              ? html`<details class="chip-more" data-areas-more>
                  <summary data-active="${activeMoreArea !== null ? "true" : "false"}">${activeMoreArea ? `More · #${activeMoreArea}` : "More"}</summary>
                  <div class="chip-menu">
                    ${moreAreas.map(
                      (a) =>
                        html`<a href="/?area=${encodeURIComponent(a)}" aria-current="${v.area === a ? "true" : "false"}"><span>#${a}</span><span class="chip-check" aria-hidden="true">${v.area === a ? "✓" : ""}</span></a>`,
                    )}
                    <div class="chip-sep"></div>
                    <a class="chip-manage" href="/settings/areas">Area settings…</a>
                  </div>
                </details>`
              : ""
          }
        </nav>`
      : "";

  // Hidden areas stay findable: a line each on unnarrowed Now, and a switch on the area itself.
  const hiddenLines = v.hidden_areas.length
    ? html`<ul class="hidden-areas muted center" data-hidden-areas>${v.hidden_areas.map(
        (h) =>
          html`<li><a href="/?area=${encodeURIComponent(h.area)}">#${h.area}: ${h.count} hidden, oldest ${Math.max(0, Math.floor((ctx.now.getTime() - new Date(h.oldest_since).getTime()) / 86_400_000))}d</a></li>`,
      )}</ul>`
    : "";
  const hideNote = fileTo
    ? v.area_hidden
      ? v.area_user_hidden === null
        ? "Hidden by default for everyone (off on Now and in More on Tasks, unless urgent)."
        : "Hidden by default for you (off on Now and in More on Tasks, unless urgent)."
      : v.area_default_hidden
        ? "Shown for you (hidden by default for everyone else)."
        : ""
    : "";
  const hideSwitch = fileTo
    ? html`<form method="post" action="/areas/${encodeURIComponent(fileTo)}/hidden" class="center" data-area-hidden="${v.area_hidden}">
        ${back(self)}<input type="hidden" name="on" value="${v.area_hidden ? "0" : "1"}">
        <button class="quiet">${v.area_hidden ? `Show #${fileTo} by default for me` : `Hide #${fileTo} by default for me`}</button>
        ${hideNote ? html`<p class="muted small">${hideNote}</p>` : ""}
        <p class="muted small"><a href="/settings/areas">Manage area defaults</a></p>
      </form>`
    : "";

  const shortlist = enough
    ? html`<section class="calm card" data-enough>
        <div class="big">Enough for now.</div>
        <p class="muted">${resting ? `${resting} ${resting === 1 ? "thing is" : "things are"} resting. ` : ""}The rest will keep. Only time-critical things show until tomorrow morning.</p>
        <form method="post" action="/now/enough">${back(self)}<input type="hidden" name="on" value="0"><button class="quiet">Show anyway</button></form>
      </section>`
    : html`
      ${
        plan.length
          ? html`<h2>Today</h2>${list(
              plan.map((x) => row(x.item, x.done)),
              "Today",
            )}`
          : ""
      }
      ${allDone ? html`<p class="center muted" data-all-done>That's the list. Nicely done.</p>` : ""}
      ${
        fresh.length
          ? html`<h2>${plan.length ? "New since this morning" : "Today"}</h2>${list(
              fresh.map((i) => row(i)),
              plan.length ? "New since this morning" : "Today",
            )}`
          : ""
      }
      ${
        also.length
          ? html`<h2>${alsoHeading}</h2>${list(
              also.map((i) =>
                itemRow(i, {
                  backTo: self,
                  area: v.area === null,
                  menu: menu(i),
                  inlineQuestion: true,
                  anchor: true,
                }),
              ),
              alsoHeading,
            )}`
          : ""
      }
      ${
        v.more_count > 0
          ? html`<p class="center"><a class="btn quiet" href="${moreHref}" data-show-more>Show ${Math.min(v.more_count, NOW_PAGE_SIZE)} more (${v.more_count} left)</a></p>`
          : ""
      }
      ${
        nothing
          ? html`<div class="empty" data-empty>
              <div class="big">${v.area ? `Nothing in ${areaName(v.area)} needs you right now.` : "Nothing needs you right now."}</div>
              ${
                v.area && v.area_other_count > 0
                  ? html`<div>${v.area_other_count} other active ${v.area_other_count === 1 ? "task" : "tasks"} in ${areaName(v.area)} (with others, waiting or resting).</div>
                      <p><a class="btn" href="/tasks?area=${encodeURIComponent(v.area)}" data-browse-area>Browse all in ${areaName(v.area)} →</a></p>`
                  : html`<div>Anything you add above will wait here until it matters.</div>
                      ${v.area ? html`<p><a class="btn quiet" href="/tasks?area=${encodeURIComponent(v.area)}" data-browse-area>Browse all in ${areaName(v.area)} →</a></p>` : ""}`
              }
            </div>`
          : ""
      }
      <div class="actions">
        ${
          plan.length || fresh.length || also.length
            ? html`<form method="post" action="/now/enough">${back(self)}<input type="hidden" name="on" value="1"><button class="wide quiet">Enough for now</button></form>`
            : ""
        }
      </div>`;

  const browseAreaLink =
    v.area && (!nothing || enough)
      ? html`<p class="center"><a class="btn quiet" href="/tasks?area=${encodeURIComponent(v.area)}" data-browse-area>${
          v.area_other_count > 0
            ? `${v.area_other_count} more in ${areaName(v.area)} (with others, waiting or resting) — browse all →`
            : `Browse all in ${areaName(v.area)} →`
        }</a></p>`
      : "";

  const today = local(ctx.now).toFormat("cccc d LLLL");
  return page({
    title: "Now",
    tab: "now",
    flash: ctx.flash,
    live: ctx.live,
    top: topTitle("Now", today),
    body: html`
      ${capture}
      ${chips}
      ${v.away ? awayBanner(v.away, ctx) : ""}
      ${urgentStrip(urgent, self, undefined, menu, true)}
      ${shortlist}
      ${browseAreaLink}
      ${hiddenLines}
      ${hideSwitch}
      ${areaNames}
      ${
        v.waiting_count
          ? html`<p class="center"><a class="btn quiet" href="/queues/waiting">${v.waiting_count} waiting on something →</a></p>`
          : ""
      }
    `,
  });
}

// ---------------------------------------------------------------- Task detail

const ACTION_ICONS = {
  check: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M8.5 12.5l2.5 2.5 4.8-5.5"/></svg>`,
  ),
  reopen: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9 14L4 9l5-5"/><path d="M20 20v-7a4 4 0 0 0-4-4H4"/></svg>`,
  ),
  history: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 12a9 9 0 1 0 3-6.7L3 8"/><path d="M3 3v5h5"/><path d="M12 7v5l3 2"/></svg>`,
  ),
  skip: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polygon points="5 5 14 12 5 19 5 5"/><line x1="19" y1="5" x2="19" y2="19"/></svg>`,
  ),
  handoff: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M8.5 12h7"/><path d="M12.5 8.5L16 12l-3.5 3.5"/></svg>`,
  ),
  question: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M9.5 9.5a2.5 2.5 0 0 1 4.6 1.3c0 1.7-2.1 2-2.1 3.2"/><circle cx="12" cy="17.2" r="0.6" fill="currentColor"/></svg>`,
  ),
  waiting: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 3h12"/><path d="M6 21h12"/><path d="M7 3v4a5 5 0 0 0 5 5 5 5 0 0 0 5-5V3"/><path d="M7 21v-4a5 5 0 0 1 5-5 5 5 0 0 1 5 5v4"/></svg>`,
  ),
  snooze: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z"/></svg>`,
  ),
  shelve: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="4" width="18" height="4.5" rx="1"/><path d="M5 8.5V19a1.5 1.5 0 0 0 1.5 1.5h11A1.5 1.5 0 0 0 19 19V8.5"/><path d="M10 13h4"/></svg>`,
  ),
  cancel: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M9 9l6 6M15 9l-6 6"/></svg>`,
  ),
};

type ActionTone = "accent" | "blue" | "warm" | "indigo" | "muted" | "danger";

function actionRow(opts: {
  title: string;
  sub: string | Html;
  icon: Html;
  tone: ActionTone;
  body: Html;
}): Html {
  return html`<details class="action-row" name="verb">
    <summary>
      <span class="act-ico ${opts.tone}">${opts.icon}</span>
      <span class="act-text">
        <span class="act-title${opts.tone === "danger" ? " danger" : ""}">${opts.title}</span>
        <span class="act-sub">${opts.sub}</span>
      </span>
    </summary>
    <div class="body">${opts.body}</div>
  </details>`;
}

function snoozePresets(now: Date): { label: string; at: string }[] {
  const l = local(now);
  const at = (d: DateTime) => d.set({ second: 0, millisecond: 0 }).toUTC().toISO() as string;
  const out: { label: string; at: string }[] = [];
  if (l.hour < 17) out.push({ label: "This evening", at: at(l.set({ hour: 18, minute: 0 })) });
  out.push({ label: "Tomorrow", at: at(l.plus({ days: 1 }).set({ hour: 8, minute: 0 })) });
  const toSat = (6 - l.weekday + 7) % 7 || 7;
  out.push({ label: "Weekend", at: at(l.plus({ days: toSat }).set({ hour: 9, minute: 0 })) });
  const toMon = (8 - l.weekday) % 7 || 7;
  out.push({ label: "Next week", at: at(l.plus({ days: toMon }).set({ hour: 8, minute: 0 })) });
  return out;
}

export interface Conflict {
  mine: string;
}

export function detailPage(
  ctx: Ctx,
  d: {
    task: Task;
    status: TaskStatus;
    activity: ActivityEntry[];
    showAll: boolean;
    conflict?: Conflict;
    picker: Config["googlePicker"];
    /** Agents with a token, offered by name when handing off. */
    agents: string[];
    /** Tasks mentioned by id in the brief and history, and the one this waits on. */
    refs: Map<string, TaskRef>;
    /** Tasks waiting on this one. */
    blocks: TaskRef[];
    /** Tasks merged into this one. */
    mergedFrom: TaskRef[];
    /** This task's parts that the reader may see. */
    parts: Task[];
    /** Active tasks this one may wait on. */
    waitable: Task[];
    /** Full plain-text export of the task for copying into an agent or external tool. */
    plainText: string;
  },
): Html {
  const { task: t, status: s } = d;
  const self = `/tasks/${t.id}`;
  const rev = html`<input type="hidden" name="expected_revision" value="${t.revision}">`;
  const closed = t.state === "done" || t.state === "expired" || t.state === "shelved";
  const routine = !!t.recurrence;
  const isOwner = t.owner === ctx.me.userId;
  const { users, me, now } = ctx;
  const openParts = d.parts.filter((k) => k.state === "open" || k.state === "waiting").length;
  const partsChoice = (preset: "done" | "expire") =>
    openParts
      ? html`<label class="field"><span>Its ${openParts} open part${openParts === 1 ? "" : "s"}</span><select name="open_parts">
          <option value="done" ${preset === "done" ? "selected" : ""}>Done too</option>
          <option value="expire" ${preset === "expire" ? "selected" : ""}>No longer relevant</option>
          <option value="detach">Keep as separate tasks</option>
        </select></label>`
      : "";
  const parent = t.parent_id ? d.refs.get(t.parent_id) : undefined;
  const mergedInto = t.merged_into ? d.refs.get(t.merged_into) : undefined;

  const statusLine = closed
    ? ""
    : s.urgent
      ? html`<p class="status urgent" data-status>${s.urgent}</p>`
      : s.label || s.held
        ? html`<p class="status" data-status>${s.label || s.held}</p>`
        : "";

  const nextLine = closed
    ? html`<p class="next">${
        t.state === "done"
          ? html`Done ${t.closed_at ? agoText(t.closed_at, now) : ""}.`
          : t.state === "expired"
            ? html`No longer relevant${t.close_reason ? html` — ${t.close_reason}` : ""}.`
            : html`Shelved${t.close_reason ? html` — ${t.close_reason}` : ""}. Still here if it warms up.`
      }</p>`
    : html`<p class="next" data-next>Next: <strong>${actorText(t.next_actor, users, me)}</strong>${t.next_action ? html` — ${t.next_action}` : ""}</p>`;

  const questionBox =
    !closed && t.question
      ? html`<section class="card pad question-card" data-question aria-label="Question">
          <div class="question-head">
            <span class="badge done">Question</span>
            <span class="small muted">Sends back to ${actorText(t.question.return_to, users, me)}</span>
          </div>
          <div class="question-prompt">${t.question.prompt}</div>
          <form method="post" action="${self}/answer" class="question-options">
            ${back(self)}${rev}
            ${t.question.options.map(
              (
                opt,
              ) => html`<button class="${opt.recommended ? "rec" : ""}" name="answer" value="${opt.label}" data-q-option>
                <span class="opt-row"><span>${opt.label}</span>${opt.recommended ? html`<span class="badge done">Recommended</span>` : ""}</span>
                ${opt.description ? html`<span class="opt-desc">${opt.description}</span>` : ""}
              </button>`,
            )}
          </form>
          <details class="question-other">
            <summary>Other answer or add a note…</summary>
            <form method="post" action="${self}/answer">
              ${back(self)}${rev}
              <label class="field"><span>Answer</span><input type="text" name="answer" required placeholder="Type another answer…" list="q-options-${t.id}"></label>
              <datalist id="q-options-${t.id}">${t.question.options.map((opt) => html`<option value="${opt.label}"></option>`)}</datalist>
              <label class="field"><span>Note (optional)</span><textarea name="note" placeholder="Extra context for ${actorText(t.question.return_to, users, me)}…"></textarea></label>
              <button class="wide">Send answer</button>
            </form>
          </details>
        </section>`
      : "";

  const waitingBox =
    t.state === "waiting" && t.waiting
      ? html`<div class="card pad" data-waiting>
          ${waitingText(t, d.refs, now)}
          ${t.waiting.follow_up ? html`<div class="small muted">Follow up ${momentHtml(t.waiting.follow_up, now)}</div>` : ""}
          <form method="post" action="${self}/resume" class="actions">
            ${back(self)}${rev}
            <input type="text" name="note" placeholder="What came back? (optional)" aria-label="What came back">
            <button>It's back with us</button>
          </form>
        </div>`
      : "";

  const blocksBox = d.blocks.length
    ? html`<p class="small muted" data-blocks>Waiting on this: ${d.blocks.map(
        (b, i) => html`${i ? ", " : ""}<a href="/tasks/${b.id}">${b.title}</a>`,
      )}</p>`
    : "";

  const mergedFromBox = d.mergedFrom.length
    ? html`<p class="small muted" data-merged-from>Merged from: ${d.mergedFrom.map(
        (m, i) => html`${i ? ", " : ""}<a href="/tasks/${m.id}">${m.title}</a>`,
      )}</p>`
    : "";

  const snoozed = s.snoozed_until
    ? html`<div class="linkrow small muted" data-snoozed>Snoozed until ${momentHtml({ at: s.snoozed_until }, now)}
        <form class="inline" method="post" action="${self}/snooze">${back(self)}<button class="quiet" name="until" value="">Unsnooze</button></form></div>`
    : "";

  const doneEarlier = (label: string) =>
    actionRow({
      title: label,
      sub: "Log a past completion date",
      icon: ACTION_ICONS.history,
      tone: "accent",
      body: html`<form method="post" action="${self}/done">
        ${back(self)}${partsChoice("done")}
        <div class="presets">
          <button name="at" value="yesterday" formnovalidate>Yesterday</button>
          <button name="at" value="2 days ago" formnovalidate>2 days ago</button>
        </div>
        <label class="field"><span>Or pick a date</span><input type="date" name="date" max="${local(now).toISODate()}" required></label>
        <button class="wide">Record it</button>
      </form>`,
    });

  const primary = closed
    ? html`<form method="post" action="${self}/reopen" class="actions">${back(self)}${rev}<button class="primary wide">${ACTION_ICONS.reopen}Reopen</button></form>`
    : html`<div class="finish-block" data-actions-finish>
        <form method="post" action="${self}/done" class="actions" data-done>${back(self)}${partsChoice("done")}<button class="primary wide">${ACTION_ICONS.check}${routine ? "Did it" : "Done"}</button></form>
        <div class="action-group compact">
          ${doneEarlier(routine ? "Did it earlier…" : "Done earlier…")}
          ${
            routine
              ? html`<form method="post" action="${self}/skip" class="action-row">
                  ${back(self)}
                  <button class="action-btn">
                    <span class="act-ico accent">${ACTION_ICONS.skip}</span>
                    <span class="act-text">
                      <span class="act-title">Skip this time</span>
                      <span class="act-sub">Rest until the next cycle</span>
                    </span>
                  </button>
                </form>`
              : ""
          }
        </div>
      </div>`;

  const handoffOptions = [
    ...users.map((u) => ({
      value: u.id,
      label: u.id === me.userId ? `Me (${u.name})` : u.name,
    })),
    { value: "anyone", label: "Anyone" },
    ...d.agents.map((a) => ({ value: `agent:${a}`, label: `Agent: ${a}` })),
    { value: "agent", label: d.agents.length ? "Another agent…" : "An agent…" },
  ];

  const verbs = closed
    ? ""
    : html`
      <section class="action-section" aria-label="Progress">
        <h2 class="action-heading">Progress</h2>
        <div class="action-group">
          ${actionRow({
            title: "Hand off",
            sub: "Pass the next step to someone else",
            icon: ACTION_ICONS.handoff,
            tone: "blue",
            body: html`<form method="post" action="${self}/handoff">
              ${back(self)}${rev}
              <label class="field"><span>To</span><select name="to">${handoffOptions.map(
                (o) => html`<option value="${o.value}">${o.label}</option>`,
              )}</select></label>
              <label class="field other-agent"><span>Agent name</span><input type="text" name="agent" placeholder="e.g. family-assistant" autocapitalize="off" autocomplete="off"></label>
              <label class="field"><span>Next action</span><input type="text" name="next_action" value="${t.next_action}" placeholder="What should they do next?"></label>
              <label class="field"><span>Note</span><textarea name="note" placeholder="Context for them (optional)"></textarea></label>
              <button class="wide">Hand off</button>
            </form>`,
          })}
          ${actionRow({
            title: "Ask a question",
            sub: "Hand over a choice that returns on answer",
            icon: ACTION_ICONS.question,
            tone: "blue",
            body: html`<form method="post" action="${self}/question">
              ${back(self)}${rev}
              <label class="field"><span>Ask</span><select name="to">${handoffOptions.map(
                (o) => html`<option value="${o.value}">${o.label}</option>`,
              )}</select></label>
              <label class="field other-agent"><span>Agent name</span><input type="text" name="agent" placeholder="e.g. family-assistant" autocapitalize="off" autocomplete="off"></label>
              <label class="field"><span>Question</span><input type="text" name="prompt" required placeholder="e.g. Book 10am plumber or wait for 2nd quote?"></label>
              <label class="field"><span>Options (one per line, 2–6)</span><textarea name="options" required placeholder="Book 10am&#10;Wait for 2nd quote"></textarea></label>
              <label class="field"><span>Note (optional)</span><textarea name="note" placeholder="Extra context (optional)"></textarea></label>
              <button class="wide">Ask and hand off</button>
            </form>`,
          })}
          ${actionRow({
            title: "Waiting for…",
            sub:
              t.state === "waiting"
                ? "Change what this is waiting on"
                : "Blocked on a reply or another task",
            icon: ACTION_ICONS.waiting,
            tone: "warm",
            body: html`<form method="post" action="${self}/waiting">
              ${back(self)}${rev}
              <label class="field"><span>What or who</span><input type="text" name="for" required placeholder="e.g. quote from the plumber"></label>
              <label class="field"><span>Follow up (optional)</span><input type="text" name="follow_up" placeholder="e.g. fri, +3d, 2026-10-10"></label>
              <button class="wide">Mark waiting</button>
            </form>
            ${waitOnTaskForm(self, back(self), rev, d.waitable)}`,
          })}
        </div>
      </section>
      <section class="action-section" aria-label="For you">
        <div class="action-head-row">
          <h2 class="action-heading">For you</h2>
          <span class="action-note">Doesn't change it for others</span>
        </div>
        <div class="action-group">
          <div class="action-pad">
            ${priorityForm(self, self, s.priority)}
          </div>
          ${actionRow({
            title: "Snooze",
            sub: s.snoozed_until
              ? html`Snoozed until ${momentHtml({ at: s.snoozed_until }, now)}`
              : "Hide from your Now for a while",
            icon: ACTION_ICONS.snooze,
            tone: "indigo",
            body: html`<form method="post" action="${self}/snooze" class="presets">
              ${back(self)}
              ${snoozePresets(now).map((p) => html`<button name="until" value="${p.at}">${p.label}</button>`)}
              ${s.snoozed_until ? html`<button class="quiet" name="until" value="">Unsnooze</button>` : ""}
            </form>
            <form method="post" action="${self}/snooze">
              ${back(self)}
              <label class="field"><span>Or until…</span><input type="text" name="until" required placeholder="e.g. thu, tomorrow 9am, +3d"></label>
              <button class="wide">Snooze</button>
            </form>`,
          })}
        </div>
      </section>
      <section class="action-section" aria-label="Close without doing">
        <h2 class="action-heading">Close without doing</h2>
        <div class="action-group">
          ${actionRow({
            title: "Shelve",
            sub: "Pause for now — stays searchable",
            icon: ACTION_ICONS.shelve,
            tone: "muted",
            body: html`<p class="small muted">Out of rotation, still searchable. Not saying it doesn't matter.</p>
            <form method="post" action="${self}/close">
              ${back(self)}${rev}<input type="hidden" name="state" value="shelved">
              <label class="field"><span>Note (optional)</span><input type="text" name="reason"></label>
              ${partsChoice("expire")}
              <button class="wide">Shelve it</button>
            </form>`,
          })}
          ${actionRow({
            title: "No longer relevant",
            sub: "Close without finishing",
            icon: ACTION_ICONS.cancel,
            tone: "danger",
            body: html`<form method="post" action="${self}/close">
              ${back(self)}${rev}<input type="hidden" name="state" value="expired">
              <label class="field"><span>Why (optional)</span><input type="text" name="reason" placeholder="e.g. the event was cancelled"></label>
              ${partsChoice("expire")}
              <button class="wide danger">Mark no longer relevant</button>
            </form>`,
          })}
        </div>
      </section>`;

  const note = html`<details class="sheet note-sheet" ${closed ? "" : raw("open")}>
      <summary>Add note</summary>
      <div class="body">
        <form method="post" action="${self}/note">
          ${back(self)}
          <textarea name="note" aria-label="Note" required placeholder="Progress, a phone number, what you tried…"></textarea>
          <div class="actions"><button class="wide">Add note</button></div>
        </form>
      </div>
    </details>`;

  const briefSection = d.conflict
    ? html`<section class="card pad" data-conflict role="alert">
        <p><strong>Someone else changed the brief while you were editing.</strong> Nothing was lost — here's theirs, and yours is below to merge and save.</p>
        <p class="small muted">Current brief</p>
        <div class="brief md" data-current-brief>${t.brief ? markdownHtml(t.brief, d.refs) : html`<span class="muted">(empty)</span>`}</div>
        <form method="post" action="${self}/brief">
          ${back(self)}${rev}
          <label class="field"><span>Your version</span><textarea name="brief" rows="6">${d.conflict.mine}</textarea></label>
          <button class="primary wide">Save my version</button>
        </form>
      </section>`
    : html`<section class="card pad">
        ${t.brief ? html`<div class="brief md" data-brief>${markdownHtml(t.brief, d.refs)}</div>` : html`<div class="muted" data-brief>No brief yet.</div>`}
        <details>
          <summary class="small" style="min-height:44px;display:flex;align-items:center;color:var(--accent)">Edit brief</summary>
          <form method="post" action="${self}/brief">
            ${back(self)}${rev}
            <textarea name="brief" rows="6" aria-label="Brief">${t.brief}</textarea>
            <div class="actions"><button class="wide">Save brief</button></div>
          </form>
        </details>
      </section>`;

  const shown = d.showAll ? d.activity : d.activity.filter((e) => !QUIET_KINDS.has(e.kind));
  const hiddenCount = d.activity.length - shown.length;
  const history = html`<h2>History</h2>
    <div class="card">
      <ul class="history" data-history>
        ${[...shown].reverse().map((e) => {
          const x = activityText(e, t, users, me);
          const late =
            e.kind === "completion" &&
            new Date(e.recorded_at).getTime() - new Date(e.happened_at).getTime() > 3_600_000;
          return html`<li class="${e.author.agent ? "agent" : ""} ${QUIET_KINDS.has(e.kind) ? "sys" : ""}" data-kind="${e.kind}">
            <div class="when">${whenText(e.happened_at, now)} · ${authorHtml(e, users, me)}${late ? html` · recorded ${agoText(e.recorded_at, now)}` : ""}</div>
            <div><strong>${x.head}</strong></div>
            ${x.body ? html`<div class="body md">${markdownHtml(x.body, d.refs)}</div>` : ""}
          </li>`;
        })}
      </ul>
    </div>
    ${
      hiddenCount > 0
        ? html`<p><a class="btn quiet" href="${self}?all=1">Show all (${hiddenCount} more)</a></p>`
        : d.showAll
          ? html`<p><a class="btn quiet" href="${self}">Show less</a></p>`
          : ""
    }`;

  return page({
    title: t.title,
    tab: null,
    flash: ctx.flash,
    live: ctx.live,
    top: html`${backLink("/", "Now")}<div class="topbar-actions"><button type="button" class="iconlink small" data-copy="task-plain-text" data-copy-reset aria-label="Copy task as plain text">Copy text</button><a class="iconlink small" href="${self}/inspect">Inspect</a></div>`,
    body: html`
      <pre id="task-plain-text" hidden>${d.plainText}</pre>
      <h1>${t.title}</h1>
      <div>${stateBadge(t)} ${areaBadgeLink(t)} ${privateBadge(t)} ${s.priority !== "P1" ? html`<span class="badge" data-priority-badge>${s.priority}</span>` : ""}</div>
      ${parent ? html`<p class="small muted" data-part-of>Part of <a href="/tasks/${parent.id}">${parent.title}</a></p>` : ""}
      ${mergedInto ? html`<p class="small muted" data-merged-into>Merged into <a href="/tasks/${mergedInto.id}">${mergedInto.title}</a></p>` : ""}
      ${statusLine}
      ${nextLine}
      ${questionBox}
      ${s.routine && !s.urgent ? html`<p class="small muted" data-routine>${s.routine.label}</p>` : ""}
      ${waitingBox}
      ${blocksBox}
      ${mergedFromBox}
      ${snoozed}
      ${primary}
      ${verbs}
      ${note}
      ${partsSection(ctx, t, d.parts, closed)}
      <h2>Brief</h2>
      ${briefSection}
      ${attachmentsSection(t, d.picker)}
      ${history}
      ${moreSection(ctx, t, isOwner)}
    `,
  });
}

/**
 * A task's parts, and a title-only capture for another. A part can't have parts and a routine
 * can't be broken up, so neither shows this.
 */
function partsSection(ctx: Ctx, t: Task, parts: Task[], closed: boolean): Html {
  if (t.parent_id || t.recurrence) return html``;
  const self = `/tasks/${t.id}`;
  const list = parts.length
    ? html`<h2>Parts</h2>
        <ul class="list" data-parts>
          ${parts.map((k) => {
            const open = k.state === "open" || k.state === "waiting";
            return itemRow(
              {
                task: k,
                why: open
                  ? `Next: ${actorText(k.next_actor, ctx.users, ctx.me)}${k.next_action ? ` — ${k.next_action}` : ""}`
                  : "",
              },
              { backTo: self, badge: true, area: false, done: k.state === "done", tick: open },
            );
          })}
        </ul>`
    : "";
  const add = closed
    ? ""
    : html`<details class="sheet" data-add-part>
        <summary>${parts.length ? "Add a part" : "Break into parts"}</summary>
        <div class="body">
          <p class="small muted">Each part shows up on its own. This task stays out of Now until they're all closed.</p>
          <form method="post" action="${self}/parts">
            ${back(self)}
            <label class="field"><span>Part</span><input type="text" name="title" required placeholder="e.g. book the Eurostar"></label>
            <button class="wide">Add part</button>
          </form>
        </div>
      </details>`;
  return html`${list}${add}`;
}

/** What a waiting task is waiting for; another task is named and linked when the reader can see it. */
function waitingText(t: Task, refs: Map<string, TaskRef>, now: Date): Html {
  const w = t.waiting as NonNullable<Task["waiting"]>;
  const since = agoText(w.since, now);
  const blocker = w.kind === "task" && w.task_id ? refs.get(w.task_id) : undefined;
  if (blocker) {
    return html`<div>Waiting on <a href="/tasks/${blocker.id}" data-blocker><strong>${blocker.title}</strong></a> since ${since}. It comes back when that's closed.</div>`;
  }
  return html`<div>Waiting${w.for ? html` for <strong>${w.for}</strong>` : ""} since ${since}.</div>`;
}

/** The second way to wait: on another task, picked from the active ones, grouped by area. */
function waitOnTaskForm(self: string, back: Html, rev: Html, waitable: Task[]): Html {
  if (!waitable.length) return html``;
  const byArea = new Map<string, Task[]>();
  for (const t of [...waitable].sort((a, b) => a.title.localeCompare(b.title))) {
    const key = t.area ?? "";
    byArea.set(key, [...(byArea.get(key) ?? []), t]);
  }
  const groups = [...byArea.entries()].sort(([a], [b]) =>
    a === "" ? 1 : b === "" ? -1 : a.localeCompare(b),
  );
  return html`<form method="post" action="${self}/waiting" data-wait-on-task>
      ${back}${rev}
      <input type="hidden" name="on" value="task">
      <label class="field"><span>Or another task</span><select name="task_id" required>
        <option value="">Choose a task…</option>
        ${groups.map(
          ([area, ts]) =>
            html`<optgroup label="${area ? `#${area}` : "No area"}">${ts.map(
              (t) => html`<option value="${t.id}">${t.title}</option>`,
            )}</optgroup>`,
        )}
      </select></label>
      <button class="wide">Wait on that task</button>
    </form>`;
}

/** Where a link goes, in a person's words. */
function linkSource(url: string): string {
  const host = new URL(url).hostname.replace(/^www\./, "");
  if (host === "drive.google.com") return "Google Drive";
  if (host === "docs.google.com") return "Google Docs";
  return host;
}

function attachmentsSection(t: Task, picker: Config["googlePicker"]): Html {
  const self = `/tasks/${t.id}`;
  const list = t.attachments.length
    ? html`<ul class="list" data-attachments>
        ${t.attachments.map(
          (a) => html`<li data-attachment="${a.id}">
            <a class="row-main solo" href="${a.url}" target="_blank" rel="noopener noreferrer">
              <span class="row-title">${a.title}</span>
              <span class="row-why">${linkSource(a.url)}</span>
            </a>
            <form class="inline" method="post" action="${self}/attachments/remove">
              ${back(self)}<input type="hidden" name="attachment_id" value="${a.id}">
              <button class="quiet" aria-label="Remove ${a.title}">Remove</button>
            </form>
          </li>`,
        )}
      </ul>`
    : "";
  const drive = picker
    ? html`<button type="button" class="wide" data-drive-pick data-api-key="${picker.apiKey}" data-client-id="${picker.clientId}" data-app-id="${picker.appId}" data-folder="${picker.uploadFolderId ?? ""}">Choose or upload from Google Drive</button>
        <p class="small muted" data-drive-status role="status"></p>
        <form method="post" action="${self}/attachments/drive" data-drive-form hidden>${back(self)}<input type="hidden" name="items"></form>`
    : "";
  return html`<h2>Attachments</h2>
    ${list}
    <details class="sheet">
      <summary>Attach a file</summary>
      <div class="body">
        ${drive}
        <form method="post" action="${self}/attachments">
          ${back(self)}
          <label class="field"><span>Link</span><input type="url" name="url" required placeholder="https://drive.google.com/…" autocapitalize="off"></label>
          <label class="field"><span>Title (optional)</span><input type="text" name="title" placeholder="e.g. Plumber's quote"></label>
          <button class="wide">Attach link</button>
        </form>
        <p class="small muted">Tuit keeps the link, not the file. Opening it needs access to the file itself, so keep household files in a shared folder.</p>
      </div>
    </details>`;
}

function moreSection(ctx: Ctx, t: Task, isOwner: boolean): Html {
  const self = `/tasks/${t.id}`;
  const rev = html`<input type="hidden" name="expected_revision" value="${t.revision}">`;
  const { now } = ctx;
  const ruleText = (r: Task["target_rule"]) =>
    r
      ? `${Math.abs(r.offset_days)} days ${r.offset_days < 0 ? "before" : "after"} ${r.anchor}`
      : "";
  const dateField = (name: string, label: string, m: Moment | null, rule?: Task["target_rule"]) =>
    html`<label class="field"><span>${label}</span>
      <input type="text" name="${name}" value="${momentEditText(m)}" placeholder="e.g. sat, tomorrow 9am" autocapitalize="off">
      ${m ? html`<span class="small" data-moment="${name}">${momentHtml(m, now)}${rule ? html` · ${ruleText(rule)}` : ""}</span>` : ""}
    </label>`;
  return html`<details class="sheet" style="margin-top:24px">
    <summary>More</summary>
    <div class="body">
      <form method="post" action="${self}/edit">
        ${back(self)}${rev}
        <label class="field"><span>Title</span><input type="text" name="title" value="${t.title}" required></label>
        <label class="field"><span>Next action</span><input type="text" name="next_action" value="${t.next_action}"></label>
        <label class="field"><span>Done means</span><input type="text" name="done_means" value="${t.done_means}"></label>
        <label class="field"><span>Area</span><input type="text" name="area" value="${t.area ?? ""}" placeholder="e.g. home, tuit, cluster" autocapitalize="off"></label>
        <button class="wide">Save</button>
      </form>
      <h2>Dates</h2>
      <p class="small muted">A day ("sat", "2026-10-03") is all-day; add a time ("sat 9am") for an exact moment. Clear a box to remove it.</p>
      <form method="post" action="${self}/dates">
        ${back(self)}${rev}
        ${dateField("available_from", "Available from", t.available_from, t.available_rule)}
        ${dateField("target", "Target (would like to by)", t.target, t.target_rule)}
        ${dateField("deadline", "Deadline (consequences after)", t.deadline)}
        ${dateField("expires", "Expires (irrelevant after)", t.expires)}
        <button class="wide">Save dates</button>
      </form>
      ${
        isOwner
          ? html`<h2>Visibility</h2>
            <form method="post" action="${self}/visibility">
              ${back(self)}${rev}
              <label class="check"><input type="checkbox" name="private" value="1" ${t.visibility === "private" ? raw("checked") : ""}> Private — only you (and your agents) can see it</label>
              <button class="wide">Save visibility</button>
            </form>`
          : ""
      }
      <h2>Contexts</h2>
      <form method="post" action="${self}/contexts">
        ${back(self)}${rev}
        <label class="field"><span>Requires (hard, comma separated)</span><input type="text" name="requires" value="${t.requires.join(", ")}" placeholder="e.g. computer" autocapitalize="off"></label>
        <label class="field"><span>Prefers (soft)</span><input type="text" name="prefers" value="${t.prefers.join(", ")}" placeholder="e.g. evening" autocapitalize="off"></label>
        <button class="wide">Save contexts</button>
      </form>
      <h2>Routine</h2>
      <form method="post" action="${self}/routine">
        ${back(self)}${rev}
        <label class="field"><span>Repeats</span><select name="mode">
          <option value="" ${t.recurrence ? "" : raw("selected")}>Not a routine</option>
          <option value="after_completion" ${t.recurrence?.mode === "after_completion" ? raw("selected") : ""}>Every N days after I do it</option>
          <option value="since_done" ${t.recurrence?.mode === "since_done" ? raw("selected") : ""}>Nudge when it's been N days</option>
        </select></label>
        <label class="field"><span>N days</span><input type="number" name="every_days" min="1" max="3650" inputmode="numeric" value="${t.recurrence?.every_days ?? 7}"></label>
        <button class="wide">Save routine</button>
      </form>
      <p><a class="btn quiet wide" href="${self}/text">View as plain text</a></p>
      <p><a class="btn quiet wide" href="${self}/inspect">Inspect everything</a></p>
    </div>
  </details>`;
}

// ---------------------------------------------------------------- Inspect

function json(v: unknown): Html {
  return html`<pre>${JSON.stringify(v, null, 2)}</pre>`;
}

function explanationHtml(e: Explanation): Html {
  return html`<p><span class="badge ${e.verdict === "excluded" ? "" : "done"}">${e.verdict.replace("_", " ")}</span> ${e.summary}</p>
    <ul class="checks">${e.checks.map((c) => html`<li class="${c.ok ? "" : "fail"}">${c.check}: ${c.detail}</li>`)}</ul>
    <ul class="checks" aria-label="Ranking">${e.ranking.map((r) => html`<li>${r.rule}: ${r.detail}</li>`)}</ul>
    <p class="small muted">Order: ${e.order.join(" → ")}</p>`;
}

export function inspectPage(
  ctx: Ctx,
  d: {
    task: Task;
    status: TaskStatus;
    attention: { snoozed_until: string | null; priority: Priority };
    activity: ActivityEntry[];
    membership: { queue: string; id: string | null; explanation: Explanation }[];
  },
): Html {
  const t = d.task;
  const fields = Object.entries(t) as [string, unknown][];
  return page({
    title: `Inspect: ${t.title}`,
    tab: null,
    flash: ctx.flash,
    live: ctx.live,
    top: backLink(`/tasks/${t.id}`, "Task"),
    body: html`
      <h1>${t.title}</h1>
      <p class="small muted">Task ${t.id} · revision ${t.revision}</p>
      <h2>State</h2>
      <div class="card pad"><table class="kv">${fields.map(
        ([k, v]) =>
          html`<tr><td>${k}</td><td>${
            v === null || v === ""
              ? html`<span class="muted">—</span>`
              : typeof v === "object"
                ? json(v)
                : String(v)
          }</td></tr>`,
      )}</table></div>
      <h2>Status for you</h2>
      <div class="card pad">${json(d.status)}${json(d.attention)}</div>
      <h2>Queue membership</h2>
      ${d.membership.map(
        (m) => html`<div class="card pad" style="margin-bottom:8px" data-membership="${m.queue}">
          <strong>${m.id ? html`<a href="/queues/${m.id}">${m.queue}</a>` : m.queue}</strong>
          ${explanationHtml(m.explanation)}
        </div>`,
      )}
      <h2>Full activity</h2>
      <div class="card"><ul class="history">${[...d.activity].reverse().map(
        (e) => html`<li class="${e.author.agent ? "agent" : ""}">
          <div class="when">#${e.id} · ${e.kind} · happened ${e.happened_at} · recorded ${e.recorded_at} · ${authorHtml(e, ctx.users, ctx.me)}</div>
          ${e.body ? html`<div class="body">${e.body}</div>` : ""}
          ${Object.keys(e.data).length ? json(e.data) : ""}
        </li>`,
      )}</ul></div>
    `,
  });
}

// ---------------------------------------------------------------- Queues

export const DEFAULT_QUEUE_CONFIG = JSON.stringify(
  { actor: "me_or_anyone", visible_limit: 5 },
  null,
  2,
);

export function queuesPage(
  ctx: Ctx,
  queues: Queue[],
  form?: { name: string; config: string; visibility: string; error: string },
): Html {
  const row = (href: string, title: string, why: string, extra: Html | string = "") =>
    html`<li><a class="row-main solo" href="${href}"><span class="row-title">${title} ${extra}</span><span class="row-why">${why}</span></a><span class="chev" aria-hidden="true">›</span></li>`;
  return page({
    title: "Queues",
    tab: "queues",
    flash: ctx.flash,
    live: ctx.live,
    top: topTitle("Queues"),
    body: html`
      <h2>Saved queues</h2>
      ${
        queues.length
          ? list(
              queues.map((q) =>
                row(
                  `/queues/${q.id}`,
                  q.name,
                  `${q.config.actor} · shows ${q.config.visible_limit}${q.created_by_agent ? ` · made by agent:${q.created_by_agent}` : ""}`,
                  html`${q.enabled ? "" : html`<span class="badge">disabled</span>`}${q.visibility === "private" ? html` <span class="badge private">private</span>` : ""}`,
                ),
              ),
              "Saved queues",
            )
          : html`<p class="muted small" style="margin:0 4px">None yet. Agents can make them, or add one below.</p>`
      }
      <h2>Built in</h2>
      ${list(
        [
          row("/queues/waiting", "Waiting", "Things waiting on someone or something"),
          row("/queues/open", "Everything open", "All open tasks you can see"),
          row("/queues/closed", "Recently closed", "Done, expired and shelved"),
        ],
        "Built-in views",
      )}
      <details class="sheet" ${form ? raw("open") : ""} style="margin-top:24px">
        <summary>New queue</summary>
        <div class="body">
          ${form?.error ? html`<div class="flash error" role="alert">${form.error}</div>` : ""}
          <form method="post" action="/queues">
            <label class="field"><span>Name</span><input type="text" name="name" required value="${form?.name ?? ""}"></label>
            <label class="field"><span>Visibility</span><select name="visibility">
              <option value="household">Household</option>
              <option value="private" ${form?.visibility === "private" ? raw("selected") : ""}>Private</option>
            </select></label>
            <label class="field"><span>Config (JSON)</span><textarea name="config" rows="8" autocapitalize="off" spellcheck="false">${form?.config ?? DEFAULT_QUEUE_CONFIG}</textarea></label>
            <button class="primary wide">Create queue</button>
          </form>
        </div>
      </details>
    `,
  });
}

export function queuePage(
  ctx: Ctx,
  d: {
    queue: Queue;
    result: QueueResult;
    preview?: QueueResult;
    form?: { name: string; config: string; visibility: string; enabled: boolean };
    error?: string;
    explain?: { query: string; results: { task: Task; explanation: Explanation }[] };
  },
): Html {
  const q = d.queue;
  const self = `/queues/${q.id}`;
  const shown = d.preview ?? d.result;
  const form = d.form ?? {
    name: q.name,
    config: JSON.stringify(q.config, null, 2),
    visibility: q.visibility,
    enabled: q.enabled,
  };
  const isOwner = q.owner === ctx.me.userId;
  return page({
    title: q.name,
    tab: "queues",
    flash: ctx.flash,
    live: ctx.live,
    top: html`${backLink("/queues", "Queues")}`,
    body: html`
      <h1>${q.name}</h1>
      <p class="small muted">${q.enabled ? "" : html`<span class="badge">disabled</span> `}${q.visibility === "private" ? html`<span class="badge private">private</span> ` : ""}${q.created_by_agent ? `made by agent:${q.created_by_agent} · ` : ""}owner ${ctx.users.find((u) => u.id === q.owner)?.name ?? q.owner}</p>
      ${d.preview ? html`<div class="banner" data-preview>Preview of your unsaved config. Nothing has been changed.</div>` : ""}
      ${urgentStrip(shown.urgent, self, "Time-critical (outside the limit)")}
      ${
        shown.items.length
          ? html`<h2>${d.preview ? "Preview" : "Items"}</h2>${list(
              quiet(ctx, shown.items).map((i) => itemRow(i, { backTo: self })),
              "Queue items",
            )}`
          : html`<div class="empty">Nothing matches right now.</div>`
      }
      ${shown.hidden_count > 0 ? html`<p class="center muted" data-hidden-count>${shown.hidden_count} more beyond the limit</p>` : ""}

      <h2>Why isn't something showing?</h2>
      <form method="get" action="${self}" class="capture">
        <input type="search" name="why" value="${d.explain?.query ?? ""}" placeholder="Task id or words from its title" aria-label="Task to explain">
        <button>Explain</button>
      </form>
      ${
        d.explain
          ? d.explain.results.length
            ? d.explain.results.map(
                (r) => html`<div class="card pad" style="margin-top:8px" data-explain>
                  <a href="/tasks/${r.task.id}"><strong>${r.task.title}</strong></a> ${stateBadge(r.task)}
                  ${explanationHtml(r.explanation)}
                </div>`,
              )
            : html`<p class="muted">No task you can see matches "${d.explain.query}".</p>`
          : ""
      }

      <h2>Configuration</h2>
      <div class="card pad">${json(q.config)}</div>
      <details class="sheet" ${d.form ? raw("open") : ""}>
        <summary>Edit</summary>
        <div class="body">
          ${d.error ? html`<div class="flash error" role="alert">${d.error}</div>` : ""}
          <form method="post" action="${self}">
            <input type="hidden" name="expected_revision" value="${q.revision}">
            <label class="field"><span>Name</span><input type="text" name="name" value="${form.name}"></label>
            ${
              isOwner
                ? html`<label class="field"><span>Visibility</span><select name="visibility">
                    <option value="household">Household</option>
                    <option value="private" ${form.visibility === "private" ? raw("selected") : ""}>Private</option>
                  </select></label>`
                : ""
            }
            <label class="check"><input type="checkbox" name="enabled" value="1" ${form.enabled ? raw("checked") : ""}> Enabled</label>
            <label class="field"><span>Config (JSON)</span><textarea name="config" rows="10" autocapitalize="off" spellcheck="false">${form.config}</textarea></label>
            <div class="actions">
              <button name="op" value="preview">Preview</button>
              <button class="primary" name="op" value="save">Save</button>
            </div>
          </form>
          <p class="small muted">Fields: actor, include_waiting, include_resting, contexts, only_requiring, text, recurring, owner, visibility, order, visible_limit.</p>
        </div>
      </details>
    `,
  });
}

export function viewPage(
  ctx: Ctx,
  d: {
    title: string;
    blurb: string;
    items: { task: Task; why: string; urgent?: boolean }[];
    badge?: boolean;
    area?: boolean;
    chips?: Html;
    more?: Html;
  },
): Html {
  return page({
    title: d.title,
    tab: "queues",
    flash: ctx.flash,
    live: ctx.live,
    top: backLink("/queues", "Queues"),
    body: html`<h1>${d.title}</h1><p class="muted small">${d.blurb}</p>
      ${d.chips ?? ""}
      ${
        d.items.length
          ? list(
              d.items.map((i) =>
                itemRow(i, {
                  backTo: "",
                  tick: false,
                  badge: d.badge,
                  area: d.area,
                  anchor: true,
                }),
              ),
              d.title,
            )
          : html`<div class="empty">Nothing here.</div>`
      }
      ${d.more ?? ""}`,
  });
}

// ---------------------------------------------------------------- Feed

export interface FeedFilter {
  others: boolean;
  area: string | null;
  showAll: boolean;
}

function feedHref(f: FeedFilter, before?: number): string {
  const q = new URLSearchParams();
  if (f.others) q.set("who", "others");
  if (f.area) q.set("area", f.area);
  if (f.showAll) q.set("all", "1");
  if (before !== undefined) q.set("before", String(before));
  const s = q.toString();
  return s ? `/feed?${s}` : "/feed";
}

export function feedPage(
  ctx: Ctx,
  d: {
    filter: FeedFilter;
    entries: ActivityEntry[];
    tasks: Map<string, Task>;
    refs: Map<string, TaskRef>;
    areas: string[];
    more: boolean;
    paged: boolean;
  },
): Html {
  const { me, users, now } = ctx;
  const f = d.filter;
  const chip = (href: string, on: boolean, label: string) =>
    html`<a href="${href}" aria-current="${on}">${label}</a>`;
  const areas = [...new Set([...d.areas, ...(f.area ? [f.area] : [])])];
  const chips = html`<nav class="chips" aria-label="Whose changes" data-who>
      ${chip(feedHref({ ...f, others: false }), !f.others, "Everyone")}
      ${chip(feedHref({ ...f, others: true }), f.others, "Not me")}
    </nav>
    ${
      areas.length
        ? html`<nav class="chips" aria-label="Areas" data-areas>
            ${chip(feedHref({ ...f, area: null }), f.area === null, "All areas")}
            ${areas.map((a) => chip(feedHref({ ...f, area: a }), f.area === a, a === "none" ? "No area" : `#${a}`))}
          </nav>`
        : ""
    }`;

  const rows = d.entries.map((e) => {
    const t = d.tasks.get(e.task_id) as Task;
    const x = activityText(e, t, users, me);
    const late =
      e.kind === "completion" &&
      new Date(e.recorded_at).getTime() - new Date(e.happened_at).getTime() > 3_600_000;
    return html`<li class="${e.author.agent ? "agent" : ""} ${QUIET_KINDS.has(e.kind) ? "sys" : ""}" data-kind="${e.kind}" data-entry="${e.id}">
      <a class="task" href="/tasks/${t.id}">${t.title}</a>
      <div class="when">${whenText(e.recorded_at, now)} · ${authorHtml(e, users, me)}${late ? html` · happened ${whenText(e.happened_at, now)}` : ""} ${areaBadge(t)} ${privateBadge(t)}</div>
      <div><strong>${x.head}</strong></div>
      ${x.body ? html`<div class="body md">${markdownHtml(x.body, d.refs)}</div>` : ""}
    </li>`;
  });
  const last = d.entries.at(-1);

  return page({
    title: "Feed",
    tab: "feed",
    flash: ctx.flash,
    live: ctx.live,
    top: topTitle("Feed", "Recent changes"),
    body: html`
      ${chips}
      ${
        rows.length
          ? html`<div class="card feed"><ul class="history" data-feed>${rows}</ul></div>`
          : html`<div class="empty">${d.paged ? "Nothing older." : "Nothing has changed yet."}</div>`
      }
      <div class="actions">
        ${d.paged ? html`<a class="btn quiet" href="${feedHref(f)}">Newest</a>` : ""}
        ${d.more && last ? html`<a class="btn quiet" href="${feedHref(f, last.id)}" data-older>Older</a>` : ""}
        <a class="btn quiet" href="${feedHref({ ...f, showAll: !f.showAll })}">${f.showAll ? "Hide edits and bookkeeping" : "Show edits and bookkeeping"}</a>
      </div>
    `,
  });
}

// ---------------------------------------------------------------- Tasks (browse & search)

const STATE_CHIPS: { id: BrowseState; label: string }[] = [
  { id: "active", label: "Active" },
  { id: "open", label: "Open" },
  { id: "waiting", label: "Waiting" },
  { id: "closed", label: "Closed" },
  { id: "all", label: "All" },
];

const EMPTY_STATE_LABEL: Record<BrowseState, string> = {
  active: "active",
  open: "open",
  waiting: "waiting",
  closed: "closed",
  done: "done",
  expired: "expired",
  shelved: "shelved",
  all: "",
};

/** Format one task row for browse/search lists: status or held reason plus whose turn it is. */
export function browseRow(
  ctx: Ctx,
  item: BrowseItem,
): { task: Task; why: string; urgent: boolean } {
  const t = item.task;
  const a = item.assessment;
  if (!a) {
    return {
      task: t,
      why: [t.closed_at ? whenText(t.closed_at, ctx.now) : "", t.close_reason]
        .filter(Boolean)
        .join(" · "),
      urgent: false,
    };
  }
  const who = actorText(t.next_actor, ctx.users, ctx.me);
  const status =
    a.label ||
    a.held ||
    (t.claim ? `claimed by agent:${t.claim.agent}` : "") ||
    (a.snoozed_until
      ? `snoozed until ${describeMoment({ at: a.snoozed_until.toISOString() }, ctx.now)}`
      : "");
  const why = status
    ? `${status} · next: ${who}`
    : t.next_action
      ? `next: ${who} — ${t.next_action}`
      : `next: ${who}`;
  return { task: t, why, urgent: !!a.urgent };
}

export function areaChips(
  areas: string[],
  selected: string | null,
  hasNoArea: boolean,
  hrefFor: (area: string | null) => string,
): Html {
  const named = [...new Set([...areas, ...(selected && selected !== "none" ? [selected] : [])])];
  if (named.length === 0 && selected === null) return html``;
  const showNone = hasNoArea || selected === "none";
  return html`<nav class="chips" aria-label="Areas" data-areas>
    <a href="${hrefFor(null)}" aria-current="${selected === null}">All areas</a>
    ${named.map((a) => html`<a href="${hrefFor(a)}" aria-current="${selected === a}">#${a}</a>`)}
    ${showNone ? html`<a href="${hrefFor("none")}" aria-current="${selected === "none"}">No area</a>` : ""}
  </nav>`;
}

function browseAreaChips(r: BrowseResult, hrefFor: (filter: BrowseAreaFilter) => string): Html {
  const hiddenSet = new Set(r.hidden_by_default);
  const selectedSet = new Set(r.selected_areas);
  const extraNamed =
    r.area_filter.kind === "only"
      ? r.area_filter.areas.filter((a) => a !== "none")
      : [...r.area_filter.include, ...r.area_filter.exclude].filter((a) => a !== "none");
  const allNamed = [...new Set([...r.areas, ...extraNamed])].sort();
  const showNone =
    r.has_no_area ||
    selectedSet.has("none") ||
    (r.area_filter.kind === "delta" && r.area_filter.exclude.includes("none"));
  if (allNamed.length === 0 && !showNone) return html``;

  const visibleNamed = allNamed.filter((a) => !hiddenSet.has(a));
  const moreNamed = allNamed.filter((a) => hiddenSet.has(a));
  const activeMoreCount = moreNamed.filter((a) => selectedSet.has(a)).length;
  const toggleHref = (target: string) =>
    hrefFor(
      toggleBrowseAreaFilter(r.area_filter, target, {
        hiddenByDefault: hiddenSet,
        allAreas: allNamed,
        hasNoArea: showNone,
      }),
    );

  return html`<nav class="chips-bar" aria-label="Areas" data-areas>
    <div class="chips-scroll">
      ${visibleNamed.map(
        (a) =>
          html`<a href="${toggleHref(a)}" aria-pressed="${selectedSet.has(a) ? "true" : "false"}">#${a}</a>`,
      )}
      ${
        showNone
          ? html`<a href="${toggleHref("none")}" aria-pressed="${selectedSet.has("none") ? "true" : "false"}">No area</a>`
          : ""
      }
      ${
        !r.is_default_areas
          ? html`<a class="chip-reset" href="${hrefFor(DEFAULT_BROWSE_AREA_FILTER)}" data-areas-reset>Reset</a>`
          : ""
      }
    </div>
    ${
      moreNamed.length
        ? html`<details class="chip-more" data-areas-more>
            <summary data-active="${activeMoreCount > 0 ? "true" : "false"}">${activeMoreCount > 0 ? `More (${activeMoreCount})` : "More"}</summary>
            <div class="chip-menu">
              ${moreNamed.map(
                (a) =>
                  html`<a href="${toggleHref(a)}" aria-pressed="${selectedSet.has(a) ? "true" : "false"}"><span>#${a}</span><span class="chip-check" aria-hidden="true">${selectedSet.has(a) ? "✓" : ""}</span></a>`,
              )}
              <div class="chip-sep"></div>
              <a class="chip-manage" href="/settings/areas">Area settings…</a>
            </div>
          </details>`
        : ""
    }
  </nav>`;
}

export function tasksPage(
  ctx: Ctx,
  d: {
    basePath: "/tasks" | "/search";
    result: BrowseResult;
    explicitState: boolean;
    limit?: number;
  },
): Html {
  const r = d.result;
  const areaLabel = (a: string) => (a === "none" ? "no area" : `#${a}`);
  const shownLimit = d.limit && d.limit > NOW_PAGE_SIZE ? d.limit : null;
  const hrefFor = (opts: {
    q?: string;
    state?: BrowseState;
    explicitState?: boolean;
    areaFilter?: BrowseAreaFilter;
    limit?: number | null;
  }) => {
    const q = opts.q !== undefined ? opts.q : r.q;
    const state = opts.state ?? r.state;
    const explicit = opts.explicitState ?? d.explicitState;
    const filter = opts.areaFilter !== undefined ? opts.areaFilter : r.area_filter;
    const limit = opts.limit !== undefined ? opts.limit : null;
    const params = new URLSearchParams();
    if (q) params.set("q", q);
    if (explicit) params.set("state", state);
    applyBrowseAreaFilterParams(params, filter);
    if (limit) params.set("limit", Number.isFinite(limit) ? String(limit) : "all");
    const qs = params.toString();
    return qs ? `${d.basePath}?${qs}` : d.basePath;
  };
  const self = hrefFor({ limit: shownLimit });
  const stateChips = STATE_CHIPS.some((c) => c.id === r.state)
    ? STATE_CHIPS
    : [...STATE_CHIPS, { id: r.state, label: r.state[0]?.toUpperCase() + r.state.slice(1) }];
  const lastShown = r.items[r.items.length - 1];
  const moreHref = `${hrefFor({ limit: (shownLimit ?? NOW_PAGE_SIZE) + NOW_PAGE_SIZE })}${lastShown ? `#t-${lastShown.task.id}` : ""}`;
  const inSuffix = r.area
    ? ` in ${areaLabel(r.area)}`
    : r.area_filter.kind === "delta" &&
        r.area_filter.include.length === 0 &&
        r.area_filter.exclude.length > 0
      ? ` (except ${r.area_filter.exclude.map(areaLabel).join(", ")})`
      : "";
  const heading = r.q
    ? `${r.total} found${inSuffix}`
    : `${r.total} ${r.total === 1 ? "task" : "tasks"}${inSuffix}`;
  const emptyWord = EMPTY_STATE_LABEL[r.state];
  const filterInputs =
    r.area_filter.kind === "only"
      ? html`<input type="hidden" name="area" value="${r.area_filter.areas.length ? r.area_filter.areas.join(",") : "-"}">`
      : html`
          ${r.area_filter.include.length ? html`<input type="hidden" name="include_area" value="${r.area_filter.include.join(",")}">` : ""}
          ${r.area_filter.exclude.length ? html`<input type="hidden" name="exclude_area" value="${r.area_filter.exclude.join(",")}">` : ""}
        `;

  return page({
    title: r.q ? `Search: ${r.q}` : r.area ? `Tasks · ${areaLabel(r.area)}` : "Tasks",
    tab: "tasks",
    flash: ctx.flash,
    live: ctx.live,
    top: topTitle("Tasks", "Everything you can see"),
    body: html`
      <form method="get" action="${d.basePath}" class="capture" role="search">
        ${filterInputs}
        ${d.explicitState ? html`<input type="hidden" name="state" value="${r.state}">` : ""}
        <input type="search" name="q" value="${r.q}" placeholder="${r.area ? `Search in ${areaLabel(r.area)}…` : "Titles, briefs, notes…"}" aria-label="Search" autocapitalize="off" enterkeyhint="search">
        <button>Search</button>
      </form>
      <nav class="chips" aria-label="State" data-state>
        ${stateChips.map(
          (c) =>
            html`<a href="${hrefFor({ state: c.id, explicitState: true })}" aria-current="${r.state === c.id}">${c.label}</a>`,
        )}
      </nav>
      ${browseAreaChips(r, (areaFilter) => hrefFor({ areaFilter }))}
      ${
        r.items.length
          ? html`<h2>${heading}</h2>${list(
              r.items.map((item) =>
                itemRow(browseRow(ctx, item), {
                  backTo: self,
                  tick: false,
                  badge: true,
                  area: r.area === null,
                  anchor: true,
                }),
              ),
              r.q ? "Results" : "Tasks",
            )}`
          : r.selected_areas.length === 0 && !r.is_default_areas
            ? html`<div class="empty">No areas selected. <a href="${hrefFor({ areaFilter: DEFAULT_BROWSE_AREA_FILTER })}">Reset areas</a></div>`
            : r.q
              ? html`<div class="empty">Nothing matches "${r.q}".</div>`
              : html`<div class="empty">No${emptyWord ? ` ${emptyWord}` : ""} tasks${inSuffix}.</div>`
      }
      ${
        r.more_count > 0
          ? html`<p class="center"><a class="btn quiet" href="${moreHref}" data-show-more>Show ${Math.min(r.more_count, NOW_PAGE_SIZE)} more (${r.more_count} left)</a></p>`
          : ""
      }
    `,
  });
}

// ---------------------------------------------------------------- Settings

export function settingsPage(
  ctx: Ctx,
  tokens: TokenInfo[],
  issued?: { token: string; info: TokenInfo },
): Html {
  const me = ctx.users.find((u) => u.id === ctx.me.userId);
  return page({
    title: "Settings",
    tab: null,
    flash: ctx.flash,
    live: ctx.live,
    top: backLink("/", "Now"),
    body: html`
      <h1>Settings</h1>
      <div class="card pad">
        <div>Signed in as <strong>${me?.name ?? ctx.me.userId}</strong></div>
        <div class="small muted">${me?.email ?? ""}</div>
        <form method="post" action="/logout" data-hard class="actions"><button class="wide">Sign out</button></form>
      </div>
      <div class="actions">
        <a class="btn wide" href="/settings/areas">Areas</a>
        <a class="btn wide" href="/settings/notifications">Notifications</a>
      </div>
      ${
        issued
          ? html`<section class="card pad" style="margin-top:12px" data-issued>
              <p><strong>New ${issued.info.kind} token${issued.info.agent ? ` for agent:${issued.info.agent}` : ""}.</strong> Copy it now; it won't be shown again.</p>
              <code class="token" id="new-token">${issued.token}</code>
              <div class="actions"><button type="button" data-copy="new-token">Copy</button></div>
            </section>`
          : ""
      }
      <h2>New token</h2>
      <details class="sheet">
        <summary>New agent token</summary>
        <div class="body">
          <p class="small muted">The agent acts for you, sees what you see, and its notes are marked as agent-written.</p>
          <form method="post" action="/settings/tokens">
            <input type="hidden" name="kind" value="agent">
            <label class="field"><span>Agent name</span><input type="text" name="agent" required placeholder="e.g. claude, family-assistant" autocapitalize="off" pattern="[A-Za-z0-9_.\\-]{1,64}"></label>
            <label class="field"><span>Access</span><select name="scope"><option value="write">Read and write</option><option value="read">Read only</option></select></label>
            <label class="field"><span>Label (optional)</span><input type="text" name="label"></label>
            <button class="primary wide">Create token</button>
          </form>
        </div>
      </details>
      <details class="sheet">
        <summary>New personal token</summary>
        <div class="body">
          <p class="small muted">For your own CLI. It acts as you, not as an agent.</p>
          <form method="post" action="/settings/tokens">
            <input type="hidden" name="kind" value="personal">
            <label class="field"><span>Access</span><select name="scope"><option value="write">Read and write</option><option value="read">Read only</option></select></label>
            <label class="field"><span>Label (optional)</span><input type="text" name="label" placeholder="e.g. laptop CLI"></label>
            <button class="primary wide">Create personal token</button>
          </form>
        </div>
      </details>
      <details class="sheet">
        <summary>New display token</summary>
        <div class="body">
          <p class="small muted">For a shared screen. Read-only, household items only, never private ones.</p>
          <form method="post" action="/settings/tokens">
            <input type="hidden" name="kind" value="display">
            <label class="field"><span>Label</span><input type="text" name="label" placeholder="e.g. kitchen screen"></label>
            <button class="primary wide">Create display token</button>
          </form>
        </div>
      </details>
      <h2>Your tokens</h2>
      ${
        tokens.length
          ? list(
              tokens.map(
                (t) => html`<li data-token="${t.id}">
                  <div class="row-main solo">
                    <span class="row-title">${t.kind === "agent" ? `agent:${t.agent}` : t.kind} <span class="badge">${t.scope}</span></span>
                    <span class="row-why">${t.label ? `${t.label} · ` : ""}created ${whenText(t.created_at, ctx.now)}${t.last_used_at ? ` · last used ${whenText(t.last_used_at, ctx.now)}` : " · never used"}</span>
                  </div>
                  <form method="post" action="/settings/tokens/${t.id}/revoke" style="padding-right:8px"><button class="danger">Revoke</button></form>
                </li>`,
              ),
              "Tokens",
            )
          : html`<p class="muted small" style="margin:0 4px">No tokens.</p>`
      }
    `,
  });
}

export function areasSettingsPage(ctx: Ctx, areas: AreaSetting[]): Html {
  return page({
    title: "Areas",
    tab: null,
    flash: ctx.flash,
    live: ctx.live,
    top: backLink("/settings", "Settings"),
    body: html`
      <h1>Areas</h1>
      <p class="small muted">Areas hidden by default stay out of Now and start off in the More dropdown on Tasks. Set a household default per area, or override it just for yourself.</p>
      ${
        areas.length
          ? html`<div class="card" data-area-settings>${areas.map((a) => {
              const userVal =
                a.user_hidden_by_default === null
                  ? "default"
                  : a.user_hidden_by_default
                    ? "hide"
                    : "show";
              const defLabel = a.default_hidden_by_default ? "Hidden" : "Shown";
              return html`<div class="area-setting" data-area-setting="${a.area}">
                <div class="area-setting-head">
                  <strong>#${a.area}</strong>
                  <span class="small muted">${a.hidden_by_default ? "Hidden for you" : "Shown for you"}</span>
                </div>
                <form class="area-setting-row" method="post" action="/settings/areas/${encodeURIComponent(a.area)}">
                  <input type="hidden" name="scope" value="user">
                  <span>For you</span>
                  <div class="seg" role="group" aria-label="#${a.area} for you">
                    <button name="value" value="default" aria-pressed="${userVal === "default" ? "true" : "false"}"><b>Default</b> <span>${defLabel}</span></button>
                    <button name="value" value="show" aria-pressed="${userVal === "show" ? "true" : "false"}"><b>Show</b></button>
                    <button name="value" value="hide" aria-pressed="${userVal === "hide" ? "true" : "false"}"><b>Hide</b></button>
                  </div>
                </form>
                <form class="area-setting-row" method="post" action="/settings/areas/${encodeURIComponent(a.area)}">
                  <input type="hidden" name="scope" value="default">
                  <span>Default for everyone</span>
                  <div class="seg" role="group" aria-label="#${a.area} default for everyone">
                    <button name="value" value="show" aria-pressed="${!a.default_hidden_by_default ? "true" : "false"}"><b>Show</b></button>
                    <button name="value" value="hide" aria-pressed="${a.default_hidden_by_default ? "true" : "false"}"><b>Hide</b></button>
                  </div>
                </form>
              </div>`;
            })}</div>`
          : html`<div class="empty">No areas yet. Tag a task with #area to create one.</div>`
      }
    `,
  });
}

// ---------------------------------------------------------------- Notifications

export interface NotificationsData {
  settings: NotifySettings;
  devices: Device[];
  recent: LogEntry[];
  webPushKey: string;
  areas: string[];
}

const STATUS_TEXT: Record<LogEntry["status"], string> = {
  sent: "sent",
  held: "held for quiet hours",
  retry: "push service failed, retrying",
  batched: "gathered into a summary",
  undelivered: "not delivered",
};

export function notificationsPage(ctx: Ctx, d: NotificationsData): Html {
  const { settings } = d;
  const ruleById = new Map(settings.rules.map((r) => [r.id, r]));
  const checked = (on: boolean) => (on ? raw("checked") : "");
  return page({
    title: "Notifications",
    tab: null,
    flash: ctx.flash,
    live: ctx.live,
    top: backLink("/settings", "Settings"),
    body: html`
      <h1>Notifications</h1>
      <section class="card pad" data-push data-key="${d.webPushKey}" data-endpoints="${JSON.stringify(d.devices.filter((x) => x.kind === "web").map((x) => x.address))}">
        <div><strong>This device</strong></div>
        <p class="small muted" data-push-status>Checking whether this browser can show notifications…</p>
        <div class="actions">
          <button type="button" class="primary" data-push-on hidden>Turn on for this device</button>
          <button type="button" data-push-off hidden>Turn off for this device</button>
        </div>
      </section>

      <h2>Devices</h2>
      ${
        d.devices.length
          ? list(
              d.devices.map(
                (dev) => html`<li data-device="${dev.id}">
                  <div class="row-main solo">
                    <span class="row-title">${dev.label}</span>
                    <span class="row-why">${dev.kind === "apns" ? "iPhone app" : "browser"} · added ${whenText(dev.created_at, ctx.now)}${dev.last_sent_at ? ` · last sent ${whenText(dev.last_sent_at, ctx.now)}` : ""}${dev.last_error ? ` · last failed: ${dev.last_error}` : ""}</span>
                  </div>
                  <form method="post" action="/settings/notifications/devices/${dev.id}/remove" style="padding-right:8px"><button class="danger">Remove</button></form>
                </li>`,
              ),
              "Devices",
            )
          : html`<p class="muted small" style="margin:0 4px">No devices yet. Turn notifications on above, or in the iPhone app's settings.</p>`
      }
      ${
        d.devices.length
          ? html`<form method="post" action="/settings/notifications/test" class="actions"><button class="wide">Send a test notification</button></form>`
          : ""
      }

      <h2>When to tell me</h2>
      <p class="small muted" style="margin:0 4px">You hear about a change when any rule here matches it. Your own changes never notify you; an agent working for you counts as someone else.</p>
      ${
        settings.rules.length
          ? list(
              settings.rules.map(
                (rule) => html`<li data-rule="${rule.id}">
                  <div class="row-main solo">
                    <span class="row-title">${describeRule(rule)}</span>
                    <span class="row-why">${rule.enabled ? "" : html`<span class="badge">off</span> `}${rule.quiet_ok ? "even during quiet hours" : ""}</span>
                  </div>
                  <form method="post" action="/settings/notifications/rules/${rule.id}/toggle" style="padding-right:4px"><button>${rule.enabled ? "Turn off" : "Turn on"}</button></form>
                  <form method="post" action="/settings/notifications/rules/${rule.id}/delete" style="padding-right:8px"><button class="danger" aria-label="Delete rule">Delete</button></form>
                </li>`,
              ),
              "Rules",
            )
          : html`<p class="muted small" style="margin:0 4px">No rules, so nothing will notify you.</p>`
      }
      <details class="sheet">
        <summary>Add a rule</summary>
        <div class="body">
          <form method="post" action="/settings/notifications/rules">
            <fieldset class="plain"><legend class="small muted">Tell me when a task is…</legend>
              ${CATEGORIES.map(
                (c) =>
                  html`<label class="check"><input type="checkbox" name="when_${c}" value="1"> ${CATEGORY_LABELS[c]}</label>`,
              )}
            </fieldset>
            <label class="field"><span>Whose tasks</span><select name="whose">
              <option value="mine">When it's my turn (or handed to me)</option>
              <option value="owned">Tasks I own, whoever's turn it is</option>
              <option value="any">Anything I can see</option>
            </select></label>
            <label class="field"><span>Area</span><select name="area">
              <option value="">Any area</option>
              ${d.areas.map((a) => html`<option value="${a}">#${a}</option>`)}
            </select></label>
            <label class="field"><span>Changed by</span><select name="from">
              <option value="anyone">Anyone (or the passing of time)</option>
              <option value="people">A person</option>
              <option value="agents">An agent</option>
            </select></label>
            <label class="check"><input type="checkbox" name="quiet_ok" value="1"> Even during quiet hours</label>
            <button class="primary wide">Add rule</button>
          </form>
        </div>
      </details>
      <form method="post" action="/settings/notifications/rules/reset" class="actions"><button class="quiet">Go back to the default rules</button></form>

      <h2>Quiet hours</h2>
      <form method="post" action="/settings/notifications/quiet" class="card pad">
        <label class="check"><input type="checkbox" name="on" value="1" ${checked(settings.quiet !== null)}> Hold notifications overnight</label>
        <div class="verbs" style="margin-top:0">
          <label class="field"><span>From</span><input type="time" name="from" value="${settings.quiet?.from ?? "22:00"}"></label>
          <label class="field"><span>Until</span><input type="time" name="to" value="${settings.quiet?.to ?? "07:00"}"></label>
        </div>
        <p class="small muted">What comes up in quiet hours arrives as one summary when they end, unless its rule says otherwise.</p>
        <button class="primary wide">Save quiet hours</button>
      </form>

      <h2>Recent</h2>
      ${
        d.recent.length
          ? list(
              d.recent.map((e) => {
                const rule = ruleById.get(e.rule_id);
                return html`<li>
                  <div class="row-main solo">
                    <span class="row-title">${e.task ? html`<a href="/tasks/${e.task.id}">${e.task.title}</a>` : "A task you can no longer see"}</span>
                    <span class="row-why">${CATEGORY_LABELS[e.category]} · ${STATUS_TEXT[e.status]} · ${whenText(e.created_at, ctx.now)}${rule ? ` · rule: ${describeRule(rule)}` : ""}</span>
                  </div>
                </li>`;
              }),
              "Recent notifications",
            )
          : html`<p class="muted small" style="margin:0 4px">Nothing yet.</p>`
      }
    `,
  });
}

// ---------------------------------------------------------------- Misc

export function errorPage(ctx: Ctx | null, title: string, message: string): Html {
  return page({
    title,
    tab: ctx ? "now" : null,
    top: ctx ? backLink("/", "Now") : html``,
    live: ctx?.live,
    body: html`<div class="empty" data-error>
      <div class="big">${title}</div>
      <p>${message}</p>
      <p><a class="btn" href="/">Back to Now</a></p>
    </div>`,
  });
}

export function devLoginPage(users: { id: string; name: string }[], next: string): Html {
  return page({
    title: "Sign in",
    tab: null,
    top: html`<div class="title">Sign in</div>`,
    body: html`<p class="muted">Development sign-in.</p>
      <form method="post" action="/login/dev" data-hard>
        <input type="hidden" name="next" value="${next}">
        <div class="actions">${users.map((u) => html`<button class="wide" name="user" value="${u.id}">${u.name}</button>`)}</div>
      </form>`,
  });
}
