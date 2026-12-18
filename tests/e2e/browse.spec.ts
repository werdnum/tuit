import { expect, nowRow, rows, test } from "./fixtures.ts";

test("Tasks tab toggles areas on/off, tucks hidden-by-default areas into More, and supports state and search filters", async ({
  page,
  signIn,
  alexApi,
}) => {
  await alexApi.post("/api/tasks", { title: "Review PR", area: "tuit" });
  await alexApi.post("/api/tasks", {
    title: "Bump openssl",
    area: "security",
    next_actor: "agent:claude",
  });
  await alexApi.post("/api/tasks", {
    title: "Choose hallway paint",
    area: "home",
    next_actor: "sam",
  });
  const wait = (await alexApi.post("/api/tasks", { title: "Plumber quote", area: "home" })).task;
  await alexApi.post(`/api/tasks/${wait.id}/checkpoint`, {
    note: "Emailed plumber",
    next_actor: "me",
    waiting: { kind: "reply", for: "quote", follow_up: "+5d" },
  });
  const done = (await alexApi.post("/api/tasks", { title: "Patch curl", area: "security" })).task;
  await alexApi.post(`/api/tasks/${done.id}/complete`, {});
  await alexApi.post("/api/tasks", { title: "Untagged errand", next_actor: "sam" });
  await alexApi.patch("/api/areas/security", { hidden_by_default: true });

  await signIn(page, "alex");
  await page.getByRole("navigation", { name: "Main" }).getByRole("link", { name: "Tasks" }).click();
  await expect(page).toHaveURL(/\/tasks$/);

  // Default Tasks excludes hidden-by-default #security (4 non-hidden active tasks).
  const taskRows = rows(page, "Tasks");
  await expect(taskRows).toHaveCount(4);
  await expect(taskRows.filter({ hasText: "Bump openssl" })).toHaveCount(0);
  await expect(taskRows.filter({ hasText: "Choose hallway paint" })).toContainText("next: Sam");
  await expect(taskRows.filter({ hasText: "Plumber quote" })).toContainText("waiting");
  await expect(taskRows.filter({ hasText: "Patch curl" })).toHaveCount(0);

  // Toggle #home OFF -> shows "all except #home" (Review PR + Untagged errand).
  const homeChip = page.locator("[data-areas] .chips-scroll a", { hasText: "#home" });
  await expect(homeChip).toHaveAttribute("aria-pressed", "true");
  await homeChip.click();
  await expect(page).toHaveURL(/\/tasks\?exclude_area=home$/);
  await expect(page.locator("[data-areas] .chips-scroll a", { hasText: "#home" })).toHaveAttribute(
    "aria-pressed",
    "false",
  );
  await expect(rows(page, "Tasks")).toHaveCount(2);
  await expect(rows(page, "Tasks").filter({ hasText: "Review PR" })).toBeVisible();
  await expect(rows(page, "Tasks").filter({ hasText: "Untagged errand" })).toBeVisible();
  await expect(rows(page, "Tasks").filter({ hasText: "Choose hallway paint" })).toHaveCount(0);

  // Also toggle hidden #security ON from the More dropdown -> shows tuit + no area + security.
  await page.locator("[data-areas-more] > summary").click();
  await page.locator("[data-areas-more] .chip-menu a", { hasText: "#security" }).click();
  await expect(page).toHaveURL(/include_area=security/);
  await expect(page).toHaveURL(/exclude_area=home/);
  await expect(page.locator("[data-areas-more] > summary")).toContainText("More (1)");
  await expect(rows(page, "Tasks")).toHaveCount(3);
  await expect(rows(page, "Tasks").filter({ hasText: "Bump openssl" })).toContainText(
    "next: agent:claude",
  );

  // Reset restores defaults.
  await page.locator("[data-areas-reset]").click();
  await expect(page).toHaveURL(/\/tasks$/);
  await expect(rows(page, "Tasks")).toHaveCount(4);

  // Direct single-area link (?area=security) selects only #security, even though it is hidden by default.
  await page.goto("/tasks?area=security");
  await expect(rows(page, "Tasks")).toHaveCount(1);
  await expect(rows(page, "Tasks").filter({ hasText: "Bump openssl" })).toBeVisible();

  // Switch state to Closed while staying in #security -> shows completed task.
  await page
    .getByRole("navigation", { name: "State" })
    .getByRole("link", { name: "Closed" })
    .click();
  await expect(rows(page, "Tasks")).toHaveCount(1);
  await expect(rows(page, "Tasks").filter({ hasText: "Patch curl" })).toBeVisible();

  // Switch to All in #security -> shows both active and closed.
  await page.getByRole("navigation", { name: "State" }).getByRole("link", { name: "All" }).click();
  await expect(rows(page, "Tasks")).toHaveCount(2);

  // Explicitly selected Active state persists across area toggles and search.
  await page
    .getByRole("navigation", { name: "State" })
    .getByRole("link", { name: "Active" })
    .click();
  await expect(page).toHaveURL(/state=active/);
  await page.getByRole("searchbox", { name: "Search" }).fill("curl");
  await page.getByRole("button", { name: "Search" }).click();
  await expect(page.locator("main")).toContainText('Nothing matches "curl"');

  // Fresh /tasks search without an explicit state includes closed tasks too.
  await page.goto("/tasks?area=home");
  await page.getByRole("searchbox", { name: "Search" }).fill("paint");
  await page.getByRole("button", { name: "Search" }).click();
  await expect(rows(page, "Results")).toHaveCount(1);
  await expect(rows(page, "Results").filter({ hasText: "Choose hallway paint" })).toBeVisible();
});

test("clicking an area chip on Now links straight to all tasks in that area, including when none are mine", async ({
  page,
  signIn,
  alexApi,
}) => {
  const mine = (await alexApi.post("/api/tasks", { title: "My security review", area: "security" }))
    .task;
  await alexApi.post("/api/tasks", {
    title: "Agent CVE scan",
    area: "security",
    next_actor: "agent:claude",
  });
  await alexApi.post("/api/tasks", {
    title: "Sam cert check",
    area: "security",
    next_actor: "sam",
  });
  await alexApi.post("/api/tasks", {
    title: "Cluster upgrade",
    area: "cluster",
    next_actor: "agent:claude",
  });

  await signIn(page, "alex");

  // Area with both my tasks and others' tasks.
  await page
    .getByRole("navigation", { name: "Areas" })
    .getByRole("link", { name: "#security" })
    .click();
  await expect(nowRow(page, "My security review")).toBeVisible();
  await expect(nowRow(page, "Agent CVE scan")).toHaveCount(0);
  const browseLink = page.locator("[data-browse-area]");
  await expect(browseLink).toContainText("2 more in #security");
  await browseLink.click();
  await expect(page).toHaveURL(/\/tasks\?area=security$/);
  await expect(rows(page, "Tasks")).toHaveCount(3);
  await expect(rows(page, "Tasks").filter({ hasText: "Agent CVE scan" })).toBeVisible();
  await expect(rows(page, "Tasks").filter({ hasText: "Sam cert check" })).toBeVisible();

  // Area with zero tasks assigned to me: empty state still bridges directly to browse all.
  await page.goto("/");
  await page
    .getByRole("navigation", { name: "Areas" })
    .getByRole("link", { name: "#cluster" })
    .click();
  await expect(page.locator("[data-empty]")).toContainText("1 other active task in #cluster");
  await page.locator("[data-browse-area]").click();
  await expect(page).toHaveURL(/\/tasks\?area=cluster$/);
  await expect(rows(page, "Tasks").filter({ hasText: "Cluster upgrade" })).toBeVisible();

  // Clicking the area badge on a task detail page also browses all tasks in that area.
  await page.goto(`/tasks/${mine.id}`);
  await page.locator("a.badge.area").click();
  await expect(page).toHaveURL(/\/tasks\?area=security$/);
  await expect(rows(page, "Tasks")).toHaveCount(3);
});

test("Everything open includes hidden-by-default areas and filters by area", async ({
  page,
  signIn,
  alexApi,
}) => {
  await alexApi.post("/api/tasks", {
    title: "Bump openssl",
    area: "security",
    next_actor: "agent:claude",
  });
  await alexApi.post("/api/tasks", { title: "Mow the lawn", area: "home" });
  await alexApi.patch("/api/areas/security", { hidden_by_default: true });

  await signIn(page, "alex");
  await page.goto("/queues/open");

  const openRows = rows(page, "Everything open");
  await expect(openRows).toHaveCount(2);
  await expect(openRows.filter({ hasText: "Bump openssl" })).toBeVisible();

  await page
    .getByRole("navigation", { name: "Areas" })
    .getByRole("link", { name: "#security" })
    .click();
  await expect(page).toHaveURL(/\/queues\/open\?area=security$/);
  await expect(rows(page, "Everything open")).toHaveCount(1);
  await expect(rows(page, "Everything open").filter({ hasText: "Bump openssl" })).toBeVisible();
});
