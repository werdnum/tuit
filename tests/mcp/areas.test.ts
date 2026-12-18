import { afterEach, beforeEach, expect, test } from "vitest";
import { type Api, TestServer } from "../harness/server.ts";
import { Mcp } from "./client.ts";

let server: TestServer;
let alex: Api;
let claude: Mcp;

beforeEach(async () => {
  server = await TestServer.start();
  await server.setClock("2026-10-05T09:00:00+11:00");
  alex = await server.human("alex");
  claude = await Mcp.connect(server.url, await server.mintToken("alex", "claude"));
});

afterEach(async () => {
  await claude.close();
  await server.stop();
});

test("an agent files, finds and narrows Now by area", async () => {
  await claude.call("create_task", { title: "fix the feed cursor #tuit" });
  await claude.call("create_task", { title: "prune old backups", area: "cluster" });
  await claude.call("create_task", { title: "ring the vet" });

  const found = await claude.call("find_tasks", { area: "tuit" });
  const untagged = await claude.call("find_tasks", { area: "none" });
  const now = await claude.call("now", { area: "cluster" });

  expect(found.tasks.map((t: any) => t.title)).toEqual(["fix the feed cursor"]);
  const searched = await claude.call("find_tasks", { text: "the", area: "tuit", limit: 1 });
  expect(searched.tasks.map((t: any) => t.title)).toEqual(["fix the feed cursor"]);
  expect(untagged.tasks.map((t: any) => t.title)).toEqual(["ring the vet"]);
  expect(now.areas).toEqual(["cluster", "tuit"]);
  expect(
    [...now.plan.map((p: any) => p.item), ...now.new_items, ...now.also].map(
      (i: any) => i.task.title,
    ),
  ).toEqual(["prune old backups"]);
});

test("find_tasks lists compact rows, and full records on request", async () => {
  await claude.call("create_task", {
    title: "renew the passports",
    brief: "Forms are in the blue folder",
    next_action: "Book a photo",
  });

  const compact = await claude.call("find_tasks", { text: "passports" });
  const full = await claude.call("find_tasks", { text: "passports", detail: true });

  expect(compact.tasks).toEqual([
    expect.objectContaining({ title: "renew the passports", next_action: "Book a photo" }),
  ]);
  expect(compact.tasks[0].id).toEqual(full.tasks[0].id);
  expect(compact.tasks[0]).not.toHaveProperty("brief");
  expect(full.tasks[0].brief).toBe("Forms are in the blue folder");
});

test("an agent sets P0 on what the person says matters, and it tops their list", async () => {
  for (let i = 1; i <= 6; i++) await alex.post("/api/tasks", { title: `chore ${i}` });
  await alex.get("/api/now");
  const late = (await alex.post("/api/tasks", { title: "the one that matters" })).task.id;

  const set = await claude.call("set_priority", { task_id: late, priority: "P0" });

  expect(set.status.priority).toBe("P0");
  expect((await alex.get("/api/now")).plan[0].item.task.title).toBe("the one that matters");
});

test("an agent hides an area on request, and Now counts what it holds", async () => {
  await claude.call("create_task", { title: "bump openssl", area: "security" });
  await claude.call("create_task", { title: "ring the vet" });

  const set = await claude.call("set_area", { area: "security", hidden_by_default: true });
  const now = await claude.call("now", {});

  expect(set.area).toMatchObject({
    area: "security",
    hidden_by_default: true,
    default_hidden_by_default: false,
    user_hidden_by_default: true,
    updated_by: { user: "alex", agent: "claude" },
  });
  expect(now.hidden_by_default).toEqual(["security"]);
  expect(now.hidden_areas).toMatchObject([{ area: "security", count: 1 }]);
  expect(
    [...now.plan.map((p: any) => p.item), ...now.new_items, ...now.also].map(
      (i: any) => i.task.title,
    ),
  ).toEqual(["ring the vet"]);

  // Household default + personal override + clearing override via MCP.
  const def = await claude.call("set_area", {
    area: "security",
    hidden_by_default: true,
    scope: "default",
  });
  expect(def.area).toMatchObject({
    default_hidden_by_default: true,
    user_hidden_by_default: true,
    hidden_by_default: true,
  });
  const showForAlex = await claude.call("set_area", {
    area: "security",
    hidden_by_default: false,
    scope: "user",
  });
  expect(showForAlex.area).toMatchObject({
    default_hidden_by_default: true,
    user_hidden_by_default: false,
    hidden_by_default: false,
  });
  const reset = await claude.call("set_area", {
    area: "security",
    hidden_by_default: null,
    scope: "user",
  });
  expect(reset.area).toMatchObject({
    default_hidden_by_default: true,
    user_hidden_by_default: null,
    hidden_by_default: true,
  });
});
