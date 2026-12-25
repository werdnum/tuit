import { once } from "node:events";
import { connect } from "node:net";
import { afterEach, beforeEach, describe, expect, test } from "vitest";
import { type Api, TestServer } from "../harness/server.ts";

let server: TestServer;
let alex: Api;

beforeEach(async () => {
  server = await TestServer.start();
  alex = await server.api("alex", "cli");
});

afterEach(async () => {
  await server.stop();
});

/** Sends the body exactly as given, or no body at all. */
async function raw(method: string, path: string, body?: string) {
  const res = await fetch(`${server.url}${path}`, {
    method,
    headers: { authorization: `Bearer ${alex.token}`, "content-type": "application/json" },
    body,
  });
  return { status: res.status, json: await res.json() };
}

describe("completing a task", () => {
  test("a truncated body is refused and changes nothing, and the retry completes it once", async () => {
    const { task } = await alex.post("/api/tasks", { title: "Pay the water bill" });
    const before = await alex.get(`/api/tasks/${task.id}`);
    const sent = JSON.stringify({
      idempotency_key: "phone-1",
      expected_revision: task.revision,
      note: "Paid by card",
    });

    const r = await raw("POST", `/api/tasks/${task.id}/complete`, sent.slice(0, -10));

    expect(r).toMatchObject({ status: 400, json: { error: "invalid" } });
    expect(r.json.message).toMatch(/JSON/);
    expect(await alex.get(`/api/tasks/${task.id}`)).toEqual(before);

    expect((await raw("POST", `/api/tasks/${task.id}/complete`, sent)).status).toBe(200);
    expect((await raw("POST", `/api/tasks/${task.id}/complete`, sent)).status).toBe(200);
    const after = await alex.get(`/api/tasks/${task.id}`);
    expect(after.task).toMatchObject({ state: "done", revision: task.revision + 1 });
    expect(after.activity).toHaveLength(before.activity.length + 1);
  });

  test("a connection that drops partway through the body changes nothing", async () => {
    const { task } = await alex.post("/api/tasks", { title: "Pay the water bill" });
    const before = await alex.get(`/api/tasks/${task.id}`);
    const { hostname, port } = new URL(server.url);
    const socket = connect(Number(port), hostname);
    socket.on("error", () => {});
    await once(socket, "connect");

    socket.end(
      `POST /api/tasks/${task.id}/complete HTTP/1.1\r\nHost: ${hostname}\r\n` +
        `Authorization: Bearer ${alex.token}\r\nContent-Type: application/json\r\n` +
        `Content-Length: 100\r\n\r\n{"expected_revision":`,
    );
    socket.resume();
    await once(socket, "close");

    expect(await alex.get(`/api/tasks/${task.id}`)).toEqual(before);
  });

  test("no body at all completes it", async () => {
    const { task } = await alex.post("/api/tasks", { title: "Pay the water bill" });

    const r = await raw("POST", `/api/tasks/${task.id}/complete`);

    expect(r).toMatchObject({ status: 200, json: { task: { state: "done" } } });
  });

  test("a stale revision is still refused", async () => {
    const { task } = await alex.post("/api/tasks", { title: "Pay the water bill" });
    await alex.patch(`/api/tasks/${task.id}`, { brief: "Due Friday" });

    const r = await alex.call("POST", `/api/tasks/${task.id}/complete`, {
      expected_revision: task.revision,
    });

    expect(r).toMatchObject({ status: 409, json: { current: { state: "open" } } });
  });
});

test("every endpoint that reads a body refuses a truncated one", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Pay the water bill" });
  const { task: withLink } = await alex.post(`/api/tasks/${task.id}/attachments`, {
    url: "https://example.com/bill.pdf",
  });
  const before = await alex.get(`/api/tasks/${task.id}`);
  const t = `/api/tasks/${task.id}`;

  for (const [method, path] of [
    ["POST", "/api/tasks"],
    ["PATCH", t],
    ["POST", `${t}/checkpoint`],
    ["POST", `${t}/handoff`],
    ["POST", `${t}/question`],
    ["POST", `${t}/answer`],
    ["POST", `${t}/complete`],
    ["POST", `${t}/skip`],
    ["POST", `${t}/close`],
    ["POST", `${t}/merge`],
    ["POST", `${t}/reopen`],
    ["POST", `${t}/release`],
    ["POST", `${t}/snooze`],
    ["POST", `${t}/priority`],
    ["POST", `${t}/pin`],
    ["POST", `${t}/attachments`],
    ["DELETE", `${t}/attachments/${withLink.attachments[0].id}`],
    ["POST", "/api/now/enough"],
    ["POST", "/api/claim"],
    ["PATCH", "/api/areas/home"],
    ["POST", "/api/queues"],
    ["POST", "/api/queues/preview"],
    ["PATCH", "/api/queues/none"],
    ["PUT", "/api/notifications/settings"],
    ["POST", "/api/notifications/devices"],
  ] as const) {
    const r = await raw(method, path, '{"idempotency_key":"k');
    expect(r, `${method} ${path}`).toMatchObject({
      status: 400,
      json: { message: expect.stringMatching(/not valid JSON/) },
    });
  }

  expect(await alex.get(t)).toEqual(before);
  expect((await alex.get("/api/tasks")).tasks).toHaveLength(1);
});

test.each([
  { date: "2026-02-30" },
  { date: "2027-02-29" },
  { at: "2026-02-30T09:00:00+11:00" },
  "2026-02-30",
])("%j is refused as a date and changes nothing", async (deadline) => {
  const { task } = await alex.post("/api/tasks", { title: "Renew the rego" });

  const r = await alex.call("PATCH", `/api/tasks/${task.id}`, { deadline });

  expect(r).toMatchObject({ status: 400, json: { error: "invalid" } });
  expect((await alex.get(`/api/tasks/${task.id}`)).task).toEqual(task);
});

test.each([
  [{ date: "2028-02-29" }, { date: "2028-02-29" }],
  ["2028-02-29", { date: "2028-02-29" }],
  [{ at: "2028-02-29T09:00:00+11:00" }, { at: "2028-02-28T22:00:00.000Z" }],
])("the leap day %j is kept", async (deadline, stored) => {
  const { task } = await alex.post("/api/tasks", { title: "Leap day party", deadline });

  expect(task.deadline).toEqual(stored);
});
