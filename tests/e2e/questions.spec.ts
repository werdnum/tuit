import { expect, nowRow, test } from "./fixtures.ts";

test("answering a question inline on Now records the decision and sends the task back", async ({
  page,
  signIn,
  server,
}) => {
  const claude = await server.api("alex", "claude");
  const { task } = await claude.post("/api/tasks", {
    title: "Book the plumber",
    next_actor: "agent:claude",
  });
  await claude.post(`/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Book 10am tomorrow or wait for a second quote?",
    options: [
      { label: "Book 10am", description: "$180", recommended: true },
      { label: "Wait for 2nd quote" },
    ],
  });

  await signIn(page, "alex");

  const row = nowRow(page, "Book the plumber");
  await expect(row).toContainText("Book 10am tomorrow or wait for a second quote?");
  await row.getByRole("button", { name: "Book 10am" }).click();

  await expect(page.locator(".flash")).toContainText('Answered "Book 10am" · sent to agent:claude');
  await expect(nowRow(page, "Book the plumber")).toHaveCount(0);

  const detail = await claude.get(`/api/tasks/${task.id}`);
  expect(detail.task.next_actor).toEqual({ kind: "agent", agent: "claude" });
  expect(detail.task.question).toBeNull();
  expect(detail.activity.at(-1).kind).toBe("decision");
});

test("answering from task detail supports recommended options and custom answers with a note", async ({
  page,
  signIn,
  server,
}) => {
  const claude = await server.api("alex", "claude");
  const { task } = await claude.post("/api/tasks", {
    title: "Renew domain",
    next_actor: "agent:claude",
  });
  await claude.post(`/api/tasks/${task.id}/question`, {
    to: "me",
    prompt: "Renew for 1 year or 5 years?",
    options: [
      { label: "1 year", description: "$18" },
      { label: "5 years", description: "$75, saves $15", recommended: true },
    ],
  });

  await signIn(page, "alex");
  await page.goto(`/tasks/${task.id}`);

  const card = page.locator("[data-question]");
  await expect(card).toContainText("Renew for 1 year or 5 years?");
  await expect(card).toContainText("Recommended");
  await expect(card).toContainText("$75, saves $15");
  await expect(card).toContainText("Sends back to agent:claude");

  await card.getByText("Other answer or add a note…").click();
  await card.getByLabel("Answer").fill("2 years");
  await card.getByLabel("Note (optional)").fill("Keep renewal aligned with hosting");
  await card.getByRole("button", { name: "Send answer" }).click();

  await expect(page.locator("[data-question]")).toHaveCount(0);
  await expect(page.locator("[data-next]")).toContainText("agent:claude");
  await expect(page.locator("[data-history]")).toContainText("Answered · Handed to agent:claude");
  await expect(page.locator("[data-history]")).toContainText("A: 2 years");
  await expect(page.locator("[data-history]")).toContainText("Keep renewal aligned with hosting");
});

test("a person can ask another household member a question and get the task back on answer", async ({
  phone,
  alexApi,
}) => {
  const { task } = await alexApi.post("/api/tasks", { title: "Weekend dinner" });
  const alexPage = await phone("alex");
  const samPage = await phone("sam");

  await alexPage.goto(`/tasks/${task.id}`);
  await alexPage.getByText("Ask a question").click();
  const sheet = alexPage.locator("details.action-row", { hasText: "Ask a question" });
  await sheet.getByRole("combobox", { name: "Ask" }).selectOption("sam");
  await sheet.getByLabel("Question").fill("Thai or pizza?");
  await sheet.getByLabel("Options (one per line, 2–6)").fill("Thai\nPizza");
  await sheet.getByRole("button", { name: "Ask and hand off" }).click();
  await expect(alexPage.locator(".flash")).toContainText("Asked Sam");

  await samPage.reload();
  const row = nowRow(samPage, "Weekend dinner");
  await expect(row).toContainText("Thai or pizza?");
  await row.getByRole("button", { name: "Pizza" }).click();
  await expect(samPage.locator(".flash")).toContainText('Answered "Pizza" · sent to Alex');

  await alexPage.goto(`/tasks/${task.id}`);
  await expect(alexPage.locator("[data-next]")).toContainText("you");
  await expect(alexPage.locator("[data-next]")).toContainText("Decided: Pizza");
});
