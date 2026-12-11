import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, expect, test } from "vitest";
import { Api, TestServer } from "../harness/server.ts";
import { ok, type Tuit, tuitAs, tuitWithStdin } from "./cli.ts";

let server: TestServer;
let alexToken: string;
let tuit: Tuit;
let run: (...args: string[]) => Promise<string>;

beforeEach(async () => {
  server = await TestServer.start();
  await server.setClock("2026-10-05T09:00:00+11:00"); // Monday morning, Sydney
  alexToken = await server.mintToken("alex", "cli");
  tuit = tuitAs(server, alexToken);
  run = ok(tuit);
});

afterEach(async () => {
  await server.stop();
});

const addId = async (...args: string[]): Promise<string> =>
  JSON.parse(await run("add", ...args, "--json")).task.id;

test("a title-only capture shows up in Now", async () => {
  await run("add", "ring", "the", "vet", "about", "Milo's", "teeth");

  const now = await run("now");

  expect(now).toContain("ring the vet about Milo's teeth");
});

test("now --area lists the area's tasks without claiming there's nothing", async () => {
  for (let i = 1; i <= 5; i++) await run("add", `chore ${i}`);
  await run("now");
  await run("add", "fix the feed cursor", "--area", "tuit");
  await run("now");

  const tuitNow = await run("now", "--area", "tuit");

  expect(tuitNow).toContain("fix the feed cursor");
  expect(tuitNow).not.toContain("Nothing");
});

test("a note appears in the task's history", async () => {
  const id = await addId("Find a pool fence repairer");

  await run("note", id, "Found two candidates in Marrickville", "--next", "me");

  expect(await run("show", id)).toContain("Found two candidates in Marrickville");
});

test("an agent note without --next shows the server's explanation and fails", async () => {
  const id = await addId("Find a pool fence repairer");
  const agent = tuitAs(server, await server.mintToken("alex", "claude"));

  const r = await agent("note", id, "Found two candidates");

  expect(r.code).not.toBe(0);
  expect(r.stderr).toMatch(/Agents must say whose turn it is next/);
});

test("a routine done yesterday reads 'last done yesterday' and shows once after 40 days away", async () => {
  const id = await addId("Clean the gutters filter", "--every", "7");

  await run("done", id, "--at", "yesterday");

  expect(await run("show", id)).toContain("last done yesterday");
  await server.setClock("2026-11-14T09:00:00+11:00");
  const now = await run("now");
  expect(now.split(id).length - 1).toBe(1);
});

test("a dropped task is found by search as expired, with its notes kept", async () => {
  const id = await addId("Check in for the Melbourne flight");
  await run("note", id, "Qantas check-in opens 24h before", "--next", "me");

  await run("drop", id, "--reason", "flight was cancelled");

  expect(await run("search", "melbourne")).toMatch(
    new RegExp(`${id}\\s+\\[expired\\]\\s+Check in for the Melbourne flight`),
  );
  const shown = await run("show", id);
  expect(shown).toContain("Qantas check-in opens 24h before");
  expect(shown).toContain("flight was cancelled");
});

test("a queue run through the CLI matches REST, and why explains membership", async () => {
  const api = new Api(server.url, alexToken);
  const mk = async (title: string, requires: string[]) =>
    (await api.post("/api/tasks", { title, requires })).task.id as string;
  await mk("Update the budget spreadsheet", ["computer"]);
  const car = await mk("Take the car in for a service", ["car"]);
  await mk("Email the school about camp", ["computer"]);
  await mk("Water the herbs", []);
  const queue = await api.post("/api/queues", {
    name: "At the desk",
    config: { contexts: ["computer"], visible_limit: 2, order: ["oldest"] },
  });

  const cli = JSON.parse(await run("queue", queue.id, "--json"));
  const why = await run("why", car, "--queue", queue.id);

  const rest = await api.get(`/api/queues/${queue.id}`);
  const ids = (r: { result: { items: { task: { id: string } }[] } }) =>
    r.result.items.map((i) => i.task.id);
  expect(ids(cli)).toEqual(ids(rest));
  expect(cli.result.hidden_count).toBe(rest.result.hidden_count);
  const explained = await api.get(`/api/tasks/${car}/explain?queue=${queue.id}`);
  expect(why).toContain(explained.summary);
});

test("Sam's CLI can't see Alex's private task via show, search or changes", async () => {
  const secret = await addId("Sam birthday ring", "--private");
  const sam = tuitAs(server, await server.mintToken("sam", "cli"));

  const shown = await sam("show", secret);
  const found = await sam("search", "ring");
  const changes = JSON.parse((await sam("changes", "--json")).stdout);

  expect(shown.code).toBe(3);
  expect(shown.stderr).toMatch(/Not found/);
  expect(found.stdout).not.toContain(secret);
  expect(found.stdout).not.toContain("birthday");
  expect(changes.events.filter((e: { task?: { id: string } }) => e.task?.id === secret)).toEqual(
    [],
  );
});

test("changes resumes from the returned cursor", async () => {
  await run("add", "Book the plumber");
  const first = await run("changes");
  const cursor = /cursor: (\d+)/.exec(first)?.[1] as string;
  await run("add", "Renew car rego");

  const second = await run("changes", "--after", cursor);

  expect(first).toContain("Book the plumber");
  expect(second).toContain("Renew car rego");
  expect(second).not.toContain("Book the plumber");
});

test("now --json has the same shape as REST /api/now", async () => {
  await run("add", "Replace the smoke alarm battery");
  await run("add", "Book the plumber", "--deadline", "tomorrow");

  const cli = JSON.parse(await run("now", "--json"));

  const rest = await new Api(server.url, alexToken).get("/api/now");
  expect(Object.keys(cli).sort()).toEqual(Object.keys(rest).sort());
  expect(cli).toEqual(rest);
});

test("a task added through the CLI survives a server restart", async () => {
  const id = await addId("Replace the smoke alarm battery");

  await server.restart();

  expect(await run("show", id)).toContain("Replace the smoke alarm battery");
});

test("login saves a config that later commands use", async () => {
  const bare = tuitAs(server, null);

  await ok(bare)("login", "--url", server.url, "--token", alexToken);
  await ok(bare)("add", "Pick up the dry cleaning");

  expect(await ok(bare)("now")).toContain("Pick up the dry cleaning");
});

test("a unique id prefix is accepted in place of the full id", async () => {
  const id = await addId("Renew car rego");

  const shown = await run("show", id.slice(0, 3));

  expect(shown).toContain(`${id}  (rev 1)`);
});

test("a stale --rev is a conflict that says to re-read", async () => {
  const id = await addId("Renew car rego");
  await run("edit", id, "--brief", "edited on the phone");

  const r = await tuit("edit", id, "--brief", "agent retry", "--rev", "1");

  expect(r.code).toBe(4);
  expect(r.stderr).toMatch(/Re-read it/);
  expect(r.stderr).toContain("--rev 2");
});

test("an agent passes --claim to change the task it claimed", async () => {
  const id = await addId("Compare electricity plans", "--to", "agent:claude");
  const agent = tuitAs(server, await server.mintToken("alex", "claude"));
  const claimed = JSON.parse((await agent("claim", "--task", id, "--json")).stdout);

  const noted = await agent(
    "note",
    id,
    "Found three plans",
    "--next",
    "agent:claude",
    "--claim",
    claimed.task.claim.id,
  );
  const unclaimed = await agent("note", id, "Over to you", "--next", "me");

  expect(noted.code).toBe(0);
  expect(noted.stderr).not.toMatch(/Warning/);
  expect(unclaimed.code).toBe(0);
  expect(unclaimed.stderr).toMatch(/Warning: .*made over that claim/);
});

test("add --priority sets it as the task is made, and claim --priority takes only those", async () => {
  await addId("Bump certifi", "--to", "agent:claude");
  const alert = await addId("Node aachen is down", "--to", "agent:claude", "--priority", "p0");
  const agent = tuitAs(server, await server.mintToken("alex", "claude"));

  const claimed = JSON.parse((await agent("claim", "--priority", "P0", "--json")).stdout);
  const none = JSON.parse((await agent("claim", "--priority", "P0", "--json")).stdout);

  expect(claimed.task.id).toBe(alert);
  expect(claimed.status.priority).toBe("P0");
  expect(none.task).toBeNull();
});

test("list and search filter by area and state", async () => {
  const canonical = await addId("[warning] KubeJobFailed (lake-system)", "--area", "alerts");
  const dup = await addId("[warning] SimpleFINSyncFailed (lake-system)", "--area", "alerts");
  await addId("Buy milk", "--area", "home");
  await run("drop", dup, "--reason", "duplicate");

  const activeAlerts = await run("list", "--area", "alerts", "--state", "active");
  expect(activeAlerts).toContain(canonical);
  expect(activeAlerts).not.toContain(dup);
  expect(activeAlerts).not.toContain("Buy milk");

  const closedSearch = await run("search", "SimpleFIN", "--area", "alerts", "--state", "closed");
  expect(closedSearch).toContain(dup);
  expect(closedSearch).not.toContain(canonical);
});

test("merge folds a duplicate into the target and shows merge links", async () => {
  const canonical = await addId("[warning] KubeJobFailed (lake-system)", "--area", "alerts");
  const dup = await addId(
    "[warning] SimpleFINSyncFailed (lake-system)",
    "--area",
    "alerts",
    "--to",
    "agent:claude",
  );

  const agent = tuitAs(server, await server.mintToken("alex", "claude"));
  const claimed = JSON.parse((await agent("claim", "--task", dup, "--json")).stdout);
  const mergedOut = await ok(agent)(
    "merge",
    dup,
    canonical,
    "--note",
    "Same SimpleFIN re-auth root cause",
    "--claim",
    claimed.task.claim.id,
  );
  expect(mergedOut).toContain("Merged:");

  const canonicalShown = await run("show", canonical);
  expect(canonicalShown).toContain("merged from");
  expect(canonicalShown).toContain(dup);

  const dupShown = await run("show", dup);
  expect(dupShown).toContain("merged");
  expect(dupShown).toContain(canonical);
});

test("--brief-file and --note-file read multiline Markdown from files and stdin", async () => {
  const dir = mkdtempSync(join(tmpdir(), "tuit-brief-"));
  const briefPath = join(dir, "brief.md");
  const notePath = join(dir, "note.md");
  writeFileSync(
    briefPath,
    "**Status:** Backup failing.\n\n- Error in `locks/*.lck`\n- Metric: `longhorn_backup_*`\n",
  );
  writeFileSync(notePath, "## Findings\n\n- Checked logs\n- Confirmed data is OK\n");

  const created = JSON.parse(
    await run("add", "Fix backup contention", "--brief-file", briefPath, "--json"),
  );
  const id = created.task.id as string;
  expect(created.task.brief).toBe(
    "**Status:** Backup failing.\n\n- Error in `locks/*.lck`\n- Metric: `longhorn_backup_*`",
  );

  // Update brief via stdin (heredoc pattern) while passing inline note.
  const stdinBrief = "**Status:** Updated via stdin.\n\n- Option A\n- Option B\n";
  const noted = JSON.parse(
    await ok(tuitWithStdin(server, alexToken, stdinBrief))(
      "note",
      id,
      "Investigated options",
      "--next",
      "me",
      "--brief-file",
      "-",
      "--json",
    ),
  );
  expect(noted.task.brief).toBe("**Status:** Updated via stdin.\n\n- Option A\n- Option B");

  // Positional "-" reads note text from stdin, and --note-file reads from a file.
  await ok(tuitWithStdin(server, alexToken, "Line 1\n\n- Bullet from stdin\n"))(
    "note",
    id,
    "-",
    "--next",
    "me",
  );
  await run("handoff", id, "me", "--note-file", notePath);

  const shown = JSON.parse(await run("show", id, "--json"));
  const bodies = shown.activity.map((a: { body: string }) => a.body);
  expect(bodies).toContain("Line 1\n\n- Bullet from stdin");
  expect(bodies).toContain("## Findings\n\n- Checked logs\n- Confirmed data is OK");

  // edit and wait accept --brief-file too.
  const edited = JSON.parse(
    await ok(tuitWithStdin(server, alexToken, "**Status:** Edited via stdin.\n"))(
      "edit",
      id,
      "--brief-file",
      "-",
      "--json",
    ),
  );
  expect(edited.task.brief).toBe("**Status:** Edited via stdin.");

  const waiting = JSON.parse(
    await ok(tuitWithStdin(server, alexToken, "**Waiting:** Upstream v1.13.1 release.\n"))(
      "wait",
      id,
      "--until",
      "tomorrow",
      "--next",
      "me",
      "--brief-file",
      "-",
      "--json",
    ),
  );
  expect(waiting.task.brief).toBe("**Waiting:** Upstream v1.13.1 release.");
});

test("conflicting inline and file flags or double stdin usage fail with usage exit code", async () => {
  const id = await addId("Test flag conflicts");

  const bothBrief = await tuit("edit", id, "--brief", "inline", "--brief-file", "-");
  expect(bothBrief.code).toBe(2);
  expect(bothBrief.stderr).toMatch(/either --brief or --brief-file/);

  const bothNote = await tuit("note", id, "inline", "--note-file", "-", "--next", "me");
  expect(bothNote.code).toBe(2);
  expect(bothNote.stderr).toMatch(/either note text or --note-file/);

  const doubleStdin = await tuitWithStdin(server, alexToken, "text")(
    "handoff",
    id,
    "me",
    "--note-file",
    "-",
    "--brief-file",
    "-",
  );
  expect(doubleStdin.code).toBe(2);
  expect(doubleStdin.stderr).toMatch(/Only one option can read from stdin/);

  const missingFile = await tuit("edit", id, "--brief-file", "/nonexistent/tuit-brief.md");
  expect(missingFile.code).toBe(2);
  expect(missingFile.stderr).toMatch(/Can't read --brief-file/);
});

test("ask hands over a question with options and answer sends it back", async () => {
  const id = await addId("Restart cluster node", "--to", "agent:claude");
  const agent = tuitAs(server, await server.mintToken("alex", "claude"));

  const asked = await agent(
    "ask",
    id,
    "me",
    "Restart now or tonight?",
    "-o",
    "Restart now",
    "-o",
    "Wait until tonight",
    "--recommend",
    "Wait until tonight",
  );
  expect(asked.code).toBe(0);

  const shown = await run("show", id);
  expect(shown).toContain("Restart now or tonight?");
  expect(shown).toContain("1. Restart now");
  expect(shown).toContain("2. Wait until tonight (recommended)");
  expect(shown).toContain("returns to agent:claude");

  const answered = JSON.parse(
    await run("answer", id, "Wait until tonight", "--note", "After 10pm please", "--json"),
  );
  expect(answered.task.question).toBeNull();
  expect(answered.task.next_actor).toEqual({ kind: "agent", agent: "claude" });
  expect(answered.task.next_action).toBe("Decided: Wait until tonight");
});
