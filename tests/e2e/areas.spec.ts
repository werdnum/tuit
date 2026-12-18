import { expect, nowRow, test } from "./fixtures.ts";

test("capturing with a #tag files it in an area, and the area chip narrows Now", async ({
  page,
  signIn,
  alexApi,
}) => {
  await alexApi.post("/api/tasks", { title: "mow the lawn", area: "home" });
  await signIn(page, "alex");
  const box = page.getByRole("textbox", { name: "Capture a task" });

  await box.fill("#tuit fix the feed cursor");
  await box.press("Enter");
  await expect(nowRow(page, "fix the feed cursor")).toContainText("#tuit");

  await page
    .getByRole("navigation", { name: "Areas" })
    .getByRole("link", { name: "#tuit" })
    .click();
  await expect(page).toHaveURL(/\?area=tuit$/);
  await expect(nowRow(page, "fix the feed cursor")).toBeVisible();
  await expect(nowRow(page, "mow the lawn")).toHaveCount(0);
  await page.getByRole("button", { name: "Enough for now" }).click();
  await expect(page).toHaveURL(/\?area=tuit$/);
  await page.getByRole("button", { name: "Show anyway" }).click();
  await expect(page).toHaveURL(/\?area=tuit$/);

  await page.getByRole("textbox", { name: "Capture a task" }).fill("write the area docs");
  await page.keyboard.press("Enter");
  await expect(nowRow(page, "write the area docs")).toBeVisible();
  const all = await alexApi.get("/api/tasks");
  expect(all.tasks.find((t: { title: string }) => t.title === "write the area docs").area).toBe(
    "tuit",
  );
});

test("P0 from a task's page puts it at the top of Now", async ({ page, signIn, alexApi }) => {
  for (let i = 1; i <= 4; i++) await alexApi.post("/api/tasks", { title: `chore ${i}` });
  await signIn(page, "alex");
  await nowRow(page, "chore 3").getByRole("link").click();

  await page.getByRole("button", { name: "Priority P0" }).click();
  await expect(page.getByRole("button", { name: "Priority P0" })).toHaveAttribute(
    "aria-pressed",
    "true",
  );
  await page.goto("/");

  await expect(page.locator("main li[data-task]").first()).toContainText("chore 3");
});

test("capturing while looking at tasks with no area files the task without one", async ({
  page,
  signIn,
  alexApi,
}) => {
  await signIn(page, "alex");
  await page.goto("/?area=none");

  await page.getByRole("textbox", { name: "Capture a task" }).fill("ring the vet");
  await page.keyboard.press("Enter");

  await expect(nowRow(page, "ring the vet")).toBeVisible();
  const all = await alexApi.get("/api/tasks");
  expect(all.tasks.find((t: { title: string }) => t.title === "ring the vet").area).toBeNull();
});

test("an area can be hidden by default for me, moves into More on Now, and Now still says what it holds", async ({
  page,
  signIn,
  alexApi,
}) => {
  await alexApi.post("/api/tasks", { title: "mow the lawn", area: "home" });
  await alexApi.post("/api/tasks", { title: "bump openssl", area: "security" });
  await signIn(page, "alex");
  await page.goto("/?area=security");

  await page.getByRole("button", { name: "Hide #security by default for me" }).click();
  await expect(
    page.getByRole("button", { name: "Show #security by default for me" }),
  ).toBeVisible();
  await expect(nowRow(page, "bump openssl")).toBeVisible();
  await page.goto("/");

  await expect(nowRow(page, "bump openssl")).toHaveCount(0);
  await expect(nowRow(page, "mow the lawn")).toBeVisible();
  // #security moved out of the primary chip row into the More dropdown.
  await expect(page.locator("[data-areas] .chips-scroll a", { hasText: "#security" })).toHaveCount(
    0,
  );
  await page.locator("[data-areas-more] > summary").click();
  await expect(
    page.locator("[data-areas-more] .chip-menu a", { hasText: "#security" }),
  ).toBeVisible();
  await page.getByRole("link", { name: "#security: 1 hidden, oldest 0d" }).click();
  await expect(page).toHaveURL(/\?area=security$/);
  await page.getByRole("button", { name: "Show #security by default for me" }).click();
  await expect(
    page.getByRole("button", { name: "Hide #security by default for me" }),
  ).toBeVisible();
  await page.goto("/");
  await expect(nowRow(page, "bump openssl")).toBeVisible();
  await expect(page.locator("[data-areas-more]")).toHaveCount(0);
});

test("area defaults can be set per area and overridden per user in Settings → Areas", async ({
  browser,
  signIn,
  alexApi,
}) => {
  await alexApi.post("/api/tasks", { title: "Mow the lawn", area: "home" });
  await alexApi.post("/api/tasks", { title: "Upgrade k3s", area: "cluster" });

  const alexCtx = await browser.newContext();
  const alexPage = await alexCtx.newPage();
  await signIn(alexPage, "alex");

  // Alex sets #cluster hidden by default for everyone, but shown for Alex.
  await alexPage.goto("/settings");
  await alexPage.getByRole("link", { name: "Areas" }).click();
  await expect(alexPage).toHaveURL(/\/settings\/areas$/);
  const clusterCard = alexPage.locator('[data-area-setting="cluster"]');
  const defaultHideBtn = clusterCard
    .getByRole("group", { name: "#cluster default for everyone" })
    .getByRole("button", { name: "Hide", exact: true });
  await defaultHideBtn.click();
  await expect(defaultHideBtn).toHaveAttribute("aria-pressed", "true");
  await expect(clusterCard).toContainText("Hidden for you");
  const personalShowBtn = clusterCard
    .getByRole("group", { name: "#cluster for you" })
    .getByRole("button", { name: "Show", exact: true });
  await personalShowBtn.click();
  await expect(personalShowBtn).toHaveAttribute("aria-pressed", "true");
  await expect(clusterCard).toContainText("Shown for you");

  // Alex sees #cluster in the main chip bar and task list on /tasks.
  await alexPage.goto("/tasks");
  await expect(
    alexPage.locator("[data-areas] .chips-scroll a", { hasText: "#cluster" }),
  ).toBeVisible();
  await expect(alexPage.locator("main")).toContainText("Upgrade k3s");
  await alexCtx.close();

  // Sam has #cluster hidden by default (tucked into More), yet can still toggle it on.
  const samCtx = await browser.newContext();
  const samPage = await samCtx.newPage();
  await signIn(samPage, "sam");
  await samPage.goto("/tasks");
  await expect(samPage.locator("main")).toContainText("Mow the lawn");
  await expect(samPage.locator("main")).not.toContainText("Upgrade k3s");
  await expect(
    samPage.locator("[data-areas] .chips-scroll a", { hasText: "#cluster" }),
  ).toHaveCount(0);
  await samPage.locator("[data-areas-more] > summary").click();
  await samPage.locator("[data-areas-more] .chip-menu a", { hasText: "#cluster" }).click();
  await expect(samPage.locator("main")).toContainText("Upgrade k3s");
  await samCtx.close();
});
