import { type Context, Hono } from "hono";
import { z } from "zod";
import type { App } from "../app.ts";
import { nowLimit, parseBrowseAreaFilter, parseBrowseState } from "../domain/board.ts";
import { ForbiddenError, NotFoundError, ValidationError } from "../domain/errors.ts";
import { momentStart, toMoment, ZONE } from "../domain/time.ts";
import {
  ActorInput,
  ClaimIdInput,
  ClaimInput,
  MomentInput,
  NOTE_KINDS,
  PriorityInput,
} from "../domain/types.ts";
import { statusOf } from "../domain/views.ts";
import type { AuthEnv } from "./auth.ts";

const HandoffInput = z
  .object({
    to: ActorInput,
    note: z.string().max(20_000).optional(),
    next_action: z.string().max(2000).optional(),
    brief: z.string().max(20_000).optional(),
    kind: z.enum(NOTE_KINDS).optional(),
    expected_revision: z.number().int().optional(),
    idempotency_key: z.string().max(200).optional(),
    claim_id: ClaimIdInput,
  })
  .strict();

const QueueSaveInput = z
  .object({
    name: z.string().max(200).optional(),
    visibility: z.enum(["household", "private"]).optional(),
    enabled: z.boolean().optional(),
    config: z.unknown().optional(),
    expected_revision: z.number().int().optional(),
    idempotency_key: z.string().max(200).optional(),
  })
  .strict();

/**
 * The request's JSON. No body means no options, but one that was cut off or garbled is refused:
 * reading it as empty would act on a request nobody made and drop its revision check.
 */
async function body(c: Context): Promise<unknown> {
  try {
    const text = await c.req.text();
    return text === "" ? {} : JSON.parse(text);
  } catch {
    throw new ValidationError("The request body is not valid JSON");
  }
}

const MOMENT_FIELDS = ["target", "deadline", "available_from", "expires", "at", "until"];

/** When a change that waited on an offline device was made (`Tuit-As-Of`), if it says. */
function asOf(c: Context, now: Date): Date | null {
  const header = c.req.header("tuit-as-of");
  if (!header) return null;
  const at = new Date(header);
  if (Number.isNaN(at.getTime())) throw new ValidationError(`Bad Tuit-As-Of "${header}"`);
  return at < now ? at : now;
}

/** Reads "tomorrow" as the day after the change was made, not the day after it arrived. */
function resolveMoments(input: unknown, at: Date | null): unknown {
  if (!at || typeof input !== "object" || input === null) return input;
  const out: Record<string, unknown> = { ...input };
  for (const key of MOMENT_FIELDS) {
    const v = out[key];
    if (typeof v === "string" && v) out[key] = toMoment(v, at);
  }
  const waiting = out.waiting as { follow_up?: unknown } | undefined;
  if (typeof waiting?.follow_up === "string" && waiting.follow_up) {
    out.waiting = { ...waiting, follow_up: toMoment(waiting.follow_up, at) };
  }
  return out;
}

export function restApi(app: App): Hono<AuthEnv> {
  const { tasks, board, auth, clock } = app;
  const taskBody = async (c: Context<AuthEnv>) =>
    resolveMoments(await body(c), asOf(c, clock.now()));
  const api = new Hono<AuthEnv>();
  api.use("*", auth.middleware(true));

  api.get("/me", async (c) => {
    // Integrations verify a bearer token's effective identity here before opening MCP.
    c.header("Cache-Control", "no-store");
    const p = c.get("principal");
    const users = await tasks.users();
    return c.json({
      user: users.find((u) => u.id === p.userId) ?? null,
      agent: p.agent,
      can_write: p.canWrite,
      household: users.map((u) => ({ id: u.id, name: u.name })),
      // Agents someone holds a token for, offered by name when handing off.
      agents: await auth.agentNames(),
      // Calendar dates ("deadline: 2026-10-03") are days in this zone, for clients to show.
      timezone: ZONE,
    });
  });

  api.get("/now", async (c) =>
    c.json(
      await board.now(c.get("principal"), {
        area: c.req.query("area") || null,
        limit: nowLimit(c.req.query("limit")),
      }),
    ),
  );
  api.post("/now/enough", async (c) => {
    const { on } = z.object({ on: z.boolean().default(true) }).parse(await body(c));
    await board.enoughForNow(c.get("principal"), on);
    return c.json(await board.now(c.get("principal")));
  });

  api.get("/browse", async (c) => {
    const p = c.get("principal");
    const q = c.req.query("q");
    const state = parseBrowseState(c.req.query("state"));
    const areaFilter = parseBrowseAreaFilter({
      area: c.req.queries("area"),
      include_area: c.req.queries("include_area"),
      exclude_area: c.req.queries("exclude_area"),
    });
    const limit = nowLimit(c.req.query("limit"));
    const result = await board.browse(p, { q, state, areaFilter, limit });
    return c.json({
      state: result.state,
      area: result.area,
      q: result.q,
      items: result.items.map((i) => ({
        task: i.task,
        status: i.assessment ? statusOf(i.assessment) : null,
      })),
      total: result.total,
      more_count: result.more_count,
      areas: result.areas,
      has_no_area: result.has_no_area,
      hidden_by_default: result.hidden_by_default,
      selected_areas: result.selected_areas,
      is_default_areas: result.is_default_areas,
    });
  });

  api.post("/tasks", async (c) => {
    const t = await tasks.create(c.get("principal"), await taskBody(c));
    return c.json(await board.view(c.get("principal"), t.id), 201);
  });

  api.get("/tasks", async (c) => {
    const p = c.get("principal");
    const q = c.req.query("q");
    const state = c.req.query("state");
    const area = c.req.query("area") || undefined;
    const externalKey = c.req.query("external_key") || undefined;
    const states =
      state === "active"
        ? ["open", "waiting"]
        : state === "closed"
          ? ["done", "expired", "shelved"]
          : state === "all" || !state
            ? undefined
            : state.split(",");
    const list = q
      ? await tasks.search(p, q, { states, area, externalKey })
      : await tasks.list(p, states, { area, externalKey });
    return c.json({ tasks: list });
  });

  api.get("/tasks/:id", async (c) => {
    const p = c.get("principal");
    const v = await board.view(p, c.req.param("id"));
    return c.json({
      ...v,
      waiting_on_this: await tasks.waitingOn(p, v.task.id),
      parts: await tasks.parts(p, v.task.id),
      part_of: v.task.parent_id
        ? ((await tasks.titles(p, [v.task.parent_id])).get(v.task.parent_id) ?? null)
        : null,
      merged_into_task: v.task.merged_into
        ? ((await tasks.titles(p, [v.task.merged_into])).get(v.task.merged_into) ?? null)
        : null,
      merged_from: await tasks.mergedFrom(p, v.task.id),
      activity: await tasks.activity(p, v.task.id),
    });
  });

  const mutation =
    (
      fn: (
        id: string,
        input: unknown,
        c: Context<AuthEnv>,
      ) => Promise<{ id: string; warning?: string }>,
    ) =>
    async (c: Context<AuthEnv>) => {
      const t = await fn(c.req.param("id") as string, await taskBody(c), c);
      const v = await board.view(c.get("principal"), t.id);
      return c.json(t.warning ? { ...v, warning: t.warning } : v);
    };

  api.patch(
    "/tasks/:id",
    mutation((id, input, c) => tasks.update(c.get("principal"), id, input)),
  );
  api.post(
    "/tasks/:id/checkpoint",
    mutation((id, input, c) => tasks.checkpoint(c.get("principal"), id, input)),
  );
  api.post(
    "/tasks/:id/handoff",
    mutation((id, input, c) => {
      const h = HandoffInput.parse(input);
      return tasks.checkpoint(
        c.get("principal"),
        id,
        {
          note: h.note ?? "Handed off",
          kind: h.kind,
          next_actor: h.to,
          next_action: h.next_action,
          brief: h.brief,
          state: "open",
          expected_revision: h.expected_revision,
          idempotency_key: h.idempotency_key,
          claim_id: h.claim_id,
        },
        "handoff",
      );
    }),
  );
  api.post(
    "/tasks/:id/question",
    mutation((id, input, c) => tasks.askQuestion(c.get("principal"), id, input)),
  );
  api.post(
    "/tasks/:id/answer",
    mutation((id, input, c) => tasks.answerQuestion(c.get("principal"), id, input)),
  );
  api.post(
    "/tasks/:id/complete",
    mutation((id, input, c) => tasks.complete(c.get("principal"), id, input)),
  );
  api.post(
    "/tasks/:id/skip",
    mutation((id, input, c) => tasks.skip(c.get("principal"), id, input)),
  );
  api.post(
    "/tasks/:id/close",
    mutation((id, input, c) => tasks.close(c.get("principal"), id, input)),
  );
  api.post("/tasks/:id/merge", async (c) => {
    const p = c.get("principal");
    const { source, target } = await tasks.merge(p, c.req.param("id"), await body(c));
    const sv = await board.view(p, source.id);
    const tv = await board.view(p, target.id);
    const warning = [source.warning, target.warning].filter(Boolean).join(" ") || undefined;
    return c.json({
      ...sv,
      merged_into: tv,
      ...(warning ? { warning } : {}),
    });
  });
  api.post(
    "/tasks/:id/reopen",
    mutation((id, input, c) => tasks.reopen(c.get("principal"), id, input)),
  );
  api.post(
    "/tasks/:id/release",
    mutation((id, input, c) => {
      const { claim_id } = z.object({ claim_id: z.string().optional() }).parse(input);
      return tasks.releaseClaim(c.get("principal"), id, claim_id);
    }),
  );
  api.post(
    "/tasks/:id/snooze",
    mutation(async (id, input, c) => {
      const { until } = z.object({ until: MomentInput.nullable() }).strict().parse(input);
      const made = asOf(c, clock.now());
      const wake = made && until ? toMoment(until, made) : null;
      // It ran out while the change waited to sync, so there is nothing left to snooze.
      const over = made && wake && momentStart(wake) > made && momentStart(wake) <= clock.now();
      await tasks.snooze(c.get("principal"), id, over ? null : until);
      return { id };
    }),
  );
  api.post(
    "/tasks/:id/priority",
    mutation(async (id, input, c) => {
      const { priority } = z.object({ priority: PriorityInput }).strict().parse(input);
      await board.setPriority(c.get("principal"), id, priority);
      return { id };
    }),
  );
  // The iOS app still pins: pinning sets P0, unpinning a P0 task sets P1.
  api.post(
    "/tasks/:id/pin",
    mutation(async (id, input, c) => {
      const { pinned } = z.object({ pinned: z.boolean() }).strict().parse(input);
      await board.pin(c.get("principal"), id, pinned);
      return { id };
    }),
  );
  api.post(
    "/tasks/:id/attachments",
    mutation((id, input, c) => tasks.attach(c.get("principal"), id, input)),
  );
  api.delete("/tasks/:id/attachments/:attachmentId", async (c) => {
    const p = c.get("principal");
    const input = (await body(c)) as Record<string, unknown>;
    const t = await tasks.detach(p, c.req.param("id"), {
      ...input,
      attachment_id: c.req.param("attachmentId"),
    });
    const v = await board.view(p, t.id);
    return c.json(t.warning ? { ...v, warning: t.warning } : v);
  });
  api.get("/tasks/:id/explain", async (c) =>
    c.json(
      await board.explain(c.get("principal"), c.req.param("id"), c.req.query("queue") || undefined),
    ),
  );
  api.get("/tasks/:id/membership", async (c) =>
    c.json({ membership: await board.membership(c.get("principal"), c.req.param("id")) }),
  );

  api.post("/claim", async (c) => {
    const p = c.get("principal");
    const t = await tasks.claim(p, ClaimInput.parse(await body(c)));
    return c.json(t ? await board.view(p, t.id) : { task: null });
  });

  api.get("/areas", async (c) =>
    c.json({
      areas: await board.areaSettings(c.get("principal"), {
        includeAll: c.req.query("all") === "1",
      }),
    }),
  );
  api.patch("/areas/:area", async (c) => {
    const input = z
      .object({
        hidden_by_default: z.boolean().nullable(),
        scope: z.enum(["user", "default"]).optional(),
        idempotency_key: z.string().max(200).optional(),
      })
      .strict()
      .parse(await body(c));
    return c.json({ area: await board.setArea(c.get("principal"), c.req.param("area"), input) });
  });

  api.get("/queues", async (c) => c.json({ queues: await board.listQueues(c.get("principal")) }));
  api.post("/queues", async (c) => {
    const input = QueueSaveInput.parse(await body(c));
    return c.json(await board.saveQueue(c.get("principal"), input), 201);
  });
  api.post("/queues/preview", async (c) => {
    const { config } = z.object({ config: z.unknown() }).parse(await body(c));
    return c.json(await board.previewQueue(c.get("principal"), config));
  });
  api.get("/queues/:id", async (c) =>
    c.json(await board.runQueue(c.get("principal"), c.req.param("id"))),
  );
  api.patch("/queues/:id", async (c) => {
    const input = QueueSaveInput.parse(await body(c));
    return c.json(await board.saveQueue(c.get("principal"), { ...input, id: c.req.param("id") }));
  });

  api.get("/changes", async (c) => {
    const limit = Number(c.req.query("limit") ?? 100);
    return c.json(await board.changes(c.get("principal"), c.req.query("after"), limit));
  });

  api.get("/export", async (c) => {
    const p = c.get("principal");
    const all = await tasks.list(p);
    const withActivity = [];
    for (const t of all) withActivity.push({ task: t, activity: await tasks.activity(p, t.id) });
    return c.json({
      exported_at: app.clock.now().toISOString(),
      tasks: withActivity,
      queues: await board.listQueues(p),
    });
  });

  // Token management is for signed-in humans only: a token can't mint more tokens.
  api.get("/tokens", async (c) => {
    if (!c.get("viaSession")) throw new ForbiddenError("Manage tokens from the web app");
    return c.json({ tokens: await auth.listTokens(c.get("principal").userId as string) });
  });
  api.post("/tokens", async (c) => {
    if (!c.get("viaSession")) throw new ForbiddenError("Manage tokens from the web app");
    const input = z
      .object({
        kind: z.enum(["agent", "personal", "display"]).default("agent"),
        agent: z.string().optional(),
        scope: z.enum(["read", "write"]).default("write"),
        label: z.string().max(200).optional(),
      })
      .parse(await body(c));
    const userId = c.get("principal").userId as string;
    if (input.kind === "agent" && !input.agent) throw new ValidationError("agent is required");
    const issued = await auth.issueToken({
      issuedBy: userId,
      userId: input.kind === "display" ? null : userId,
      ...input,
    });
    return c.json(issued, 201);
  });
  api.delete("/tokens/:id", async (c) => {
    if (!c.get("viaSession")) throw new ForbiddenError("Manage tokens from the web app");
    await auth.revokeToken(c.get("principal").userId as string, c.req.param("id"));
    return c.json({ ok: true });
  });

  // Notifications are the person's own (personal tokens, the iPhone app, the web session);
  // agents can neither read nor change them.
  const { notifier } = app;
  const publicDevice = (d: Awaited<ReturnType<typeof notifier.devices>>[number]) => ({
    id: d.id,
    kind: d.kind,
    label: d.label,
    created_at: d.created_at,
    last_sent_at: d.last_sent_at,
    last_error: d.last_error,
    ...(d.kind === "apns" ? { token: d.address, environment: d.environment } : {}),
  });
  api.get("/notifications", async (c) => {
    const p = c.get("principal");
    const [settings, devices, recent] = await Promise.all([
      notifier.settings(p),
      notifier.devices(p),
      notifier.recent(p),
    ]);
    return c.json({
      ...settings,
      devices: devices.map(publicDevice),
      recent,
      web_push_key: await notifier.webPushKey(),
      apns: notifier.apns !== null,
    });
  });
  api.put("/notifications/settings", async (c) =>
    c.json(await notifier.saveSettings(c.get("principal"), await body(c))),
  );
  api.post("/notifications/devices", async (c) =>
    c.json(publicDevice(await notifier.addDevice(c.get("principal"), await body(c))), 201),
  );
  // Idempotent, so a device withdrawing itself can't be stuck on one that's already gone.
  api.delete("/notifications/devices/:id", async (c) => {
    await notifier.removeDevice(c.get("principal"), c.req.param("id")).catch((err) => {
      if (!(err instanceof NotFoundError)) throw err;
    });
    return c.json({ ok: true });
  });
  api.post("/notifications/test", async (c) => c.json(await notifier.test(c.get("principal"))));

  return api;
}
