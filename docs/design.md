# Design

A household tracker for unfinished business. The organising idea: **what exists**, **what deserves
attention now**, and **who can take the next step** are separate questions, and visibility
(household / private) is a fourth, orthogonal one. This document is approach-level; field names
and wire formats live in the code and tests.

## Stack

- Node 24 running TypeScript directly (type stripping, no build step), Hono for HTTP.
- PostgreSQL (production: `storage-cluster` via the Zalando operator). Plain SQL through `pg`;
  migrations are numbered `.sql` files applied at startup.
- Web UI is server-rendered HTML with a little progressive-enhancement JS. It works as an iPhone
  home-screen app (manifest, safe-area insets, large tap targets). Rendering on the server means
  private filtering happens in one place, before any HTML exists.
- One domain layer (`src/domain`). REST (`/api`), web pages, MCP (`/mcp`) and the CLI (a REST
  client) are all thin adapters over it. No adapter interprets recurrence, completion or visibility.

## Identity and authority

- Humans sign in with OIDC (Keycloak). Emails map to a fixed household roster from config; an
  unknown email cannot sign in.
- Agents use bearer tokens. A token is **issued by a human** (web settings page, or the operator's
  `admin mint-token`) and is bound server-side to that human and an agent name (`claude`,
  `family-assistant`, ...). The server derives the principal from the token; there is no
  client-supplied `acting_for`. Scopes: `read` or `write`.
- A **display** token is bound to no human and sees household items only. It is for shared
  surfaces such as a kitchen screen.
- A **personal** token is the human themself, e.g. for their own terminal. It has no agent name, so
  it follows human rules (a checkpoint may leave the actor unchanged; viewing Now fixes the day's
  list).
- Remote MCP connectors (claude.ai, ChatGPT) use a small built-in OAuth 2.1 server: discovery,
  dynamic client registration, and authorization code with PKCE (S256) plus rotating refresh
  tokens. Consent happens behind the person's normal SSO session. The result is an ordinary agent
  token bound to whoever approved it, so there is no second permission model. A connector that
  asks for read-only access cannot be granted write.
- The **iPhone app** signs in with the identity provider itself, as a public client with PKCE, and
  presents the provider's access tokens like a connector does. Its client is configured as
  *personal*, so it acts as the person rather than as an agent. The provider sends the code to an
  https Universal Link on Tuit's host (`/.well-known/app-auth-callback`), which
  `apple-app-site-association` gives only to the Tuit app's Team ID and bundle ID; a custom URL
  scheme could be claimed by any app.
- An email counts only if the identity provider marks it verified.

### Visibility

`household` (default) or `private`. A private task is visible only to its owner and to agents
acting for the owner. Every read path (task get, query, search, queues, Now, feed, export, HTML)
goes through one visibility predicate in SQL. A private task cannot be handed to another human;
make it household first. Queues also carry visibility: a private queue's *definition* is hidden
from others, and a household queue shows each viewer only what that viewer may see.

## Task model

- **title** is the outcome. **brief** is the short editable current situation. **next_action** is
  the one thing to do next. **done_means** is optional, mainly for agent work.
- **area** is which part of life a task belongs to (`home`, `tuit`, `cluster`): one optional
  lowercase word. It is deliberately flat and single — not a project hierarchy, and not a tag
  set — so "show me the Tuit stuff" has one exact answer. A capture that starts or ends with
  `#word` files the task there. An area can be **hidden by default** (a household default per area
  that each person can override for themselves, e.g. hiding a machine-filled area or an area that is
  mostly one person's from everyone else without making it private): see *Now* and *Tasks* below.
- **parts**: a task can be broken into parts, one level deep. The parent is the outcome ("Europe
  trip booked"); each part is a step that shows up on its own, labelled with its parent. While
  any part is open or waiting, the parent is held out of Now (computed, not a state); when the
  last part closes, the parent comes back with a note asking whether it's done. Closing a parent
  with open parts needs an explicit choice: close them as done, mark them no longer relevant, or
  keep them as separate tasks. A part can't have parts, routines can't be parents or parts, and a
  household parent can't have a private part (it would reveal it); a household part of a private
  parent is fine, and others simply don't see what it's part of. A new part takes its parent's
  area and visibility. Deliberately not here: more levels, progress bars, project pages. A part
  added to a parent doesn't close with the parent's own `expires`; it stays open and linked.
- **next actor** is whose turn it is: a named human, a named agent, or anyone. Capture defaults to
  the creator. **owner** is who is responsible overall (defaults to the creator). They differ once
  a task changes hands.
- **state**: `open`, `waiting`, `done`, `expired` (no longer relevant or possible; reason kept),
  `shelved` (gone cold, still searchable). Closed tasks are never deleted.
- **waiting** has a kind:
  - `reply`: waiting on someone or something external. When the optional follow-up moment
    arrives, the task appears in the next actor's Now as "chase: waiting for X since ...". It
    stays `waiting` until someone records the reply (a checkpoint back to `open`) or pushes the
    follow-up out.
  - `until`: nothing to do before a moment; the task reopens automatically then.
  - `task`: blocked by another task. It reopens when that task closes, with a system note
    saying *how* it closed. "Blocker was shelved" is a different situation from "blocker done",
    so the human gets to decide what happens next. Each task links to the other: the waiting
    task names its blocker, and the blocker lists what is waiting on it (only tasks the reader
    may see).

  "Waiting for a human decision" is not a waiting state. It is a handoff: `open`, next actor =
  that human, next action = "Decide: ...". That puts it in their Now. For a bounded decision
  (a binary choice or 2–6 options), the task can also carry a single pending **question**
  (`prompt`, `options`, and `return_to`, defaulting to whoever asked): tapping an option (or
  supplying a custom answer with an optional note) atomically logs a `decision`, clears the
  question, and hands the task straight back to `return_to`. Closing, waiting, or handing off
  to someone else clears a pending question automatically.

### Time

Every time field is a **moment**: either a calendar date (Australia/Sydney) or an exact instant.
They are stored in separate columns and never collapse into a midnight timestamp.

- `available_from`: hidden from attention before this (a date means start of that local day).
- `target`: would like to do it around then. Passing it is not "overdue"; it only raises ordering.
- `deadline`: consequences after this. Deadlines within 2 days, and passed deadlines on unfinished
  tasks, are **urgent**: they are always shown, outside any visible limit.
- `expires`: after this the task automatically becomes `expired` (a date means end of that local
  day). Notes are preserved.

Relationships are stored as rules as well as results: `target = deadline − N days` and
`available_from = deadline|expires − N days`. When the anchor changes, the derived value moves.
Setting the derived field directly removes its rule.

**Snooze** is per person and changes attention only, never dates. It hides a task from that
person's shortlists, but never from the urgent list. A handoff clears the recipient's snooze,
because it is now their turn. A checkpoint can ask for `resurface_in_days`, which snoozes the task
for its next actor ("try again in 3 days").

**Urgency beats everything else.** An unfinished task with a deadline within 2 days (or already
passed), or one that expires within 24 hours, is urgent even if it is snoozed, waiting, or not yet
available.

### Recurrence (shipped subset)

A recurring task is one persistent task with a recurrence rule. Completing it appends a completion
entry, records `last_done_at`, and keeps it open. There are no instances, so there is never a
backlog.

While a routine is between occurrences it is `open` but **resting**: it keeps its next action and
actor, and is simply not attention-worthy until its time comes. A new routine is due immediately
unless it is created with a `last_done` value.

- `after_completion` (every N days after actually doing it). It becomes attention-worthy N days
  after the last completion. However long ago that was, there is one item, which reads "last done
  40 days ago · every 14 days".
- `since_done` (time-since-done). It has no due date. It stays quiet until N days have passed,
  then shows "last done 18 days ago", with prominence growing as the gap grows. It is never
  labelled overdue.
- Retrospective completion ("I did it Thursday") takes a date or an instant. `last_done_at` is the
  latest *actual* completion time, not the latest recorded one.
- The schedule anchor is `max(last_done_at, last skip)`. **skip** records a deliberate pass: it
  moves the anchor (so the routine rests another N days) but never changes `last_done_at`. The
  label always reports the last *actual* completion, so skipping never resets time-since-done.
- Calendar-based routines (each Tuesday, with a missed-occurrence policy) are deferred.

### Attachments

A task holds links to files, never the files: an attachment is a URL, a title, an optional MIME
type and who added it, kept in a `jsonb` column on the task. Storage, previews and access control
belong to wherever the file lives, usually Google Drive. So the cluster needs no object store,
backups stay the size of the text, and Tuit holds no Google credential:

- agents upload with their own tools (Family Assistant's Drive access, a connector) and call
  `attach_link`;
- people paste a link, or, when configured, use Google's picker in the browser, which signs them
  in to Google itself with the `drive.file` scope and hands back the link.

Only http(s) links without embedded credentials are accepted. Attaching or removing is a revisioned
mutation like any edit: it is recorded in the history (`attached`/`detached`, with the link) and
announced on the feed as `updated` with `fields: ["attachments"]`. A link is exactly as visible as
its task; whether someone can open it is up to the file's own sharing, which is why uploads through
the picker can be sent to a household folder.

## Activity and change history

`activity` is append-only per task. Each entry records a kind (note, research, decision, attempt,
handoff, completion, skip, state change, edit, attached, detached, system), the author (human, or agent-for-human), when
it happened, and when it was recorded. Field edits are logged with before/after values. The web
feed shows the human-meaningful kinds; system entries remain visible in the inspect view.

## Mutations: checkpoint, revisions, idempotency

- Every task has a `revision`. Mutations may pass `expected_revision`; a mismatch is a 409 that
  returns the current task. The web UI always sends it, so an agent's retry cannot silently clobber
  a phone edit. Completing or closing a task that already is that way passes at any revision:
  there is nothing to clobber, and a second "done" from a stale screen isn't a conflict.
- A change that waited on an offline device may say when it was made in a `Tuit-As-Of` header
  (REST only), so dates in words ("tomorrow") mean what they meant then.
- Mutations may carry an **idempotency key**, scoped to the principal. A replay returns the
  original result without re-applying.
- **checkpoint** is one transaction: it appends a progress entry and optionally changes next
  action, next actor, state or waiting condition, and brief. An agent **must** state the next
  actor explicitly, even if that is itself. A human may leave it unchanged. So an agent cannot
  record "waiting for Alex" without the task landing in Alex's Now. `hand_off` is a checkpoint
  that changes the next actor.
- **claim** is for multiple workers. It atomically takes the eligible task whose next actor is
  the calling agent that ranks highest by the priority of the person the agent acts for (P0, then
  P1, then P2; oldest first within each), with a lease. It can be limited to some areas and to
  some priorities, so a worker can reserve a slot for P0 work. Both filters are checked again once
  the row is locked, since either can change between the read and the lock. When claiming, the agent declares whether the work has
  external side effects (sending email, booking). A lapsed claim without side effects silently
  returns to the pool. A lapsed claim **with** side effects is never auto-retried: it surfaces to
  the owner as "claim lapsed, check before retrying", and a human releases it. While a task is
  claimed, an agent must present the claim's id to change it, so two conversations running as the
  same agent can't both act on one piece of work; people can always step in without it.
- The tracker grants no authority to act in the world. Whether an agent may send an email is
  decided by that agent's own permission system. Task content (an imported email, a research
  note) is data, never an instruction.

## Sweep (time-driven behaviour)

A single `sweep(now)` owns all time-driven transitions. It expires tasks past `expires`, reopens
`until` waits and finished `task` dependencies, and emits once-only feed events (became available,
deadline approaching, routine went stale, claim lapsed). It runs under a Postgres advisory lock,
before every request that reads or writes tasks, and every minute in the background. With a
controllable clock, behaviour depends only on the clock, never on whether a background tick
happened.

## Change feed

Visibility of past events follows the task's *current* visibility. Making a task household
deliberately shares its history. Making it private hides the history from future reads, but it
cannot recall events a consumer has already read.


`events` is an append-only log with a monotonically increasing `seq`. The event types are created,
updated, checkpoint, handed_off, completed, skipped, state_changed, became_available,
deadline_approaching, routine_stale, expired and claim_lapsed. `GET /api/changes?after=<cursor>`
returns events the caller can see *under the task's current visibility*. Events do not snapshot
titles, so a task made private later disappears from everyone else's feed history too. Each task
event does record whose turn the task was as of its write, and everything that asks "did this
reach X's inbox" (inbox watches, webhooks, notifications) reads that rather than the task's
current `next_actor`, which a slow reader would otherwise see after later handoffs. Webhooks
are deferred.

### Notifications

Tuit sends push notifications itself: Web Push to browsers (including the Home Screen web app on
an iPhone) and APNs to the iPhone app. Tapping one opens the task. It sends them rather than
leaving delivery to an agent because it alone sees every person's feed under their own
visibility, and knows the devices and the app the notification should open.

Each person's notifications are decided from the change feed **read as them**, so they only
hear about what they can see, with a per-person cursor so a restart neither repeats nor drops
anything. The events one write produces (a checkpoint that hands off and changes state) are one
change, reported once. A person's own direct changes never notify them; an agent acting for
them counts as someone else.

What is worth a notification is per-person **rules**: a rule names kinds of change (handed
over, ready to act on, deadline close, an agent's claim lapsed, closed, a note or progress,
newly added), whose tasks (*my turn*, *tasks I own*, *anything I can see*), optionally one area,
and optionally who made the change (a person or an agent; time-driven changes pass either).
Any matching rule sends it. New people start with "handed to me, ready or deadline close when
it's my turn" and "deadline or lapsed claim on tasks I own".

**Quiet hours** hold what comes up (except rules marked to break through) and release one
summary when they end, leaving out tasks that already broke through. **Bursts** coalesce the
same way: the first notification goes out at once, and anything else for that person within
`TUIT_NOTIFY_BURST_MS` (a minute) is gathered and sent as one summary when the window ends (or
as an ordinary notification, if it came to just one change). Decisions are logged by
id, never content; the log is what makes delivery once-only and what the settings page shows as
Recent, with the rule that matched. Text is rendered when it is sent, through the visibility
filter. The VAPID key pair is generated and kept in the database, so Web Push needs no
operator setup; push endpoints must be on a known push service.

A device stops when its person leaves it: a browser subscribed from a signed-in page is tied to
that sign-in and goes when it ends, and the iPhone app withdraws its token before signing out
(by its token alone if the sign-in has lapsed, since only the phone knows it).

### Live updates in the web UI

Signed-in pages keep an `EventSource` open on `GET /live` (session cookie only). Each page carries
the feed cursor it was rendered at, so nothing between render and connect is missed. Writers
`pg_notify` on commit with no content: `*` when the feed moved, or a person's id for changes only
to their own Now (snooze, pin, enough for now). One `LISTEN` connection per process fans
out to the open streams; each stream re-reads the feed *as its own principal* and sends `change`
only if its visible cursor moved (or, for a personal wake, to that person alone). The page then
re-fetches itself through the normal renderer and swaps it in, unless it already shows the change
(its own cursor, or for a personal change its render time, is past it), which is how a tab skips
refreshing for its own actions. Nothing task-shaped crosses the stream, so private filtering stays
where it already is.

The swap keeps what the person is in the middle of: an open sheet is kept as the node it was
(fields, and the `expected_revision` it was opened at, so a concurrent edit still surfaces as a
conflict), typed text, focus, scroll and the message on screen. A page produced by a refused or
conflicting post is left alone until the next navigation. Hidden tabs catch up when shown.

Streams send a heartbeat comment every 25s and end after 10 minutes; the browser reconnects with
`Last-Event-ID`, which also re-checks the session. Some pages change with time alone (a new
day's list at 4am, "enough for now" running out), which no event announces, so a page older than
10 minutes also refreshes, while it's on screen or as soon as it's shown again. Accepted trade-off: when a task or queue becomes
private, other people's open pages aren't told (the feed hides that event from them), so it stays
on screen until their next update, navigation or 10-minute refresh.

### Events for agents (MCP)

Agents watch resources (`tuit://inbox`, `tuit://inbox/<actor>`, `tuit://tasks/<id>`,
`tuit://changes`) rather than event types: what an agent wants is "is there something for me",
and the same names serve both delivery paths. Both read the change feed *as the agent's
principal*, group one write's events into one change (as notifications do), and match each
change against the watches. Self-change suppression is per watch: user + agent equality
normally suppresses a change, except arrivals in that principal's own inbox. `created.next_actor`,
`handed_off.to`, and `state_changed` to open identify those arrivals. Creation/handoff use the
event's destination even if the task has since moved; reopening records `next_actor` too
(older events fall back to the current task). No credential or conversation identity is inferred.
Task/feed watches and watches of other inboxes retain self-change suppression. All transports
use this same filter and still advance past visible, suppressed events.

An explicit REST/MCP handoff emits `handed_off` even when from/to are equal. A checkpoint that
merely retains its actor does not. This deliberate handoff does not clear a live claim, alter
claim authorization, or bypass availability checks. Time-driven readiness/claim lapse have no
actor and retain existing behavior. Clients must read/claim current work before acting:
notifications can describe a historical arrival, and side-effect claims still require review.
The same chat receives its own explicit arrivals too; without conversation identity there is
no safe way to distinguish them. Routine notes, claims, completion and unchanged assignments
stay quiet to avoid feedback loops.

For changes made by others, an inbox watch matches when the task is
the actor's turn now, or a `handed_off` (which records `from` as well as `to`), `created` or
`claim_lapsed` names them, so a task leaving the agent's hands is reported too.

- **MCP resource subscriptions** use the spec's own mechanism, so standard clients need nothing
  Tuit-specific. Requests stay stateless (a fresh server per POST); `initialize` returns an
  `Mcp-Session-Id` whose row in `mcp_sessions` holds the subscriptions and a feed cursor. The
  session's `GET /mcp` stream wakes on the same `LISTEN` as live pages and sends
  `notifications/resources/updated` carrying only the URI, so content still goes through a normal
  read. Keeping the cursor in the database means a restart neither drops nor needs to replay
  anything: the reconnecting stream catches up. A newer stream for a session replaces an older
  one, and streams end after 30 minutes so a revoked token stops being served.
- **`wait_for_events`** is the fallback for clients that only call tools (most hosted
  connectors): a long poll of at most 50 seconds, which stays inside common proxy timeouts, with
  the same matching and a cursor the caller passes back.

- **The MCP Events extension** (SEP-3415) is for hosted clients that can do neither, such as
  ChatGPT: it offers the same three watches as event types (`inbox.changed`, `task.changed`,
  `feed.changed`) by webhook or poll. It only exists in protocol revision `2026-07-28`, which the
  SDK doesn't speak yet, so `/mcp` is dual-era: a POST whose version (header or `_meta`) is
  newer than the handshake revisions is answered statelessly by `src/mcp/modern.ts`. It answers
  `server/discover` and `events/*` itself and hands everything else to the same per-request
  server the legacy path builds, through an in-process initialize, so tools exist once.

  Webhook subscriptions live in `webhook_subscriptions`, keyed by a hash of (user, agent, URL,
  event, canonical arguments), so subscribing again refreshes rather than duplicates. Each holds
  a feed cursor, and a delivery loop woken by the same `LISTEN` reads the feed *as the
  subscriber*, POSTs one signed change at a time, and moves the cursor only when the receiver
  acknowledges or Tuit gives up on that change. An endpoint is challenged before its first
  subscription (cached per principal and URL for a week). POSTs go only to public HTTPS
  addresses, checked at connect time against the address actually dialled, with no redirects.

Deliberate simplifications in the Events extension support: header checks accept a missing
`Mcp-Method`/`Mcp-Name` (but refuse one that disagrees with the body), because ChatGPT's own
samples are looser than the draft; `CallbackEndpointError` uses ChatGPT's documented `-32015`
rather than the draft's provisional code; no-expiry subscriptions are never granted (a week at
most, so a credential the issuer revokes stops being served); push (`events/stream`) and the
`gap`/`terminated` control messages aren't offered, since ChatGPT uses neither; retry state is in
memory, so a restart retries a failing delivery from its first attempt; and like live pages it
assumes one replica.

## Attention: Now and queues

A queue is typed, stored data. It has a filter (actor, states, contexts available, text, area,
recurrence, visibility), an ordering (a fixed list of rule names), a `visible_limit`, and an enabled flag.
Queues never mutate tasks. Appearing in an agent's queue grants nothing; `claim` is the dispatch
step.

- **Contexts**: tasks have `requires` (hard, e.g. `computer`, `business_hours`) and `prefers` (soft,
  e.g. `evening`). A queue declares which contexts it offers. Unmet requirements exclude a task;
  preferences only affect ordering. `business_hours` and `evening` are computed from the clock when
  no queue asserts them.
- **Explain**: for any queue and task, the engine returns the list of checks it applied (included,
  excluded because X, beyond visible limit at position N). Preview evaluates an unsaved config.
- **Urgent**: every queue result carries an `urgent` list evaluated outside the visible limit. It
  obeys the queue's actor, text, area and visibility filters, but ignores availability, snooze,
  contexts and the limit.
- **Ordering rules** (fixed set): `priority` (P0, then P1, then P2), `urgency` (urgent items,
  soonest first), `follow_up` (a lapsed claim or a follow-up that has arrived), `target` (target
  reached, then the nearest target or deadline), `staleness` (routine gap ratio),
  `preferred_context`, `oldest`. The default order is that list.

**Now** is the built-in default queue for the signed-in person. It shows available open tasks whose
next actor is them or anyone, due or stale routines, lapsed claims they own, and waits whose
follow-up has arrived: all of them, not a cut-down few. Its urgent list also includes tasks the person *owns* while
someone else holds the next action, because a commitment stays theirs.

- The shortlist is **sticky per day**: which tasks are on it is fixed when it is made, and
  completing items leaves them ticked at the bottom rather than sliding replacements in. Its order
  is not fixed: open items follow the current ranking, so a priority change or a deadline coming
  close moves them. It is made from the top 5, leaving out P2 tasks.
- **Enough for now** hides the shortlist until tomorrow morning (4am local). Urgent items still show.
- An item leaves the plan when it stops being eligible (handed away, snoozed, waiting), and is
  not replaced. Items finished today stay, ticked.
- A deadline only ranks as a deadline once it is urgent. Until then it sorts by date alongside
  targets, after missed targets, so a December deadline does not lead in October.
- A **missed target** leads its band for a week. A target missed more than 7 days ago sorts as if
  the task had none, so a forgotten target can't hold the top for ever; Explain says so.
- A **part with no deadline of its own** uses its parent's deadline for ordering and for urgency.
  It is computed when the list is ranked, never written onto the part, so moving the parent's
  deadline moves its parts. (Notifications about an approaching deadline still come from the
  parent alone.)
- A recent handoff does not rank. *New since this morning* is where a handoff shows up.
- **New since this morning**: eligible tasks outside the plan that were captured, handed to the
  person, or became available after the plan was made. They show beneath the shortlist, so
  capture and handoffs get visible feedback without reshuffling the plan. "Enough for now" hides
  them too; only urgent items show through it.
- **Everything else**: every other eligible task follows, in ranking order, so nothing hides
  behind a "show more" tap. It is paged 50 at a time (`limit` on the API, a number or `all`; a link on the page);
  "Enough for now" hides it like the rest.
- There is no rollover ceremony. A new day computes a fresh shortlist, and expired items are
  already gone.
- **Narrowing to an area** filters what Now shows (the plan, new items and urgent ones in that
  area), and "everything else" becomes the area's other eligible tasks. It never changes the day's plan, which
  is always made from everything not hidden, so switching between areas can't reshuffle the list.
  Because Now still shows only what needs the signed-in person, narrowed Now also reports
  `area_other_count` — active tasks in that area assigned to others or agents, waiting, snoozed or
  resting — and links directly to `/tasks?area=<area>` to browse them all.
- **Tasks (`/tasks`, also `/search`)** is the browse-and-search view of everything visible to the
  person, regardless of whose turn it is, snooze, or resting. It filters by state (`Active`,
  `Open`, `Waiting`, `Closed`, `All`), text, and **on/off area toggles** (so you can turn off one
  area to see "all except X"). Areas hidden by default for the person start off and live in a
  **More** dropdown where they can be toggled on at any time.
- **Areas hidden by default** are resolved per person with a household default per area: each area
  has a default (shown unless changed), and any person can override it just for themselves (or
  clear their override back to the area default). Hidden areas stay out of Now, out of every queue
  that doesn't name them in `areas`, and start off in the **More** dropdown on Now and Tasks;
  naming or toggling the area on shows them as usual, and `/queues/open` ("Everything open") still
  includes them.
  Their tasks never join the day's plan. Urgent ones still show in the urgent list, because urgent
  items always show. Unnarrowed Now carries one line per hidden area with tasks that would
  otherwise be there ("#security: 14 hidden, oldest 41d", the age being how long the oldest has
  been the person's turn), so nothing rots unseen, and Explain names the reason (`area_hidden`).
  Hiding is about what a person sees: a queue of an agent's turn, `claim_next`, inboxes and
  dispatch are unaffected.

### Priority

Each person gives a task a priority of **P0, P1 or P2**; P1 is the default. Three levels only, on
purpose: "pin it", "normal" and "sink it" were already the levers people reached for, and a finer
scale invites re-ranking that no one keeps up.

- **Bands, not a tiebreak.** Every P0 task sorts before every P1, and every P1 before every P2.
  Urgency, follow-ups, dates, staleness, context and age sort only inside a band.
- **The urgent list ignores priority.** A deadline within 48 hours (or passed), or an expiry within
  24 hours, shows in the urgent list whatever the priority, so a P2 task with a real deadline still
  surfaces.
- **P0** puts the task at the top of today's plan straight away, as the pin used to.
- **P2** tasks stay on Now, at the bottom of "everything else", and are never picked for the
  day's plan or shown under *New since this morning* (setting P2 takes a task off today's list).
  They don't need snoozing and don't resurface.
- Priority is per person, like snooze, and changes no shared task field. A person sets it in the
  UI (P0 / P1 / P2 on a row's menu and on the task page), the CLI (`tuit priority`) or the API,
  or gives it when creating the task (`priority` on create, in the same transaction, so the change
  feed never shows the task at P1 first).
  An agent sets it (`set_priority`) only when the person says so, never on its own judgement, and
  never invents a deadline to make something sort first.
- Explain reports the band, and any date that orders the task differently from what its own fields
  suggest: a parent's deadline it borrows, or a long-missed target it ignores.
- The iOS app still sends a pin: pinning sets P0, and unpinning a P0 task sets P1.

## Deliberate simplifications

- A single household per deployment. The roster lives in config.
- Snooze and priority are per person. Everything else is shared task state.
- Live updates compare server clock readings for personal changes (snooze, priority, today's list),
  which leave nothing in the feed. That's exact with one server process, which is how Tuit is
  deployed. Across replicas with skewed clocks, a personal change could wait for the next
  refresh; a database-backed marker would fix that if Tuit ever runs more than one.
- Notification rules are additive (any match sends); there are no "except" rules or per-task
  mutes. Turning a rule off, or narrowing it to an area, covers the household's cases.
- A notification's text crosses Apple's or the browser vendor's push service. Web Push
  payloads are encrypted end to end; APNs payloads are not, as with any iPhone app.
- The feed remains the integration point for agents; feed consumers acting for a person see only
  what that person sees.
- MCP resource notifications are a nudge to re-read, not a log. A client may get a duplicate
  "updated", and one written to a connection that dies without the server noticing isn't resent,
  so a client that reconnects its stream should re-read what it watches. `wait_for_events` with
  its cursor is the path that never skips a change.
- Attachments are links only. Tuit doesn't copy, preview or check access to the file, and removing
  a link leaves the file alone.
- No full-text index. Search is `ILIKE` over title, brief, next action and activity bodies, which
  suits a household-sized dataset.

## Deferred

Calendar-based routines are an accepted scope reduction: the prototype ships
the two models that need no instances, and calendar routines will need a real template/instance
split. Also deferred: general-purpose webhooks out of the change feed (MCP event webhooks exist; see above); offline PWA capture. The native iPhone app (`ios/`) is
a REST client and polls the feed while open.
