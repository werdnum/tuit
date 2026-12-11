import { afterEach, beforeEach, expect, test } from "vitest";
import { type Api, TestServer } from "../harness/server.ts";

let server: TestServer;
let alex: Api;
let sam: Api;
let claude: Api;

beforeEach(async () => {
  server = await TestServer.start();
  await server.setClock("2026-10-05T09:00:00+11:00");
  alex = await server.human("alex");
  sam = await server.human("sam");
  claude = await server.api("alex", "claude");
});

afterEach(async () => {
  await server.stop();
});

test("an agent asks a bounded question, releasing its claim, and answering sends the task back", async () => {
  const { task } = await alex.post("/api/tasks", {
    title: "Fix the kitchen tap",
    next_actor: "agent:claude",
  });
  const claimed = await claude.post("/api/claim", { task_id: task.id });
  const claimId = claimed.task.claim.id;

  const asked = await claude.post(`/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Book the 10am plumber or wait for a second quote?",
    options: [
      { label: "Book 10am", description: "$180, available tomorrow", recommended: true },
      { label: "Wait for 2nd quote", description: "Might save $30, takes 3 days" },
    ],
    brief: "Plumber A quoted $180 for tomorrow 10am.",
    claim_id: claimId,
  });

  expect(asked.task.claim).toBeNull();
  expect(asked.task.next_actor).toEqual({ kind: "user", user: "alex" });
  expect(asked.task.next_action).toBe("Book the 10am plumber or wait for a second quote?");
  expect(asked.task.question).toMatchObject({
    prompt: "Book the 10am plumber or wait for a second quote?",
    return_to: { kind: "agent", agent: "claude" },
    asked_by: { user: "alex", agent: "claude" },
    options: [
      { label: "Book 10am", description: "$180, available tomorrow", recommended: true },
      { label: "Wait for 2nd quote", description: "Might save $30, takes 3 days" },
    ],
  });

  const { cursor } = await claude.get("/api/changes?after=latest");
  const answered = await alex.post(`/api/tasks/${task.id}/answer`, {
    answer: "book 10am",
    note: "Ask them to text 15 mins before arriving",
    expected_revision: asked.task.revision,
  });

  expect(answered.task.question).toBeNull();
  expect(answered.task.next_actor).toEqual({ kind: "agent", agent: "claude" });
  expect(answered.task.next_action).toBe("Decided: Book 10am");

  const detail = await claude.get(`/api/tasks/${task.id}`);
  const last = detail.activity.at(-1);
  expect(last.kind).toBe("decision");
  expect(last.body).toContain("Q: Book the 10am plumber or wait for a second quote?");
  expect(last.body).toContain("A: Book 10am");
  expect(last.body).toContain("Ask them to text 15 mins before arriving");
  expect(last.data.question_answer).toEqual({
    prompt: "Book the 10am plumber or wait for a second quote?",
    answer: "Book 10am",
    option: "Book 10am",
    note: "Ask them to text 15 mins before arriving",
  });

  const feed = await claude.get(`/api/changes?after=${cursor}`);
  expect(feed.events.map((e: { type: string }) => e.type)).toEqual(["checkpoint", "handed_off"]);

  const reclaimed = await claude.post("/api/claim", { task_id: task.id });
  expect(reclaimed.task.id).toBe(task.id);
});

test("answering with a custom 'Other' answer records it as custom and hands back", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Pick dinner" });
  await sam.post(`/api/tasks/${task.id}/question`, {
    to: "alex",
    prompt: "Thai or pizza tonight?",
    options: ["Thai", "Pizza"],
  });

  const answered = await alex.post(`/api/tasks/${task.id}/answer`, {
    answer: "Let's cook pasta instead",
  });

  expect(answered.task.next_actor).toEqual({ kind: "user", user: "sam" });
  expect(answered.task.question).toBeNull();
  const detail = await sam.get(`/api/tasks/${task.id}`);
  expect(detail.activity.at(-1).data.question_answer).toEqual({
    prompt: "Thai or pizza tonight?",
    answer: "Let's cook pasta instead",
    custom: true,
  });
});

test("validation rejects bad options, missing question, or stale revision", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Choose ISP" });

  const tooFew = await claude.call("POST", `/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Switch?",
    options: ["Yes"],
  });
  const dupes = await claude.call("POST", `/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Switch?",
    options: ["Yes", "yes"],
  });
  const noQuestion = await alex.call("POST", `/api/tasks/${task.id}/answer`, {
    answer: "Yes",
  });
  expect([tooFew.status, dupes.status, noQuestion.status]).toEqual([400, 400, 400]);

  const asked = await claude.post(`/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Switch ISP?",
    options: ["Yes", "No"],
  });
  const stale = await alex.call("POST", `/api/tasks/${task.id}/answer`, {
    answer: "Yes",
    expected_revision: asked.task.revision - 1,
  });
  expect(stale.status).toBe(409);
});

test("private tasks enforce visibility on both recipient and return_to", async () => {
  const { task } = await alex.post("/api/tasks", {
    title: "Plan surprise gift",
    visibility: "private",
  });

  const badTo = await alex.call("POST", `/api/tasks/${task.id}/question`, {
    to: "sam",
    prompt: "Which one?",
    options: ["A", "B"],
  });
  const badReturn = await alex.call("POST", `/api/tasks/${task.id}/question`, {
    to: "alex",
    return_to: "sam",
    prompt: "Which one?",
    options: ["A", "B"],
  });
  expect([badTo.status, badReturn.status]).toEqual([400, 400]);

  const ok = await claude.post(`/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Wrap it in blue or green?",
    options: ["Blue", "Green"],
  });
  expect(ok.task.question.return_to).toEqual({ kind: "agent", agent: "claude" });

  // Making a household task private clears a question that would return to another person,
  // while keeping a question that returns to the owner's own agent.
  const { task: shared } = await alex.post("/api/tasks", { title: "Shared plan" });
  await sam.post(`/api/tasks/${shared.id}/question`, {
    to: "alex",
    prompt: "Saturday or Sunday?",
    options: ["Saturday", "Sunday"],
  });
  const privatized = await alex.patch(`/api/tasks/${shared.id}`, { visibility: "private" });
  expect(privatized.task.question).toBeNull();

  const { task: agentTask } = await alex.post("/api/tasks", { title: "Agent task" });
  await claude.post(`/api/tasks/${agentTask.id}/question`, {
    to: "me",
    prompt: "Proceed?",
    options: ["Yes", "No"],
  });
  const stillAsked = await alex.patch(`/api/tasks/${agentTask.id}`, { visibility: "private" });
  expect(stillAsked.task.question?.return_to).toEqual({ kind: "agent", agent: "claude" });
});

test("closing, waiting, manual handoff, expiry, or PATCH null clears a pending question", async () => {
  const ask = async (title: string) => {
    const { task } = await alex.post("/api/tasks", { title });
    await claude.post(`/api/tasks/${task.id}/question`, {
      to: "me",
      prompt: "Proceed?",
      options: ["Yes", "No"],
    });
    return task.id as string;
  };

  const t1 = await ask("Task 1");
  expect((await alex.post(`/api/tasks/${t1}/complete`, {})).task.question).toBeNull();

  const t2 = await ask("Task 2");
  expect(
    (await alex.post(`/api/tasks/${t2}/close`, { state: "expired", reason: "Not needed" })).task
      .question,
  ).toBeNull();

  const t3 = await ask("Task 3");
  expect(
    (
      await alex.post(`/api/tasks/${t3}/checkpoint`, {
        note: "Waiting on vendor",
        state: "waiting",
        waiting: { kind: "reply", for: "vendor" },
      })
    ).task.question,
  ).toBeNull();

  const t4 = await ask("Task 4");
  expect((await alex.post(`/api/tasks/${t4}/handoff`, { to: "sam" })).task.question).toBeNull();

  const t5 = await ask("Task 5");
  expect((await alex.patch(`/api/tasks/${t5}`, { question: null })).task.question).toBeNull();

  const t6 = await ask("Task 6");
  await alex.patch(`/api/tasks/${t6}`, { expires: "2026-10-05" });
  await server.setClock("2026-10-06T09:00:00+11:00");
  expect((await alex.get(`/api/tasks/${t6}`)).task.question).toBeNull();
});

test("search matches pending question prompts and idempotency replays safely", async () => {
  const { task } = await alex.post("/api/tasks", { title: "Garden work" });
  const key = "ask-once-1";
  const first = await claude.post(`/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Mulch with eucalyptus bark?",
    options: ["Yes", "No"],
    idempotency_key: key,
  });
  const replay = await claude.post(`/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Mulch with eucalyptus bark?",
    options: ["Yes", "No"],
    idempotency_key: key,
  });
  expect(replay.task.revision).toBe(first.task.revision);

  const found = await alex.get("/api/tasks?q=eucalyptus");
  expect(found.tasks.map((t: { id: string }) => t.id)).toContain(task.id);
});
