import pg from "pg";
import { afterEach, beforeEach, describe, expect, test } from "vitest";
import { type Api, TestServer } from "../harness/server.ts";
import { Mcp } from "../mcp/client.ts";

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

describe("external_keys", () => {
  test("create, query by external_key, patch update and delete without clobbering siblings", async () => {
    const id = await add(alex, "[warning] KubeJobFailed (lake-system)", {
      area: "alerts",
      external_keys: { "alert:KubeJobFailed,lake-system": "fp1" },
    });

    const found = await alex.get(
      "/api/tasks?state=active&area=alerts&external_key=alert:KubeJobFailed,lake-system",
    );
    expect(found.tasks.map((t: { id: string }) => t.id)).toEqual([id]);

    // Patch adds a second key without touching the first.
    await alex.patch(`/api/tasks/${id}`, {
      external_keys: { "alert:SimpleFINSyncFailed,lake-system": "fp2" },
    });
    let task = (await alex.get(`/api/tasks/${id}`)).task;
    expect(task.external_keys).toEqual({
      "alert:KubeJobFailed,lake-system": "fp1",
      "alert:SimpleFINSyncFailed,lake-system": "fp2",
    });

    // Checkpoint updates one key and removes another via null.
    await alex.post(`/api/tasks/${id}/checkpoint`, {
      note: "KubeJobFailed resolved; SimpleFINSyncFailed updated",
      external_keys: {
        "alert:KubeJobFailed,lake-system": null,
        "alert:SimpleFINSyncFailed,lake-system": "fp2,fp3",
      },
    });
    task = (await alex.get(`/api/tasks/${id}`)).task;
    expect(task.external_keys).toEqual({
      "alert:SimpleFINSyncFailed,lake-system": "fp2,fp3",
    });

    const gone = await alex.get(
      "/api/tasks?state=active&area=alerts&external_key=alert:KubeJobFailed,lake-system",
    );
    expect(gone.tasks).toEqual([]);
  });
});

describe("merge", () => {
  test("merges a duplicate into a surviving task, unioning external_keys without hijacking actor/claim/attachments", async () => {
    const agent = await server.api("alex", "k8s-agent");
    const canonical = await add(agent, "[warning] KubeJobFailed (lake-system)", {
      area: "alerts",
      next_actor: "alex",
      external_keys: { "alert:KubeJobFailed,lake-system": "fp1", shared: "keep-target" },
    });
    await agent.post(`/api/tasks/${canonical}/attachments`, {
      url: "https://omnigent.example/c/1111111111111111",
      title: "Omnigent session",
    });

    const dup = await add(agent, "[warning] SimpleFINSyncFailed (lake-system)", {
      area: "alerts",
      next_actor: "agent:k8s-agent",
      external_keys: { "alert:SimpleFINSyncFailed,lake-system": "fp2", shared: "from-source" },
    });
    const claimed = await agent.post("/api/claim", { task_id: dup });
    const claimId = claimed.task.claim.id as string;
    await agent.post(`/api/tasks/${dup}/attachments`, {
      url: "https://omnigent.example/c/2222222222222222",
      title: "Omnigent session",
      claim_id: claimId,
    });

    const { cursor } = await alex.get("/api/changes?after=latest");
    const merged = await agent.post(`/api/tasks/${dup}/merge`, {
      into: canonical,
      note: "Same Morgan Stanley SimpleFIN re-auth root cause.",
      claim_id: claimId,
    });

    expect(merged.task.id).toBe(dup);
    expect(merged.task.state).toBe("expired");
    expect(merged.task.merged_into).toBe(canonical);
    expect(merged.task.claim).toBeNull();
    expect(merged.merged_into.task.id).toBe(canonical);
    expect(merged.merged_into.task.external_keys).toEqual({
      "alert:KubeJobFailed,lake-system": "fp1",
      "alert:SimpleFINSyncFailed,lake-system": "fp2",
      shared: "keep-target",
    });

    // Target keeps its actor and its own Omnigent session attachment only.
    const targetView = await alex.get(`/api/tasks/${canonical}`);
    expect(targetView.task.next_actor).toEqual({ kind: "user", user: "alex" });
    expect(targetView.task.attachments.map((a: { url: string }) => a.url)).toEqual([
      "https://omnigent.example/c/1111111111111111",
    ]);
    expect(targetView.merged_from.map((m: { id: string }) => m.id)).toEqual([dup]);
    expect(targetView.activity.at(-1).body).toContain(dup);
    expect(targetView.activity.at(-1).body).toContain("Morgan Stanley SimpleFIN");

    const sourceView = await alex.get(`/api/tasks/${dup}`);
    expect(sourceView.merged_into_task).toMatchObject({ id: canonical });

    // No handed_off event on target (so Alex doesn't get a duplicate handoff notification).
    const feed = await alex.get(`/api/changes?after=${cursor}`);
    expect(feed.events.filter((e: { type: string }) => e.type === "handed_off")).toEqual([]);
    expect(
      feed.events.some(
        (e: { type: string; task?: { id: string }; data?: { merged_from?: string } }) =>
          e.type === "checkpoint" && e.task?.id === canonical && e.data?.merged_from === dup,
      ),
    ).toBe(true);

    // Repeating the same merge is idempotent.
    const again = await agent.post(`/api/tasks/${dup}/merge`, { into: canonical });
    expect(again.task.merged_into).toBe(canonical);

    // Re-merging an already-merged source into a different target is rejected (409).
    const other = await add(agent, "[warning] OtherAlert (lake-system)", { area: "alerts" });
    expect((await agent.call("POST", `/api/tasks/${dup}/merge`, { into: other })).status).toBe(409);
    expect((await alex.get(`/api/tasks/${dup}`)).task.merged_into).toBe(canonical);
    expect((await alex.get(`/api/tasks/${other}`)).task.external_keys).toEqual({});

    // Reopening clears merged_into.
    await alex.post(`/api/tasks/${dup}/reopen`, {});
    expect((await alex.get(`/api/tasks/${dup}`)).task.merged_into).toBeNull();
  });

  const reactivations: [string, string, (id: string, blocker: string) => Promise<unknown>][] = [
    ["reopen", "open", (id) => alex.post(`/api/tasks/${id}/reopen`, {})],
    [
      "a checkpoint to open",
      "open",
      (id) => alex.post(`/api/tasks/${id}/checkpoint`, { note: "Not a duplicate", state: "open" }),
    ],
    [
      "a checkpoint to waiting for a reply",
      "waiting",
      (id) =>
        alex.post(`/api/tasks/${id}/checkpoint`, {
          note: "Asked the vendor",
          waiting: { kind: "reply", for: "vendor" },
        }),
    ],
    [
      "a checkpoint to waiting until a date",
      "waiting",
      (id) =>
        alex.post(`/api/tasks/${id}/checkpoint`, {
          note: "Look again later",
          waiting: { kind: "until", follow_up: "2026-10-20" },
        }),
    ],
    [
      "a checkpoint to waiting on a task",
      "waiting",
      (id, blocker) =>
        alex.post(`/api/tasks/${id}/checkpoint`, {
          note: "Blocked",
          waiting: { kind: "task", task_id: blocker },
        }),
    ],
    [
      "a question",
      "open",
      (id) =>
        alex.post(`/api/tasks/${id}/question`, {
          prompt: "Is this really a duplicate?",
          options: ["Yes", "No"],
          to: "alex",
        }),
    ],
  ];

  test.each(reactivations)("%s clears the merge link", async (_how, state, reactivate) => {
    const a = await add(alex, "Task A", { external_keys: { "alert:a": "fp" } });
    const b = await add(alex, "Task B");
    const c = await add(alex, "Task C");
    await alex.post(`/api/tasks/${a}/merge`, { into: b });

    // While it is still merged, only the same target is accepted.
    expect((await alex.call("POST", `/api/tasks/${a}/merge`, { into: c })).status).toBe(409);
    const merged = await alex.get(`/api/tasks/${a}`);
    await alex.post(`/api/tasks/${a}/merge`, { into: b });
    expect((await alex.get(`/api/tasks/${a}`)).task.revision).toBe(merged.task.revision);

    await reactivate(a, c);
    const back = await alex.get(`/api/tasks/${a}`);
    expect(back.task).toMatchObject({
      state,
      merged_into: null,
      closed_at: null,
      close_reason: "",
      external_keys: { "alert:a": "fp" },
      revision: merged.task.revision + 1,
    });
    expect(back.merged_into_task).toBeNull();
    expect(back.activity.slice(0, merged.activity.length)).toEqual(merged.activity);
    expect(back.activity.at(-1).data.state).toEqual({ from: "expired", to: state });
    // The old target keeps the keys it took over, but no longer lists A.
    const oldTarget = await alex.get(`/api/tasks/${b}`);
    expect(oldTarget.merged_from).toEqual([]);
    expect(oldTarget.task.external_keys).toEqual({ "alert:a": "fp" });

    await alex.post(`/api/tasks/${a}/merge`, { into: c });
    expect((await alex.get(`/api/tasks/${a}`)).task).toMatchObject({
      state: "expired",
      merged_into: c,
    });
    expect((await alex.get(`/api/tasks/${c}`)).task.external_keys).toEqual({ "alert:a": "fp" });
  });

  test.each(["open", "waiting"])(
    "a task already left %s with a stale merge link can be merged elsewhere",
    async (state) => {
      const a = await add(alex, "Task A");
      const b = await add(alex, "Task B");
      const c = await add(alex, "Task C");
      if (state === "waiting") {
        await alex.post(`/api/tasks/${a}/checkpoint`, {
          note: "Asked the vendor",
          waiting: { kind: "reply", for: "vendor" },
        });
      }
      const db = new pg.Client({ connectionString: server.dbUrl });
      await db.connect();
      await db.query("UPDATE tasks SET merged_into = $2 WHERE id = $1", [a, b]);
      await db.end();

      expect((await alex.get(`/api/tasks/${a}`)).task.merged_into).toBeNull();
      expect((await alex.get(`/api/tasks/${b}`)).merged_from).toEqual([]);

      await alex.post(`/api/tasks/${a}/merge`, { into: c });
      expect((await alex.get(`/api/tasks/${a}`)).task.merged_into).toBe(c);
    },
  );

  test("re-points tasks waiting on the merged source to the target", async () => {
    const canonical = await add(alex, "Canonical incident");
    const dup = await add(alex, "Duplicate incident");
    const waiter = await add(alex, "Follow-up check");
    await alex.post(`/api/tasks/${waiter}/checkpoint`, {
      note: "Waiting on duplicate",
      waiting: { kind: "task", task_id: dup },
    });

    await alex.post(`/api/tasks/${dup}/merge`, { into: canonical });

    const w = (await alex.get(`/api/tasks/${waiter}`)).task;
    expect(w.state).toBe("waiting");
    expect(w.waiting.task_id).toBe(canonical);
  });

  test("enforces validation and privacy boundaries", async () => {
    const a = await add(alex, "Public task");
    const priv = await add(alex, "Private secret", { visibility: "private" });
    const householdWaiter = await add(alex, "Household waiter on public task");
    const privateWaiter = await add(alex, "Private waiter on public task", {
      visibility: "private",
    });
    await alex.post(`/api/tasks/${householdWaiter}/checkpoint`, {
      note: "Waiting on public task",
      waiting: { kind: "task", task_id: a },
    });
    await alex.post(`/api/tasks/${privateWaiter}/checkpoint`, {
      note: "Private waiting on public task",
      waiting: { kind: "task", task_id: a },
    });
    const parent = await add(alex, "Parent with part");
    await add(alex, "Open part", { parent_id: parent });
    const closed = await add(alex, "Already done");
    await alex.post(`/api/tasks/${closed}/complete`, {});

    // Self-merge refused.
    expect((await alex.call("POST", `/api/tasks/${a}/merge`, { into: a })).status).toBe(400);
    // Closed target refused.
    expect((await alex.call("POST", `/api/tasks/${a}/merge`, { into: closed })).status).toBe(400);
    // Source with open parts refused.
    expect((await alex.call("POST", `/api/tasks/${parent}/merge`, { into: a })).status).toBe(400);
    // Private source -> household target refused.
    expect((await alex.call("POST", `/api/tasks/${priv}/merge`, { into: a })).status).toBe(400);

    // Household source -> private target hides private target title from Sam and does NOT
    // re-point household waiters (even those owned by Alex) onto the private target.
    await alex.post(`/api/tasks/${a}/merge`, { into: priv });
    const seenBySam = await sam.get(`/api/tasks/${a}`);
    expect(seenBySam.merged_into_task).toBeNull();
    expect(seenBySam.task.close_reason).toBe("Merged into another task");
    expect(JSON.stringify(seenBySam)).not.toContain("Private secret");
    expect(seenBySam.task.merged_into).toBeNull();
    const samMcp = await Mcp.connect(server.url, await server.mintToken("sam", "helper"));
    try {
      for (const seen of [
        seenBySam,
        await sam.get("/api/tasks?state=all"),
        await sam.get("/api/tasks?q=Public"),
        await sam.get("/api/changes?limit=500"),
        await sam.call("POST", `/api/tasks/${a}/merge`, { into: householdWaiter }),
        await sam.call("POST", `/api/tasks/${householdWaiter}/merge`, { into: a }),
        await sam.call("PATCH", `/api/tasks/${a}`, { title: "x", expected_revision: 1 }),
        await samMcp.call("get_task", { task_id: a, include_system: true }),
        await samMcp.call("get_changes", { limit: 500 }),
      ]) {
        expect(JSON.stringify(seen)).toContain("Public task");
        expect(JSON.stringify(seen)).not.toContain(priv);
      }
    } finally {
      await samMcp.close();
    }

    // Alex still sees the link, in the task, its history and the feed, and can repeat the merge.
    const seenByAlex = await alex.get(`/api/tasks/${a}`);
    expect(seenByAlex.task.merged_into).toBe(priv);
    expect(seenByAlex.merged_into_task.title).toBe("Private secret");
    expect(seenByAlex.activity.at(-1).data.merged_into).toBe(priv);
    const alexFeed = (await alex.get("/api/changes?limit=500")).events;
    expect(alexFeed.some((e: any) => e.data.merged_into === priv)).toBe(true);
    await alex.post(`/api/tasks/${a}/merge`, { into: priv });
    expect((await alex.get(`/api/tasks/${a}`)).task.revision).toBe(seenByAlex.task.revision);

    const hhWaiterSeenBySam = await sam.get(`/api/tasks/${householdWaiter}`);
    expect(hhWaiterSeenBySam.task.state).toBe("open");
    expect(hhWaiterSeenBySam.task.waiting).toBeNull();
    expect(JSON.stringify(hhWaiterSeenBySam)).not.toContain(priv);
    expect(JSON.stringify(hhWaiterSeenBySam)).not.toContain("Private secret");

    // Alex's private waiter IS safely re-pointed to the private target.
    const privWaiter = (await alex.get(`/api/tasks/${privateWaiter}`)).task;
    expect(privWaiter.state).toBe("waiting");
    expect(privWaiter.waiting.task_id).toBe(priv);

    // Sam changing the shared task keeps the hidden link; reopening it still clears it.
    await sam.patch(`/api/tasks/${a}`, { brief: "Seen" });
    expect((await alex.get(`/api/tasks/${a}`)).task.merged_into).toBe(priv);
    await sam.post(`/api/tasks/${a}/reopen`, {});
    expect((await alex.get(`/api/tasks/${a}`)).task.merged_into).toBeNull();
  });

  test("a private task merged into a private one doesn't name it once made household", async () => {
    const dup = await add(alex, "Gift idea", { visibility: "private" });
    const priv = await add(alex, "Private secret", { visibility: "private" });
    await alex.post(`/api/tasks/${dup}/merge`, { into: priv });
    await alex.patch(`/api/tasks/${dup}`, { visibility: "household" });

    const seen = JSON.stringify(await sam.get(`/api/tasks/${dup}`));
    expect(seen).not.toContain(priv);
    expect(seen).not.toContain("Private secret");
    expect((await alex.get(`/api/tasks/${dup}`)).merged_into_task.title).toBe("Private secret");
  });
});
