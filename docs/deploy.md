# Deploying

**What's here:** what Tuit needs to run, the configuration it reads, and what to put in front of it.

## What it needs

- The container image built from `Dockerfile` (Node 24, no build step). It listens on port 8080 and
  exposes `GET /healthz` for probes.
- PostgreSQL. Migrations run on startup, and one replica is enough.
- An OpenID Connect provider for sign-in (Keycloak, Authentik, …). Use a confidential client with
  redirect URI `${PUBLIC_URL}/auth/callback`. The provider must release a verified email address.

## Configuration

| Variable | Example | Notes |
| --- | --- | --- |
| `DATABASE_URL` | `postgresql://u:p@db:5432/tuit?sslmode=no-verify` | Use `sslmode=no-verify` for a self-signed server certificate. |
| `PUBLIC_URL` | `https://tuit.example.com` | Used for OIDC and OAuth redirects, cookies (Secure when https) and same-origin checks. |
| `TUIT_USERS` | `alex:alex@example.com:Alex,sam:sam@example.com:Sam` | The household, as `id:email:Display name` entries separated by commas. Sign-in is refused for any other email. |
| `OIDC_ISSUER` | `https://id.example.com/realms/home` | |
| `OIDC_CLIENT_ID` / `OIDC_CLIENT_SECRET` | `tuit` / secret | |
| `OIDC_TRUST_UNVERIFIED_EMAIL` | `1` | Only set this if the provider fully controls users' emails but doesn't mark them verified. |
| `MCP_JWT_ISSUER` | `https://id.example.com/realms/home` | Optional. Remote MCP connectors authenticate with this authorization server instead of Tuit's built-in one (see below). |
| `MCP_JWT_AUDIENCE` | `tuit-mcp,tuit-api` | Audiences accepted from the issuer, comma-separated. Default `tuit-mcp`. |
| `MCP_JWT_PERSONAL_CLIENTS` | `tuit-ios` | Optional. Clients whose tokens act as the person themself, not as an agent (the iPhone app). |
| `TUIT_IOS_APP_IDS` | `H7NBC2S52X.dev.andrewgarrett.tuit` | Optional. `<Team ID>.<bundle id>` of the iPhone app, comma-separated for several. Served in `apple-app-site-association`, so the app handles Universal Links (sign-in callback and Tuit web links for Now, Tasks/Search and individual tasks). |
| `MCP_JWT_JWKS_URI` | `http://keycloak.internal/realms/home/protocol/openid-connect/certs` | Optional. Where to fetch signing keys; defaults to the issuer's discovery document. |
| `APNS_KEY_ID` | `ABC123DEFG` | Optional. With `APNS_AUTH_KEY`, sends notifications to the iPhone app (see below). The key's id in the Apple Developer account. |
| `APNS_AUTH_KEY` | `-----BEGIN PRIVATE KEY-----\n...` | The APNs auth key (`.p8`) contents. A secret. Literal `\n`s are accepted. Team and bundle id come from the first `TUIT_IOS_APP_IDS` entry. |
| `GOOGLE_PICKER_API_KEY` | `AIza...` | Optional. With the next two, adds "Choose or upload from Google Drive" to the task page (see below). A browser key: restrict it to your `PUBLIC_URL`. |
| `GOOGLE_PICKER_CLIENT_ID` | `1234-abc.apps.googleusercontent.com` | A Google OAuth client of type "Web application". |
| `GOOGLE_PICKER_APP_ID` | `123456789012` | The Google Cloud project number. |
| `GOOGLE_PICKER_UPLOAD_FOLDER_ID` | `1AbC...` | Optional. Files uploaded through the picker go into this Drive folder (share it with the household) instead of the uploader's My Drive. |
| `TUIT_TIMEZONE` | `Australia/Sydney` (default) | The household zone for calendar dates. |
| `TUIT_SWEEP_INTERVAL_MS` | `60000` (default) | Background tick for time-driven feed events. Reads always sweep first anyway. |
| `TUIT_NOTIFY_BURST_MS` | `60000` (default) | After a push notification, how long further ones to the same person are gathered into one summary. `0` sends each at once. |
| `TUIT_WEBHOOK_ALLOW_PRIVATE_NETWORKS` | `1` | Let MCP event webhooks go to plain http and private addresses (local development, or a receiver in the cluster). Off by default: receivers must be public HTTPS. |
| `TUIT_WEBHOOK_RETRY_DELAYS_MS` | `10000,60000,180000,480000` (default) | Waits between attempts at a failing webhook delivery; after the last, that change is skipped. |
| `TUIT_WEBHOOKS` | `[{"for":"andrew","agent":"muse","event":"inbox.changed","url":"https://tickle.example.com/andrew-muse","secret_env":"TICKLE_WEBHOOK_SECRET"}]` | Optional. Webhook subscriptions the deployment makes itself, for receivers that can't call `events/subscribe` ([agents.md](agents.md#declared-webhooks)). Each is delivered as if `agent` (omit it for the person themself) acting for `for` had subscribed to `event` with `arguments` (optional). `secret_env` names the variable holding its `whsec_` signing secret. URLs follow the webhook rules above. |
| `TUIT_CLAUDE_TRIGGERS` | `[{"for":"andrew","agent":"claude-ai","url":"https://api.anthropic.com/v1/claude_code/routines/trig_.../fire","token_env":"CLAUDE_TRIGGER_TOKEN"}]` | Optional. Claude Code scheduled tasks to start when tasks arrive for an agent acting for a person ([agents.md](agents.md#starting-a-claude-code-session-when-work-arrives)). `token_env` names the variable holding that trigger's token, a secret. Optional `areas` (e.g. `["tuit"]`, `none` for no area) route only those areas to the trigger; at most one entry per agent and person leaves it out and takes the rest. `"send_text": false` fires with an empty body, which scheduled tasks that start a thread in a Claude project require. Fire URLs follow the webhook rules above. |
| `TUIT_CLAUDE_TRIGGER_SETTLE_MS` | `30000` (default) | How long arrivals gather before one fire covers them all. |
| `TUIT_CLAUDE_TRIGGER_MIN_INTERVAL_MS` | `120000` (default) | Least time between two fires of one trigger. |
| `TUIT_DEV_LOGIN` | `1` | Local only: pick-a-user login. Refused unless `PUBLIC_URL` is localhost, and forces a loopback bind. |
| `TUIT_TEST_CLOCK` | `1` | Tests only: exposes `POST /__test/clock`. Never set this in production. |

## In front of it

Tuit authenticates every request itself. Even so, it's reasonable to keep the web UI behind an
access proxy as well, such as Cloudflare Access or oauth2-proxy.

These paths serve machine clients and do their own authentication:

- `/mcp` accepts bearer tokens.
- `/oauth/*` and `/.well-known/oauth-*` are the OAuth server for remote MCP connectors such as
  claude.ai and ChatGPT. Consent still happens behind the normal sign-in.
- `/api/*` accepts bearer tokens for the CLI, automations and the iPhone app.
- `/.well-known/apple-app-site-association` and `/.well-known/app-auth-callback` must be public.
  Apple fetches the first so the iOS app handles Universal Links (the sign-in callback plus Now,
  Tasks/Search and `/tasks/:id` links), and the identity provider sends the sign-in code to the
  second.

If an access proxy blocks these paths, remote connectors can't connect. Header-capable clients
still can, for example with the proxy's service tokens.

The web UI's live updates are a long-lived server-sent events response on `/live`. Proxies must
not buffer it or cap the whole response's duration: Envoy's default 15s route timeout would cut it
(set `requestTimeout: 0s`), and nginx needs no change because Tuit sends `X-Accel-Buffering: no`.
Idle timeouts of 30s or more are fine; Tuit sends a heartbeat every 25s and ends each stream after
10 minutes, and the browser reconnects.

### Remote connectors through your own identity provider (recommended when exposed publicly)

Set `MCP_JWT_ISSUER` and Tuit accepts access tokens from that issuer on `/mcp`. Tuit's
protected-resource metadata then points connectors at the issuer, and the built-in OAuth server is
switched off.

- **Acting person:** the token's verified `email` picks the household member. It must be on
  `TUIT_USERS`.
- **Agent name:** the client the token was issued to becomes the agent name. `tuit-claude-ai`
  becomes `agent:claude-ai`.

Register one client per connector (claude.ai, ChatGPT, Claude Code), each with an audience mapper
for `tuit-mcp`. The metadata advertises `openid email offline_access`, so give each client the
`offline_access` scope too: without it a connector's refresh token ends with the issuer's SSO
session (Keycloak's maximum session lifespan) and the connector has to be authorised again.

This lets a gateway validate the same JWT before a request ever reaches Tuit. Expose `/mcp` and
`/.well-known/oauth-protected-resource` publicly, with the gateway checking the issuer, the
audience and a household email allowlist on `/mcp`. Keep everything else behind the access proxy.

Tuit's own tokens keep working for callers that don't go through the gateway, such as an
assistant running in the same cluster.

### The iPhone app

The app signs in with the same issuer, as a public client with PKCE (e.g. `tuit-ios`, with consent
required). Its redirect URI is `https://<PUBLIC_URL host>/.well-known/app-auth-callback`, it asks
for `openid email offline_access`, and its access tokens carry `aud=tuit-api`. Tuit issues no
tokens for it, so no Tuit endpoint has to face the internet for sign-in.

- Add `tuit-api` to `MCP_JWT_AUDIENCE` and the client to `MCP_JWT_PERSONAL_CLIENTS`, so its tokens
  act as the person, not as an agent.
- Set `TUIT_IOS_APP_IDS`.
- Expose `/api` publicly, with the gateway checking the issuer, `aud=tuit-api` and the household
  email allowlist, as for `/mcp`. The web UI doesn't use `/api`, so nothing else needs it from
  outside.

## Notifications

Browser notifications (Web Push) need no configuration: the server generates its VAPID key pair
on first use and keeps it in the database. Each person turns them on per device under Settings →
Notifications. On an iPhone the web app must be added to the Home Screen first. Outbound HTTPS
to the browsers' push services (Apple, Google, Mozilla, Microsoft) must be allowed; endpoints on
any other host are refused.

The iPhone app is notified through Apple (APNs) with an auth key (`.p8`, Certificates, IDs &
Profiles → Keys, with "Apple Push Notifications service" enabled). One key serves every app in
the team, so a key already made for another app works. The app ID needs the Push Notifications
capability, which Xcode's automatic signing adds. Set `APNS_KEY_ID` and `APNS_AUTH_KEY`; the
server works out sandbox (development builds) versus production per device.

## Google Drive on the task page (optional)

Attachments are links: Tuit never stores files or holds a Google credential. With the three
`GOOGLE_PICKER_*` settings, the task page also offers Google's own picker to choose a Drive file
or upload one. It runs entirely in the browser: each person signs in to Google the first time,
with the `drive.file` scope (only files they pick or upload through it), and the resulting link
is attached like any other.

In the Google Cloud console, in one project:

1. Enable the **Google Picker API**.
2. Create an **API key**, restricted to websites `https://tuit.example.com/*` and to the Picker
   API.
3. On the OAuth consent screen, add the `.../auth/drive.file` scope. While the app is in testing,
   add each household member as a test user.
4. Create an **OAuth client ID** of type *Web application*, with `https://tuit.example.com` as an
   authorised JavaScript origin. No redirect URI is needed.
5. The **app ID** is the project number, from the project's settings page.

For uploads that the rest of the household can open, create a Drive folder, share it with them,
and set `GOOGLE_PICKER_UPLOAD_FOLDER_ID` to the id at the end of its URL. Choosing an existing
file doesn't change its sharing, so a file only its owner can open stays that way.

## First run

Sign in, open Settings, and create what you need:

- **Agent tokens**, one per agent and per person, such as `claude` and `family-assistant`.
- **A personal token** for your own terminal.
- **A display token**, if you want a shared screen.

See [agents.md](agents.md).
