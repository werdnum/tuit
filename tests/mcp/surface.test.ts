import { afterEach, beforeEach, expect, test } from "vitest";
import { TestServer } from "../harness/server.ts";
import { Mcp } from "./client.ts";

let server: TestServer;
let claude: Mcp;

beforeEach(async () => {
  server = await TestServer.start();
  await server.setClock("2026-10-05T09:00:00+11:00");
  claude = await Mcp.connect(server.url, await server.mintToken("alex", "claude"));
});

afterEach(async () => {
  await claude.close();
  await server.stop();
});

const initialize = {
  jsonrpc: "2.0",
  id: 1,
  method: "initialize",
  params: {
    protocolVersion: "2025-06-18",
    capabilities: {},
    clientInfo: { name: "x", version: "1" },
  },
};

async function postMcp(headers: Record<string, string>): Promise<Response> {
  return fetch(`${server.url}/mcp`, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
      ...headers,
    },
    body: JSON.stringify(initialize),
  });
}

test("an unauthenticated MCP request is refused with a bearer challenge", async () => {
  const r = await postMcp({});

  expect(r.status).toBe(401);
  expect(r.headers.get("www-authenticate")).toMatch(/^Bearer /);
});

test("an unknown bearer token is refused", async () => {
  const r = await postMcp({ authorization: "Bearer tuit_not-a-real-token" });

  expect(r.status).toBe(401);
  expect(r.headers.get("www-authenticate")).toMatch(/invalid_token/);
});

test("the tool surface is small and task-oriented", async () => {
  const { tools } = await claude.client.listTools();

  expect(tools.map((t) => t.name).sort()).toEqual(
    [
      "answer_question",
      "ask_question",
      "attach_link",
      "checkpoint",
      "claim_next",
      "close_task",
      "complete_task",
      "create_task",
      "explain",
      "find_tasks",
      "get_changes",
      "get_task",
      "hand_off",
      "list_queues",
      "merge_task",
      "now",
      "set_priority",
      "preview_queue",
      "release_claim",
      "remove_attachment",
      "reopen_task",
      "run_queue",
      "save_queue",
      "set_area",
      "skip_routine",
      "snooze_task",
      "update_task",
      "wait_for_events",
    ].sort(),
  );
});

test("checkpoint declares next_actor as required", async () => {
  const { tools } = await claude.client.listTools();

  const checkpoint = tools.find((t) => t.name === "checkpoint");

  expect(checkpoint?.inputSchema.required).toEqual(
    expect.arrayContaining(["task_id", "note", "next_actor"]),
  );
});

test("a checkpoint without next_actor fails and names the missing field", async () => {
  const { task } = await claude.call("create_task", { title: "Find a pool fence repairer" });

  const r = await claude.raw("checkpoint", { task_id: task.id, note: "Found two candidates" });

  expect(r.isError).toBe(true);
  expect(JSON.stringify(r.content)).toMatch(/next_actor/);
});

test("the server instructions tell the agent who it acts for", async () => {
  const instructions = claude.client.getInstructions();

  expect(instructions).toMatch(/You are agent:claude acting for Alex/);
  expect(instructions).toContain("yourself as agent:claude to keep it");
});

test("the server instructions describe a personal caller as the person, not an agent", async () => {
  const personal = await Mcp.connect(server.url, await server.mintPersonalToken("alex"));
  const instructions = personal.client.getInstructions();
  await personal.close();

  expect(instructions).toContain('You are acting as Alex (user id "alex")');
  expect(instructions).toContain('yourself as "me" to keep it');
  expect(instructions).not.toMatch(/agent:null|yourself as agent:/);
});

test("the server instructions describe a display credential as read-only", async () => {
  const display = await Mcp.connect(server.url, await server.mintDisplayToken("alex"));
  const instructions = display.client.getInstructions();
  await display.close();

  expect(instructions).toContain("You hold a household display credential: read-only");
  expect(instructions).toContain("yourself as agent:<name> to keep it");
});

test("activity entries leave out empty data and the task's own id", async () => {
  const { task } = await claude.call("create_task", { title: "Find a pool fence repairer" });
  await claude.call("checkpoint", {
    task_id: task.id,
    note: "Found two candidates",
    next_actor: "me",
  });

  const { activity } = await claude.call("get_task", { task_id: task.id });

  const note = activity.find((a: { body?: string }) => a.body === "Found two candidates");
  expect(note).toBeDefined();
  for (const entry of activity) {
    expect(entry).not.toHaveProperty("task_id");
    expect(entry.data).not.toEqual({});
  }
});

test("brief and note fields tell agents they are Markdown and how to collapse long material", async () => {
  const { tools } = await claude.client.listTools();
  const props = (name: string) =>
    tools.find((t) => t.name === name)?.inputSchema.properties as Record<
      string,
      { description?: string }
    >;

  for (const [tool, field] of [
    ["create_task", "brief"],
    ["update_task", "brief"],
    ["checkpoint", "brief"],
    ["checkpoint", "note"],
    ["hand_off", "brief"],
    ["hand_off", "note"],
    ["ask_question", "brief"],
    ["ask_question", "note"],
    ["answer_question", "note"],
    ["complete_task", "note"],
    ["skip_routine", "note"],
    ["merge_task", "note"],
    ["merge_task", "brief"],
  ] as const) {
    const d = props(tool)[field]?.description ?? "";
    expect(d, `${tool}.${field}`).toMatch(/Markdown/);
    expect(d, `${tool}.${field}`).toMatch(/<details><summary>/);
  }
  expect(claude.client.getInstructions()).toMatch(/render as Markdown/);
});
