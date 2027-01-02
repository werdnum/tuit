import { expect, test } from "./fixtures.ts";

test("copy text puts the full task on the clipboard and stays fresh after edits", async ({
  page,
  signIn,
  alexApi,
  server,
}) => {
  await page.addInitScript(() => {
    const win = window as unknown as { __copied?: string };
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: {
        writeText: async (text: string) => {
          win.__copied = text;
        },
      },
    });
  });
  const { task } = await alexApi.post("/api/tasks", {
    title: "Renew car insurance",
    area: "home",
    brief: "Compare **NRMA** and **Allianz** quotes.\n\n- Check excess options",
    next_action: "Call Allianz for multi-policy discount",
    done_means: "Policy renewed and certificate saved",
    deadline: "2026-10-12",
  });
  await alexApi.post(`/api/tasks/${task.id}/attachments`, {
    url: "https://example.com/quote.pdf",
    title: "NRMA Quote",
  });
  await alexApi.post("/api/tasks", {
    title: "Download last year's policy",
    parent_id: task.id,
  });

  await signIn(page, "alex");
  await page.goto(`/tasks/${task.id}`);

  const copyBtn = page.getByRole("button", { name: "Copy task as plain text" });
  await expect(copyBtn).toBeVisible();
  await copyBtn.click();
  await expect(copyBtn).toHaveText("Copied");

  const copied = await page.evaluate(() => (window as unknown as { __copied?: string }).__copied);
  expect(copied).toContain("# Renew car insurance");
  expect(copied).toContain(`ID: ${task.id}`);
  expect(copied).toContain(`URL: ${server.url}/tasks/${task.id}`);
  expect(copied).toContain("Area: #home");
  expect(copied).toContain("Next: Alex — Call Allianz for multi-policy discount");
  expect(copied).toContain("Done means: Policy renewed and certificate saved");
  expect(copied).toContain("Deadline: 2026-10-12 (all day)");
  expect(copied).toContain("## Brief\n\nCompare **NRMA** and **Allianz** quotes.");
  expect(copied).toContain("## Parts\n\n- [ ] Download last year's policy");
  expect(copied).toContain("## Attachments\n\n- NRMA Quote: https://example.com/quote.pdf");
  expect(copied).toContain("## History");

  // Adding a note swaps the page in place; copying again includes the new note.
  await page.getByRole("textbox", { name: "Note" }).fill("Allianz offered 10% off");
  await page.getByRole("button", { name: "Add note" }).click();
  await expect(page.locator("[data-history]")).toContainText("Allianz offered 10% off");

  await page.getByRole("button", { name: "Copy task as plain text" }).click();
  const updated = await page.evaluate(() => (window as unknown as { __copied?: string }).__copied);
  expect(updated).toContain("Allianz offered 10% off");

  // Regular multi-paragraph selection across the rendered brief works cleanly.
  const selectedBrief = await page.evaluate(() => {
    const brief = document.querySelector("[data-brief]");
    if (!brief) return "";
    const range = document.createRange();
    range.selectNodeContents(brief);
    const sel = window.getSelection();
    sel?.removeAllRanges();
    sel?.addRange(range);
    return sel?.toString() ?? "";
  });
  expect(selectedBrief).toContain("Compare NRMA and Allianz quotes.");
  expect(selectedBrief).toContain("Check excess options");

  // Plain-text route is also linked from More and matches what was copied.
  await page.locator("summary", { hasText: "More" }).click();
  await expect(page.getByRole("link", { name: "View as plain text" })).toHaveAttribute(
    "href",
    `/tasks/${task.id}/text`,
  );
});

test("plain-text route returns the full task and enforces privacy", async ({
  page,
  signIn,
  phone,
  alexApi,
}) => {
  const { task } = await alexApi.post("/api/tasks", {
    title: "Plan surprise party",
    brief: "Keep it quiet.",
    visibility: "private",
  });

  await signIn(page, "alex");
  const res = await page.request.get(`/tasks/${task.id}/text`);
  expect(res.status()).toBe(200);
  expect(res.headers()["content-type"]).toContain("text/plain");
  const body = await res.text();
  expect(body).toContain("# Plan surprise party");
  expect(body).toContain("Visibility: private");
  expect(body).toContain("## Brief\n\nKeep it quiet.");

  const sam = await phone("sam");
  const denied = await sam.request.get(`/tasks/${task.id}/text`);
  expect(denied.status()).toBe(404);
});
