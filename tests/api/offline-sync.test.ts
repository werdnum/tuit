import { afterEach, beforeEach, expect, test } from "vitest";
import { type Api, TestServer } from "../harness/server.ts";

// What a phone that was offline relies on: its changes arrive late, from stale screens, and
// sometimes twice.

let server: TestServer;
let alex: Api;
let phone: Api;

beforeEach(async () => {
  server = await TestServer.start();
  await server.setClock("2026-10-05T09:00:00+11:00"); // Monday morning, Sydney
  alex = await server.human("alex");
  phone = alex;
});

afterEach(async () => {
  await server.stop();
});

/** A request made at `at` that only reached the server now. */
async function late(at: string, method: string, path: string, body: unknown) {
  const res = await fetch(`${server.url}${path}`, {
    method,
    headers: {
      authorization: `Bearer ${phone.token}`,
      "content-type": "application/json",
      "tuit-as-of": at,
    },
    body: JSON.stringify(body),
  });
  return { status: res.status, json: (await res.json()) as any };
}

test("marking a task done again from a stale screen is not a conflict", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Ring the vet" });
  const stale = { expected_revision: task.revision };
  await alex.post(`/api/tasks/${task.id}/complete`, stale);

  const again = await alex.call("POST", `/api/tasks/${task.id}/complete`, stale);

  expect(again.status).toBe(200);
  const after = await alex.get(`/api/tasks/${task.id}`);
  expect(after.task.revision).toBe(task.revision + 1);
  expect(after.activity.filter((a: { kind: string }) => a.kind === "completion")).toHaveLength(1);
});

test("a stale completion is still refused when it carries a note or the task isn't done", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Ring the vet" });
  const stale = { expected_revision: task.revision };
  await alex.patch(`/api/tasks/${task.id}`, { title: "Ring the new vet" });
  expect((await alex.call("POST", `/api/tasks/${task.id}/complete`, stale)).status).toBe(409);

  await alex.post(`/api/tasks/${task.id}/complete`);
  const noted = await alex.call("POST", `/api/tasks/${task.id}/complete`, {
    ...stale,
    note: "Booked for Friday",
  });
  expect(noted.status).toBe(409);
  expect(noted.json.current.state).toBe("done");
});

test("shelving a task twice from a stale screen is not a conflict, but undoing a completion is", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Learn the cello" });
  const stale = { state: "shelved", expected_revision: task.revision };
  await alex.post(`/api/tasks/${task.id}/close`, stale);
  expect((await alex.call("POST", `/api/tasks/${task.id}/close`, stale)).status).toBe(200);

  const other = await alex.post("/api/tasks", { title: "Buy a cello" });
  await alex.post(`/api/tasks/${other.task.id}/complete`);
  const close = await alex.call("POST", `/api/tasks/${other.task.id}/close`, {
    ...stale,
    expected_revision: other.task.revision,
  });
  expect(close.status).toBe(409);
});

test("dates in words mean what they meant when the change was made", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Pack" });
  await server.setClock("2026-10-08T09:00:00+11:00");
  const made = "2026-10-05T09:00:00+11:00";

  const edited = await late(made, "PATCH", `/api/tasks/${task.id}`, { deadline: "tomorrow" });
  expect(edited.json.task.deadline).toEqual({ date: "2026-10-06" });

  const waiting = await late(made, "POST", `/api/tasks/${task.id}/checkpoint`, {
    note: "Asked",
    state: "waiting",
    waiting: { kind: "reply", for: "Sam", follow_up: "in 1 week" },
  });
  expect(waiting.json.task.waiting.follow_up).toEqual({ date: "2026-10-12" });

  expect((await late("soon", "PATCH", `/api/tasks/${task.id}`, {})).status).toBe(400);
  // A phone with a fast clock can't push "tomorrow" out.
  const fast = await late("2026-11-01T09:00:00+11:00", "PATCH", `/api/tasks/${task.id}`, {
    deadline: "tomorrow",
  });
  expect(fast.json.task.deadline).toEqual({ date: "2026-10-09" });
});

test("a snooze that ran out before it synced doesn't fail or hide the task", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Water the ferns" });
  await server.setClock("2026-10-08T09:00:00+11:00");
  const made = "2026-10-05T09:00:00+11:00";

  const over = await late(made, "POST", `/api/tasks/${task.id}/snooze`, { until: "tomorrow" });
  expect(over.status).toBe(200);
  expect(over.json.status.snoozed_until).toBeNull();

  const running = await late(made, "POST", `/api/tasks/${task.id}/snooze`, { until: "2026-10-10" });
  expect(running.json.status.snoozed_until).toBe("2026-10-09T13:00:00.000Z");
});
