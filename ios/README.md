# Tuit for iPhone

A native SwiftUI client over the same REST API as the web app and CLI (`/api`). It doesn't
interpret anything itself: urgency, labels, recurrence and visibility all come from the server.

- **Now**: urgent items, today's sticky list (finished items stay ticked), "new since this
  morning", area chips (with a direct link from any narrowed area to all its tasks in Tasks),
  show more, and "enough for now". Swipe right to finish, left to snooze until tomorrow or pin.
- **Capture**: title-only, with `#area` at either end. Also "Add to Tuit" in Siri, Shortcuts
  and the Action button.
- **Task**: brief (Markdown), next action, whose turn, waiting, dates, links and history. Tap
  its `#area` badge to browse all tasks in that area. You can mark it done or done earlier, skip
  a routine, add a note, hand off, set waiting-for or stop waiting, snooze, pin, edit, attach a
  link, mark it no longer relevant, shelve or reopen. Every change sends `expected_revision`, so a
  concurrent edit shows up as a conflict instead of being overwritten.
- **Tasks**: browse and search everything you can see regardless of whose turn it is, with state
  chips (`Active`, `Open`, `Waiting`, `Closed`, `All`), on/off area toggle chips (`#area`,
  `No area`) so you can view "all except X", a `More` menu for areas hidden by default for you,
  status/held details, and 50-item paging. Settings → Areas lets you configure per-user overrides
  and household defaults per area.
- **Sharing**: tap Share in a task, or long-press a task in Now or Tasks and choose
  Share task. This opens the iOS share sheet with the task's web link; recipients still need
  access to the task, and sharing doesn't change its visibility.
- **Live updates**: while the app is open it polls `/api/changes` every 15 seconds and
  reloads when the feed moves.
- **Widgets**: configurable Home Screen (Small, Medium, Large) and Lock Screen (Circular,
  Rectangular, Inline) widgets for Now, optionally narrowed to a single `#area`. Home Screen
  widgets page through the full Now list with interactive up/down scroll controls; Medium and Large
  widgets also support completing single-part tasks directly and quick-capturing via `+`. Widgets
  read the shared App Group (`group.dev.andrewgarrett.tuit`) snapshot and refresh `/api/now`
  directly using the shared Keychain.
- **Apple Watch & complications**: companion watchOS app (`TuitWatch`) showing Now (Urgent,
  Today, New, Everything else, and resting state) with tap-to-view and Mark Done via iPhone, plus
  WidgetKit watch face complications and Smart Stack widget (`Corner`, `Circular`, `Rectangular`,
  `Inline`). Syncs from the iPhone via WatchConnectivity (`applicationContext` and complication
  transfers) and iOS Background App Refresh.
- **Notifications**: Settings → Notify me on this iPhone. What you're told about (rules, quiet
  hours) is set on the web and applies to every device; tapping a notification opens its task.
  Signing out stops this phone's notifications.
- **Universal Links & deep links**: `https://<host>/` (Now, with optional `?area=<area>`),
  `https://<host>/tasks/<id>` (task detail), and `https://<host>/tasks` or `/search` (with
  optional `area`, `state`, and `q`) open directly in the app when `TUIT_IOS_APP_IDS` is set on
  the server; web-only pages (`/settings`, `/queues`, `/feed`, `/tasks/<id>/inspect`) stay in
  Safari. The `tuit://` scheme also works for widgets and shortcuts (`tuit://tasks/<id>`,
  `tuit://tasks?area=<area>`, `tuit://now[?area=<area>]`, `tuit://capture[?area=<area>]`, never
  for sign-in).

| Now | Task detail |
| :---: | :---: |
| <img src="../docs/screenshots/ios-now.png" width="320" alt="Tuit for iPhone Now screen"> | <img src="../docs/screenshots/ios-task.png" width="320" alt="Tuit for iPhone Task detail screen"> |

## Offline use

After signing in online, Tuit saves Now, your tasks, their briefs and history on this phone.
Saved screens appear immediately after a cold launch. While disconnected, Tasks searches the
saved titles, briefs, next actions and notes. The banner marks saved data; urgency and dates
remain the server's last assessment until you reconnect. A view that hasn't finished downloading
shows a clear message instead of an endless spinner.

Capture (including Siri/Shortcuts), notes, edits, handoffs, waiting, completion, skipping,
closing, reopening, attachments, snooze and pin are saved to an ordered outbox **before**
sending, and show straight away: a finished task is ticked, an edit reads as edited, and a
capture can be opened, changed or finished before the server has heard of it. Saved server data
is never altered; waiting changes are laid over it whenever a screen reads it. They sync when the
app is on screen, on a background refresh when iOS grants one, or with **Sync now** in
Settings → Saved changes. Times are kept from when you tapped: "tomorrow" is the day after that,
not after reconnecting (the `Tuit-As-Of` header).

The other direction resumes from a saved place in the change feed, so coming back online or
relaunching downloads only the tasks that moved.

The request and idempotency key survive retries, so a lost response cannot create another capture
or completion. Every edit carries the revision it was made against. If the task has moved on:

- **Already that way** (finished twice, say): the change is dropped, keeping any note it had.
- **Different things changed:** it is sent again against the current task, so both survive.
- **The same thing changed:** the task shows both versions, with **Use mine** and **Keep theirs**. An answer to a question that has since been replaced can only be added as a note.
  Parts of the change that didn't clash are sent either way.

A change waiting for a choice holds back only later changes to the same task. A server that is
briefly down (502, 503, 504) counts as offline, not as a refusal. Signing out discards saved data
and unsynced changes, with a confirmation that names that consequence. If a sign-in expires
instead, unsynced changes stay safely on this phone (while hiding signed-out data) until that same
account signs back in to the same server. Snapshots and the outbox belong to one sign-in and
server, use iOS file protection, and are excluded from backup.

Enough for now, Show more and area settings still require a connection, and so does ticking a task
off in the Home Screen widget. Offline search covers only successfully downloaded data.

### Offline tests

```bash
npm ci
cd ios && mise exec -- tuist generate --no-open && cd ..
npm run test:ios:offline
```

The runner starts an isolated PostgreSQL database and the real REST server, then runs Swift
persistence/API tests, real-server integration tests, and an iPhone simulator UI test. Its local
proxy deliberately disconnects requests and drops a response after a committed write. Tests
verify deduplicated captures, completion/history, revision conflicts, saved browsing and capture
across cold launches, and reconnection. The xcresult includes a real simulator screenshot.
The fixture cleans up its server and database. Port 18089 must be free. Set
`TUIT_IOS_DESTINATION` or `TUIT_IOS_DERIVED_DATA` to override the simulator or build directory.
Ordinary Xcode tests run the persistence/API suite without the fixture; use the runner for full
integration and UI coverage. GitHub's iOS workflow runs the full fixture-backed suite on PRs that
touch `ios/` or `tests/harness/`, and on every merge to main. Its `ios` check reports on every PR
either way and is required to merge.

## Signing in

The app signs in with the household's identity provider (Keycloak), not with Tuit. It uses
standard OpenID Connect in a browser sheet (`ASWebAuthenticationSession`), as the public client
`tuit-ios` with PKCE and a consent screen:

1. It opens Keycloak's authorization endpoint, found from `TuitIssuer` in Project.swift.
2. Keycloak sends the code to `https://<host>/.well-known/app-auth-callback`. That is a Universal
   Link: iOS gives it only to this app, because the app's associated domains list the host and
   the server's `apple-app-site-association` names the app. A `tuit://` scheme would not do,
   because any app can claim one.
3. The app redeems the code and its PKCE verifier at Keycloak's token endpoint. It asks for
   `offline_access`, so the refresh token outlives the browser session.
4. The refresh token lives in the Keychain. Access tokens (`aud=tuit-api`) are kept in memory
   and renewed shortly before they lapse, or once after a 401.
5. On `/api`, the gateway checks each access token before Tuit sees it, as for `/mcp`. Tuit
   checks it again and, because `tuit-ios` is a personal client, acts as the person rather than
   as an agent.
6. Signing out revokes the refresh token at Keycloak.

Tuit itself issues nothing for the app.

For this to work:

- the server is the one in `Project.swift` (`host`), since entitlements are fixed at build time;
- Keycloak has the `tuit-ios` client, with that callback as its redirect URI;
- Tuit has `TUIT_IOS_APP_IDS`, `tuit-api` in `MCP_JWT_AUDIENCE`, and `tuit-ios` in
  `MCP_JWT_PERSONAL_CLIENTS` (see docs/deploy.md).

Any other server, such as `npm run local`, works with a pasted personal token from
Settings → Tokens.

## On your iPhone

On a Mac where Xcode is signed in to the team, plug in the phone (unlocked, Developer Mode
on) and run:

```bash
./ios/build-and-install.sh
```

It generates the project, builds a Release build, installs it and launches it. After the first
cable install you can pair the phone over Wi-Fi in Xcode (Window → Devices), and later installs
don't need the cable.

## TestFlight with Xcode Cloud

The generated Xcode project and shared scheme are checked in so Xcode Cloud can discover the
archive scheme in its workflow editor. `ci_scripts/ci_post_clone.sh` installs the Tuist version
pinned in `.mise.toml` and regenerates the project after Xcode Cloud clones the repo. When
`Project.swift` changes, regenerate and commit the project too. One-time setup, on a Mac with
Xcode signed in to team `H7NBC2S52X`:

1. The App Store Connect app record for `dev.andrewgarrett.tuit` exists.
2. In the Apple Developer portal, the App Group `group.dev.andrewgarrett.tuit` exists and is
   enabled on all four App IDs (`dev.andrewgarrett.tuit`, `dev.andrewgarrett.tuit.widgets`,
   `dev.andrewgarrett.tuit.watchkitapp`, `dev.andrewgarrett.tuit.watchkitapp.widgets`), and
   `dev.andrewgarrett.tuit` has **Associated Domains** and **Push Notifications** enabled.
3. Run `cd ios && tuist generate`, open `Tuit.xcodeproj`, then choose Product → Xcode Cloud →
   Create Workflow for the `Tuit` scheme and grant access to `werdnum/tuit`.
4. Edit the workflow:
   - start condition: changes to `main` under `ios/`;
   - action: **Archive**, platform iOS;
   - post-action: **TestFlight Internal Testing**, to your internal group.
5. Start a build. The build number comes from Xcode Cloud.

Nothing about the workflow is stored in the repo. If `ci_post_clone.sh` fails to find Tuist,
check that the workflow's clone includes `ios/.mise.toml`.

## Building

Generate the project with [Tuist](https://tuist.dev) (`brew install tuist`, or `mise install`):

```bash
cd ios
tuist generate            # writes Tuit.xcodeproj and opens it
xcodebuild -project Tuit.xcodeproj -scheme Tuit \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test
```

Signing is automatic, with team `H7NBC2S52X` and bundle id `dev.andrewgarrett.tuit`. To use
another team, change both in `Project.swift`, along with `host`. If the repo is on a network or
shared volume, pass `-derivedDataPath` pointing at a local disk.

### Against a local server

`npm run local` serves on `http://localhost:8080`. The simulator can reach it, and App
Transport Security allows local networking. Debug builds also accept launch environment
variables, which skip sign-in for screenshots:

```bash
SIMCTL_CHILD_TUIT_SERVER=http://localhost:8080 SIMCTL_CHILD_TUIT_TOKEN=<personal token> \
SIMCTL_CHILD_TUIT_OPEN=<task id> xcrun simctl launch booted dev.andrewgarrett.tuit
```

## Not yet

- Queues and notification rules. They're configured on the web.
