import { describe, expect, it } from "vitest";
import { formatTaskPlainText } from "../../src/domain/export.ts";
import type { ActivityEntry, Task } from "../../src/domain/types.ts";
import type { TaskStatus } from "../../src/domain/views.ts";

const users = [
  { id: "alex", name: "Alex" },
  { id: "sam", name: "Sam" },
];

function baseTask(overrides: Partial<Task> = {}): Task {
  return {
    id: "mygvj5ep",
    seq: 1,
    title: "Ring the vet about Milo",
    brief: "",
    next_action: "",
    done_means: "",
    owner: "alex",
    visibility: "household",
    next_actor: { kind: "user", user: "alex" },
    actor_since: "2026-09-29T23:01:39.147Z",
    state: "open",
    close_reason: "",
    closed_at: null,
    waiting: null,
    available_from: null,
    available_rule: null,
    target: null,
    target_rule: null,
    deadline: null,
    expires: null,
    area: null,
    parent_id: null,
    merged_into: null,
    external_keys: {},
    requires: [],
    prefers: [],
    recurrence: null,
    attachments: [],
    question: null,
    last_done_at: null,
    last_skip_at: null,
    claim: null,
    revision: 1,
    created_at: "2026-09-29T23:01:39.147Z",
    updated_at: "2026-09-29T23:01:39.147Z",
    created_by: { user: "alex", agent: null },
    ...overrides,
  };
}

function baseStatus(overrides: Partial<TaskStatus> = {}): TaskStatus {
  return {
    available: true,
    held: null,
    label: "",
    urgent: null,
    follow_up_due: false,
    claim_lapsed: false,
    routine: null,
    snoozed_until: null,
    priority: "P1",
    pinned: false,
    ...overrides,
  };
}

describe("formatTaskPlainText", () => {
  it("formats a minimal task cleanly without empty sections", () => {
    const out = formatTaskPlainText({
      task: baseTask(),
      status: baseStatus(),
      activity: [],
      users,
      zone: "Australia/Sydney",
    });

    expect(out).toBe(
      [
        "# Ring the vet about Milo",
        "",
        "ID: mygvj5ep (rev 1)",
        "State: open",
        "Next: Alex",
        "Owner: Alex",
        "Created: 2026-09-30 09:01 +10:00 by Alex",
      ].join("\n"),
    );
  });

  it("formats a full task with metadata, question, brief, parts, attachments, and history", () => {
    const partDone = baseTask({
      id: "part0001",
      title: "Find vet phone number",
      state: "done",
      closed_at: "2026-09-30T00:00:00.000Z",
    });
    const partOpen = baseTask({
      id: "part0002",
      title: "Check pet insurance cover",
      state: "open",
      next_actor: { kind: "user", user: "sam" },
      next_action: "Check policy PDF",
    });
    const activity: ActivityEntry[] = [
      {
        id: 1,
        task_id: "mygvj5ep",
        kind: "created",
        body: "",
        data: {},
        happened_at: "2026-09-29T23:01:39.147Z",
        recorded_at: "2026-09-29T23:01:39.147Z",
        author: { user: "alex", agent: null },
      },
      {
        id: 2,
        task_id: "mygvj5ep",
        kind: "note",
        body: "Called, no answer",
        data: { state: { from: "open", to: "waiting" }, waiting: { for: "vet" } },
        happened_at: "2026-09-29T23:15:00.000Z",
        recorded_at: "2026-09-29T23:15:00.000Z",
        author: { user: "alex", agent: null },
      },
      {
        id: 3,
        task_id: "mygvj5ep",
        kind: "research",
        body: "Found two nearby vets.\n\n- Clinic A: $180\n- Clinic B: $210",
        data: { handed_to: { kind: "user", user: "alex" } },
        happened_at: "2026-09-30T00:00:00.000Z",
        recorded_at: "2026-09-30T00:00:00.000Z",
        author: { user: "alex", agent: "claude" },
      },
    ];

    const out = formatTaskPlainText({
      task: baseTask({
        revision: 4,
        state: "waiting",
        area: "home",
        visibility: "private",
        next_action: "Call before 5pm",
        done_means: "Dental appointment confirmed",
        waiting: {
          kind: "reply",
          for: "vet",
          task_id: null,
          since: "2026-09-29T23:15:00.000Z",
          follow_up: { date: "2026-10-01" },
        },
        available_from: { date: "2026-09-30" },
        target: { date: "2026-10-01" },
        deadline: { at: "2026-10-02T07:00:00.000Z" },
        expires: { date: "2026-10-10" },
        requires: ["phone", "business_hours"],
        prefers: ["morning"],
        recurrence: { mode: "after_completion", every_days: 90 },
        last_done_at: "2026-07-01T00:00:00.000Z",
        claim: {
          id: "c1",
          agent: "claude",
          user: "alex",
          expires_at: "2026-09-30T02:00:00.000Z",
          side_effects: true,
        },
        external_keys: { z_key: "last", a_key: "first" },
        question: {
          prompt: "Book 10am or wait for a second quote?",
          options: [
            { label: "Book 10am", description: "$180", recommended: true },
            { label: "Wait" },
          ],
          return_to: { kind: "agent", agent: "claude" },
          asked_at: "2026-09-30T00:05:00.000Z",
          asked_by: { user: "alex", agent: "claude" },
        },
        brief: "**Milo** needs a dental.\n\n- call before 5",
        attachments: [
          {
            id: "att1",
            title: "Vet estimate",
            url: "https://drive.google.com/file/d/123",
            mime_type: "application/pdf",
            added_at: "2026-09-29T23:05:00.000Z",
            added_by: { user: "alex", agent: null },
          },
          {
            id: "att2",
            title: "https://example.com/clinic",
            url: "https://example.com/clinic",
            mime_type: "",
            added_at: "2026-09-29T23:06:00.000Z",
            added_by: { user: "alex", agent: null },
          },
        ],
        updated_at: "2026-09-30T00:05:00.000Z",
      }),
      status: baseStatus({
        available: false,
        held: "waiting",
        label: "deadline tomorrow",
        urgent: "deadline tomorrow",
        priority: "P0",
        pinned: true,
        snoozed_until: "2026-10-01T22:00:00.000Z",
        routine: { due_at: "2026-09-29T00:00:00.000Z", stale: false, label: "due yesterday" },
      }),
      activity,
      users,
      url: "https://tuit.example.com/tasks/mygvj5ep",
      parts: [partDone, partOpen],
      partOf: { id: "trip1234", title: "Prepare for trip", state: "open" },
      mergedFrom: [{ id: "old12345", title: "Call vet clinic", state: "expired" }],
      waitingOnThis: [{ id: "carr1234", title: "Buy pet carrier", state: "waiting" }],
      zone: "Australia/Sydney",
    });

    expect(out).toContain("# Ring the vet about Milo");
    expect(out).toContain("ID: mygvj5ep (rev 4)");
    expect(out).toContain("URL: https://tuit.example.com/tasks/mygvj5ep");
    expect(out).toContain("State: waiting");
    expect(out).toContain("Area: #home");
    expect(out).toContain("Visibility: private");
    expect(out).toContain("Priority: P0");
    expect(out).toContain("Status: deadline tomorrow");
    expect(out).toContain("Snoozed until: 2026-10-02 08:00 +10:00");
    expect(out).toContain("Next: Alex — Call before 5pm");
    expect(out).toContain("Owner: Alex");
    expect(out).toContain("Done means: Dental appointment confirmed");
    expect(out).toContain(
      "Waiting: for vet (since 2026-09-30 09:15 +10:00; follow up 2026-10-01 (all day))",
    );
    expect(out).toContain("Part of: Prepare for trip (trip1234)");
    expect(out).toContain("Merged from: Call vet clinic (old12345)");
    expect(out).toContain("Waiting on this: Buy pet carrier (carr1234)");
    expect(out).toContain(
      "Routine: every 90 days after completion (last done 2026-07-01 10:00 +10:00 · due yesterday)",
    );
    expect(out).toContain("Requires: phone, business_hours");
    expect(out).toContain("Prefers: morning");
    expect(out).toContain("Available from: 2026-09-30 (all day)");
    expect(out).toContain("Target: 2026-10-01 (all day)");
    expect(out).toContain("Deadline: 2026-10-02 17:00 +10:00");
    expect(out).toContain("Expires: 2026-10-10 (all day)");
    expect(out).toContain("Claim: agent:claude until 2026-09-30 12:00 +10:00 (side effects)");
    expect(out).toContain("External keys:\n- a_key: first\n- z_key: last");
    expect(out).toContain(
      "## Question\n\nBook 10am or wait for a second quote?\nReturns to: agent:claude\n\nOptions:\n- Book 10am (recommended) — $180\n- Wait",
    );
    expect(out).toContain("## Brief\n\n**Milo** needs a dental.\n\n- call before 5");
    expect(out).toContain(
      "## Parts\n\n- [x] Find vet phone number (part0001, done)\n- [ ] Check pet insurance cover (part0002, open, next: Sam — Check policy PDF)",
    );
    expect(out).toContain(
      "## Attachments\n\n- Vet estimate: https://drive.google.com/file/d/123\n- https://example.com/clinic",
    );
    expect(out).toContain("### 2026-09-30 09:01 +10:00 · Alex · created");
    expect(out).toContain(
      "### 2026-09-30 09:15 +10:00 · Alex · note (waiting for vet)\nCalled, no answer",
    );
    expect(out).toContain(
      "### 2026-09-30 10:00 +10:00 · agent:claude (for Alex) · research (handed to Alex)\nFound two nearby vets.\n\n- Clinic A: $180\n- Clinic B: $210",
    );
  });

  it("formats closed tasks, task-blocking waits, and late completions", () => {
    const out = formatTaskPlainText({
      task: baseTask({
        state: "done",
        closed_at: "2026-10-01T04:30:00.000Z",
        close_reason: "Booked for Tuesday",
        waiting: {
          kind: "task",
          for: "",
          task_id: "blk12345",
          since: "2026-09-30T00:00:00.000Z",
          follow_up: null,
        },
      }),
      status: baseStatus(),
      activity: [
        {
          id: 9,
          task_id: "mygvj5ep",
          kind: "completion",
          body: "Finished yesterday",
          data: {},
          happened_at: "2026-09-30T01:00:00.000Z",
          recorded_at: "2026-10-01T04:30:00.000Z",
          author: { user: "alex", agent: null },
        },
      ],
      users,
      waitingOnTask: { id: "blk12345", title: "Get vaccination record", state: "open" },
      mergedInto: { id: "mrg12345", title: "Annual vet visit", state: "open" },
      zone: "Australia/Sydney",
    });

    expect(out).toContain("State: done (closed 2026-10-01 14:30 +10:00 — Booked for Tuesday)");
    expect(out).not.toContain("\nNext:");
    expect(out).toContain(
      "Waiting: on Get vaccination record (blk12345) (since 2026-09-30 10:00 +10:00)",
    );
    expect(out).toContain("Merged into: Annual vet visit (mrg12345)");
    expect(out).toContain(
      "### 2026-09-30 11:00 +10:00 (recorded 2026-10-01 14:30 +10:00) · Alex · completion\nFinished yesterday",
    );
  });
});
