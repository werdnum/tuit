import { afterEach, beforeEach, describe, expect, test } from "vitest";
import { type Api, TestServer } from "../harness/server.ts";

let server: TestServer;
let alex: Api;
let sam: Api;

beforeEach(async () => {
  server = await TestServer.start();
  await server.setClock("2026-10-05T14:00:00+11:00");
  alex = await server.human("alex");
  sam = await server.human("sam");
});

afterEach(async () => {
  await server.stop();
});

async function add(api: Api, title: string, extra: Record<string, unknown> = {}): Promise<string> {
  return (await api.post("/api/tasks", { title, ...extra })).task.id;
}

const titles = (items: any[]) => items.map((i: any) => i.task.title);
const planTitles = (now: any) => now.plan.map((p: any) => p.item.task.title);

describe("areas", () => {
  test("a #tag at either end of a capture files it in that area", async () => {
    const lead = await alex.post("/api/tasks", { title: "#Tuit fix the feed cursor" });
    const trail = await alex.post("/api/tasks", { title: "prune old backups #cluster" });
    const issue = await alex.post("/api/tasks", { title: "look at #123 before friday" });

    expect(lead.task).toMatchObject({ title: "fix the feed cursor", area: "tuit" });
    expect(trail.task).toMatchObject({ title: "prune old backups", area: "cluster" });
    expect(issue.task.title).toBe("look at #123 before friday");
    expect(issue.task.area).toBeNull();
  });

  test("an area can be set, changed and cleared, and must be one word", async () => {
    const id = await add(alex, "ring the vet", { area: "#Home" });
    expect((await alex.get(`/api/tasks/${id}`)).task.area).toBe("home");

    await alex.patch(`/api/tasks/${id}`, { area: "" });
    expect((await alex.get(`/api/tasks/${id}`)).task.area).toBeNull();

    const bad = await alex.call("PATCH", `/api/tasks/${id}`, { area: "house stuff" });
    expect(bad.status).toBe(400);
    const reserved = await alex.call("PATCH", `/api/tasks/${id}`, { area: "none" });
    expect(reserved.status).toBe(400);
  });

  test("narrowing Now to an area shows its tasks without changing the day's list", async () => {
    for (let i = 1; i <= 5; i++) await add(alex, `chore ${i}`, { area: "home" });
    await add(alex, "fix the feed cursor", { area: "tuit" });
    await add(alex, "write the area docs", { area: "tuit" });
    const all = await alex.get("/api/now");
    expect(all.areas).toEqual(["home", "tuit"]);

    const tuit = await alex.get("/api/now?area=tuit");

    expect(tuit.area).toBe("tuit");
    expect(tuit.plan).toEqual([]);
    expect(titles(tuit.also)).toEqual(["fix the feed cursor", "write the area docs"]);
    expect(planTitles(await alex.get("/api/now"))).toEqual(planTitles(all));
  });

  test("an urgent area task shows once, as urgent, not again beneath the list", async () => {
    for (let i = 1; i <= 5; i++) await add(alex, `chore ${i}`);
    await add(alex, "renew the cluster cert", { area: "cluster" });
    const id = await add(alex, "rotate the backup key", { area: "cluster" });
    await alex.get("/api/now");

    await alex.patch(`/api/tasks/${id}`, { deadline: "2026-10-06" });

    const now = await alex.get("/api/now?area=cluster");
    expect(titles(now.urgent)).toEqual(["rotate the backup key"]);
    expect(titles(now.also)).toEqual(["renew the cluster cert"]);
  });

  test("an area Sam can't see isn't offered to Sam", async () => {
    await add(alex, "birthday present", { area: "secret", visibility: "private" });
    await add(alex, "mow the lawn", { area: "home" });

    expect((await alex.get("/api/now")).areas).toEqual(["home", "secret"]);
    expect((await sam.get("/api/now")).areas).toEqual(["home"]);
  });

  test("a queue can select areas, including tasks with none, and its urgent list follows", async () => {
    await add(alex, "fix the feed cursor", { area: "tuit" });
    await add(alex, "untagged thing");
    await add(alex, "renew the cluster cert", { area: "cluster", deadline: "2026-10-06" });

    const tuit = await alex.post("/api/queues/preview", { config: { areas: ["#Tuit", "none"] } });

    expect(titles(tuit.items)).toEqual(["fix the feed cursor", "untagged thing"]);
    expect(tuit.urgent).toEqual([]);
    const untagged = await alex.get("/api/now?area=none");
    expect(
      titles([...untagged.plan.map((p: any) => p.item), ...untagged.new_items, ...untagged.also]),
    ).toEqual(["untagged thing"]);
  });
});

describe("P0", () => {
  test("P0 moves a task to the top of today's list and says why", async () => {
    for (let i = 1; i <= 6; i++) await add(alex, `chore ${i}`);
    await alex.get("/api/now");
    const id = await add(alex, "the one that matters");

    await alex.post(`/api/tasks/${id}/priority`, { priority: "P0" });

    const now = await alex.get("/api/now");
    expect(now.plan[0].item.task.title).toBe("the one that matters");
    expect(now.plan[0].item.why).toBe("P0");
    expect(now.plan[0].item.priority).toBe("P0");
    expect(titles(now.new_items)).toEqual([]);
  });

  test("P0 on a task finished today doesn't put it back on today's list", async () => {
    for (let i = 1; i <= 3; i++) await add(alex, `chore ${i}`);
    const id = await add(alex, "already sorted");
    await alex.get("/api/now");
    await alex.post(`/api/tasks/${id}/complete`);
    const before = planTitles(await alex.get("/api/now"));

    await alex.post(`/api/tasks/${id}/priority`, { priority: "P0" });

    expect(planTitles(await alex.get("/api/now"))).toEqual(before);
  });

  test("a P0 task sorts first when the next day's list is made", async () => {
    for (let i = 1; i <= 6; i++) await add(alex, `chore ${i}`);
    const id = await add(alex, "the one that matters");
    await alex.post(`/api/tasks/${id}/priority`, { priority: "P0" });

    await server.setClock("2026-10-06T09:00:00+11:00");

    expect(planTitles(await alex.get("/api/now"))[0]).toBe("the one that matters");
  });
});

describe("areas hidden by default", () => {
  const everything = (now: any) =>
    [...now.plan.map((p: any) => p.item), ...now.new_items, ...now.also].map(
      (i: any) => i.task.title,
    );

  test("a hidden area leaves Now and unnamed queues, and naming it brings its tasks back", async () => {
    await add(alex, "mow the lawn", { area: "home" });
    await add(alex, "bump openssl", { area: "security" });
    await add(alex, "bump zlib", { area: "security" });

    const set = await alex.patch("/api/areas/%23Security", { hidden_by_default: true });

    expect(set.area).toMatchObject({ area: "security", hidden_by_default: true });
    const now = await alex.get("/api/now");
    expect(everything(now)).toEqual(["mow the lawn"]);
    expect(now.areas).toEqual(["home", "security"]);
    expect(now.hidden_by_default).toEqual(["security"]);
    expect(now.hidden_areas).toEqual([
      { area: "security", count: 2, oldest_since: "2026-10-05T03:00:00.000Z" },
    ]);

    const named = await alex.get("/api/now?area=security");
    expect(everything(named)).toEqual(["bump openssl", "bump zlib"]);
    expect(named.area_hidden).toBe(true);
    expect(named.hidden_areas).toEqual([]);

    const unnamed = await alex.post("/api/queues/preview", { config: {} });
    expect(titles(unnamed.items)).toEqual(["mow the lawn"]);
    const listed = await alex.post("/api/queues/preview", { config: { areas: ["security"] } });
    expect(titles(listed.items)).toEqual(["bump openssl", "bump zlib"]);
  });

  test("a hidden task never joins the day's plan, so unhiding doesn't reshuffle it", async () => {
    await add(alex, "bump openssl", { area: "security" });
    await alex.patch("/api/areas/security", { hidden_by_default: true });
    for (let i = 1; i <= 6; i++) await add(alex, `chore ${i}`);

    expect(planTitles(await alex.get("/api/now"))).toEqual([
      "chore 1",
      "chore 2",
      "chore 3",
      "chore 4",
      "chore 5",
    ]);
    await alex.patch("/api/areas/security", { hidden_by_default: false });

    const now = await alex.get("/api/now");
    expect(planTitles(now)).toEqual(["chore 1", "chore 2", "chore 3", "chore 4", "chore 5"]);
    expect(titles(now.also)).toEqual(["bump openssl", "chore 6"]);
    expect(now.hidden_areas).toEqual([]);
  });

  test("an urgent task in a hidden area still shows as urgent", async () => {
    await add(alex, "patch the exposed host", { area: "security", deadline: "2026-10-06" });
    await add(alex, "bump zlib", { area: "security" });
    await alex.patch("/api/areas/security", { hidden_by_default: true });

    const now = await alex.get("/api/now");

    expect(titles(now.urgent)).toEqual(["patch the exposed host"]);
    expect(everything(now)).toEqual([]);
    const q = await alex.post("/api/queues/preview", { config: {} });
    expect(titles(q.urgent)).toEqual(["patch the exposed host"]);
  });

  test("an urgent hidden task still shows when it arrives after the plan, or is already on it", async () => {
    const early = await add(alex, "rotate the leaked key", { area: "security" });
    await alex.get("/api/now");
    await add(alex, "patch the exposed host", { area: "security", deadline: "2026-10-06" });
    await alex.patch(`/api/tasks/${early}`, { deadline: "2026-10-06" });
    await alex.patch("/api/areas/security", { hidden_by_default: true });

    const now = await alex.get("/api/now");

    expect(titles(now.urgent).sort()).toEqual(["patch the exposed host", "rotate the leaked key"]);
    expect(everything(now)).toEqual([]);
  });

  test("explain says the area is hidden", async () => {
    const id = await add(alex, "bump openssl", { area: "security" });
    await alex.patch("/api/areas/security", { hidden_by_default: true });

    const why = await alex.get(`/api/tasks/${id}/explain`);

    expect(why.verdict).toBe("excluded");
    expect(why.summary).toMatch(/area hidden by default/);
    expect(why.checks).toContainEqual(expect.objectContaining({ check: "area_hidden", ok: false }));
  });

  test("hiding changes nothing for agents: their queues and claims work as before", async () => {
    const agent = await server.api("alex", "claude");
    await add(alex, "bump openssl", { area: "security", next_actor: "agent:claude" });
    await alex.patch("/api/areas/security", { hidden_by_default: true });

    const inbox = await alex.post("/api/queues/preview", { config: { actor: "agent:claude" } });
    expect(titles(inbox.items)).toEqual(["bump openssl"]);
    const claimed = await agent.post("/api/claim", {});
    expect(claimed.task.title).toBe("bump openssl");
  });

  test("settings list only areas the caller can see, and need a writer", async () => {
    await add(alex, "birthday present", { area: "secret", visibility: "private" });
    await add(alex, "mow the lawn", { area: "home" });
    await alex.patch("/api/areas/secret", { hidden_by_default: true, scope: "default" });
    await alex.patch("/api/areas/security", { hidden_by_default: true, scope: "default" });
    await alex.patch("/api/areas/tuit", { hidden_by_default: true, scope: "user" });

    expect((await alex.get("/api/areas")).areas.map((a: any) => a.area)).toEqual([
      "secret",
      "security",
      "tuit",
    ]);
    // Sam sees household defaults (not private-only areas and not Alex's personal overrides).
    expect((await sam.get("/api/areas")).areas.map((a: any) => a.area)).toEqual(["security"]);
    // ?all=1 includes visible areas still at defaults, still respecting privacy.
    expect((await sam.get("/api/areas?all=1")).areas.map((a: any) => a.area)).toEqual([
      "home",
      "security",
    ]);
    expect((await alex.call("PATCH", "/api/areas/none", { hidden_by_default: true })).status).toBe(
      400,
    );
    expect(
      (await alex.call("PATCH", "/api/areas/home", { hidden_by_default: null, scope: "default" }))
        .status,
    ).toBe(400);
  });

  test("hidden by default is per user with a household default per area", async () => {
    await add(alex, "mow the lawn", { area: "home" });
    await add(alex, "upgrade k3s", { area: "cluster" });
    await add(alex, "fix feed", { area: "tuit" });

    // Make #cluster hidden by default for everyone, but shown for Alex.
    const def = await alex.patch("/api/areas/cluster", {
      hidden_by_default: true,
      scope: "default",
    });
    expect(def.area).toMatchObject({
      area: "cluster",
      hidden_by_default: true,
      default_hidden_by_default: true,
      user_hidden_by_default: null,
    });
    const alexOverride = await alex.patch("/api/areas/cluster", {
      hidden_by_default: false,
      scope: "user",
    });
    expect(alexOverride.area).toMatchObject({
      area: "cluster",
      hidden_by_default: false,
      default_hidden_by_default: true,
      user_hidden_by_default: false,
    });

    // Alex hides #tuit just for Alex; Sam hides nothing extra.
    await alex.patch("/api/areas/tuit", { hidden_by_default: true, scope: "user" });

    // Alex sees home + cluster on Now and Tasks; tuit is hidden for Alex.
    const alexNow = await alex.get("/api/now");
    expect(everything(alexNow).sort()).toEqual(["mow the lawn", "upgrade k3s"]);
    expect(alexNow.hidden_by_default).toEqual(["tuit"]);
    const alexBrowse = await alex.get("/api/browse");
    expect(alexBrowse.items.map((i: any) => i.task.title).sort()).toEqual([
      "mow the lawn",
      "upgrade k3s",
    ]);
    expect(alexBrowse.hidden_by_default).toEqual(["tuit"]);

    // Sam inherits #cluster hidden default and sees home + tuit; #cluster is still household-visible.
    const samBrowse = await sam.get("/api/browse");
    expect(samBrowse.items.map((i: any) => i.task.title).sort()).toEqual([
      "fix feed",
      "mow the lawn",
    ]);
    expect(samBrowse.hidden_by_default).toEqual(["cluster"]);
    const samWithCluster = await sam.get("/api/browse?include_area=cluster");
    expect(samWithCluster.items.map((i: any) => i.task.title).sort()).toEqual([
      "fix feed",
      "mow the lawn",
      "upgrade k3s",
    ]);

    // Clearing Alex's personal override on #cluster reverts Alex to the household default (hidden).
    const cleared = await alex.patch("/api/areas/cluster", {
      hidden_by_default: null,
      scope: "user",
    });
    expect(cleared.area).toMatchObject({
      area: "cluster",
      hidden_by_default: true,
      default_hidden_by_default: true,
      user_hidden_by_default: null,
    });
    expect((await alex.get("/api/browse")).hidden_by_default).toEqual(["cluster", "tuit"]);
  });

  test("GET /api/tasks filters by area and state, regardless of assignee or hidden area", async () => {
    await add(alex, "bump openssl", { area: "security", next_actor: "agent:claude" });
    const doneId = await add(alex, "patch curl", { area: "security" });
    await alex.post(`/api/tasks/${doneId}/complete`, {});
    await add(alex, "mow the lawn", { area: "home", next_actor: "sam" });
    await add(alex, "untagged thing");
    await alex.patch("/api/areas/security", { hidden_by_default: true });

    const secActive = await alex.get("/api/tasks?area=%23Security&state=active");
    expect(secActive.tasks.map((t: any) => t.title)).toEqual(["bump openssl"]);

    const secClosed = await alex.get("/api/tasks?area=security&state=closed");
    expect(secClosed.tasks.map((t: any) => t.title)).toEqual(["patch curl"]);

    const secAll = await alex.get("/api/tasks?area=security&state=all");
    expect(secAll.tasks.map((t: any) => t.title).sort()).toEqual(["bump openssl", "patch curl"]);

    const untagged = await alex.get("/api/tasks?area=none&state=active");
    expect(untagged.tasks.map((t: any) => t.title)).toEqual(["untagged thing"]);

    const searchClosed = await alex.get("/api/tasks?q=curl&area=security&state=closed");
    expect(searchClosed.tasks.map((t: any) => t.title)).toEqual(["patch curl"]);
    const searchActive = await alex.get("/api/tasks?q=curl&area=security&state=active");
    expect(searchActive.tasks).toEqual([]);
  });

  test("narrowed Now reports area_other_count for tasks with others, waiting or snoozed, excluding private tasks", async () => {
    await add(alex, "my cluster task", { area: "cluster" });
    await add(alex, "agent cluster task", { area: "cluster", next_actor: "agent:claude" });
    await add(alex, "sam cluster task", { area: "cluster", next_actor: "sam" });
    const snoozedId = await add(alex, "snoozed cluster task", { area: "cluster" });
    await alex.post(`/api/tasks/${snoozedId}/snooze`, { until: "tomorrow" });
    await add(alex, "secret cluster task", {
      area: "cluster",
      visibility: "private",
      next_actor: "agent:claude",
    });

    const alexNow = await alex.get("/api/now?area=cluster");
    expect(alexNow.area_other_count).toBe(4);

    // Sam sees only the household tasks: sam's own is on Sam's Now, leaving 3 household tasks.
    const samNow = await sam.get("/api/now?area=cluster");
    expect(samNow.area_other_count).toBe(3);

    // Unnarrowed Now reports 0.
    expect((await alex.get("/api/now")).area_other_count).toBe(0);
  });

  test("GET /api/browse returns assessed tasks, areas, paging, search defaults and respects privacy", async () => {
    const openId = await add(alex, "bump openssl", {
      area: "security",
      next_actor: "agent:claude",
    });
    const snoozedId = await add(alex, "renew cert", { area: "security" });
    await alex.post(`/api/tasks/${snoozedId}/snooze`, { until: "tomorrow" });
    const doneId = await add(alex, "patch curl", { area: "security" });
    await alex.post(`/api/tasks/${doneId}/complete`, {});
    const waitId = await add(alex, "plumber quote", { area: "home", next_actor: "sam" });
    await alex.post(`/api/tasks/${waitId}/checkpoint`, {
      note: "Emailed plumber",
      waiting: { kind: "reply", for: "quote" },
    });
    await add(alex, "untagged errand", { next_actor: "sam" });
    await add(alex, "secret plan", { area: "secret", visibility: "private" });
    await alex.patch("/api/areas/security", { hidden_by_default: true, scope: "default" });

    // Default browse is active across non-hidden areas; hidden-by-default areas start off.
    const active = await alex.get("/api/browse");
    expect(active.state).toBe("active");
    expect(active.total).toBe(3);
    expect(active.more_count).toBe(0);
    expect(active.areas).toEqual(["home", "secret", "security"]);
    expect(active.hidden_by_default).toEqual(["security"]);
    expect(active.selected_areas).toEqual(["home", "secret", "none"]);
    expect(active.is_default_areas).toBe(true);
    expect(active.has_no_area).toBe(true);
    const waitItem = active.items.find((i: any) => i.task.id === waitId);
    expect(waitItem.status.held).toBe("waiting");

    // Including a hidden area brings it back alongside the rest; excluding an area gives "all except X".
    const withSec = await alex.get("/api/browse?include_area=security");
    expect(withSec.total).toBe(5);
    expect(withSec.is_default_areas).toBe(false);
    const snoozedItem = withSec.items.find((i: any) => i.task.id === snoozedId);
    expect(snoozedItem.status.snoozed_until).toBeTruthy();
    const openItem = withSec.items.find((i: any) => i.task.id === openId);
    expect(openItem.status.available).toBe(true);

    const exceptHome = await alex.get("/api/browse?exclude_area=home");
    expect(exceptHome.items.map((i: any) => i.task.title).sort()).toEqual([
      "secret plan",
      "untagged errand",
    ]);
    expect(exceptHome.is_default_areas).toBe(false);

    const exceptNone = await alex.get("/api/browse?exclude_area=none");
    expect(exceptNone.items.map((i: any) => i.task.title).sort()).toEqual([
      "plumber quote",
      "secret plan",
    ]);

    const multiExplicit = await alex.get("/api/browse?area=home,security");
    expect(multiExplicit.area).toBeNull();
    expect(multiExplicit.items.map((i: any) => i.task.title).sort()).toEqual([
      "bump openssl",
      "plumber quote",
      "renew cert",
    ]);

    const emptyExplicit = await alex.get("/api/browse?area=-");
    expect(emptyExplicit.total).toBe(0);
    expect(emptyExplicit.items).toEqual([]);
    expect(emptyExplicit.selected_areas).toEqual([]);

    // Paging with limit reports total and more_count.
    const paged = await alex.get("/api/browse?include_area=security&limit=2");
    expect(paged.items).toHaveLength(2);
    expect(paged.total).toBe(5);
    expect(paged.more_count).toBe(3);

    // Area and state filtering, including No area.
    const secClosed = await alex.get("/api/browse?area=%23Security&state=closed");
    expect(secClosed.area).toBe("security");
    expect(secClosed.items.map((i: any) => i.task.title)).toEqual(["patch curl"]);
    expect(secClosed.items[0].status).toBeNull();

    const noArea = await alex.get("/api/browse?area=none&state=active");
    expect(noArea.area).toBe("none");
    expect(noArea.items.map((i: any) => i.task.title)).toEqual(["untagged errand"]);

    // Search defaults to all (including closed), respecting active areas unless explicit.
    const searchDefault = await alex.get("/api/browse?q=curl&include_area=security");
    expect(searchDefault.state).toBe("all");
    expect(searchDefault.items.map((i: any) => i.task.title)).toEqual(["patch curl"]);

    const searchActive = await alex.get("/api/browse?q=curl&state=active&include_area=security");
    expect(searchActive.state).toBe("active");
    expect(searchActive.items).toEqual([]);

    // Privacy: Sam cannot see Alex's private task or private-only area.
    const samBrowse = await sam.get("/api/browse");
    expect(samBrowse.areas).toEqual(["home", "security"]);
    expect(samBrowse.hidden_by_default).toEqual(["security"]);
    expect(samBrowse.items.map((i: any) => i.task.title)).not.toContain("secret plan");
  });
});
