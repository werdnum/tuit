import { afterEach, expect, test } from "vitest";
import { APP_LINK_COMPONENTS } from "../../src/api/app-link.ts";
import { TestServer } from "../harness/server.ts";

let server: TestServer | undefined;

afterEach(async () => {
  await server?.stop();
});

/** Match a path against Apple's AASA components rules (first match wins; * = 0+, ? = 1 char). */
function matchesAasa(
  components: readonly { "/": string; exclude?: boolean }[],
  path: string,
): boolean {
  for (const rule of components) {
    const pattern = rule["/"]
      .replace(/[.+^${}()|[\]\\]/g, "\\$&")
      .replace(/\*/g, ".*")
      .replace(/\?/g, ".");
    if (new RegExp(`^${pattern}$`).test(path)) {
      return !rule.exclude;
    }
  }
  return false;
}

test("apple-app-site-association claims supported app routes for the configured app only", async () => {
  const app = "H7NBC2S52X.dev.andrewgarrett.tuit";
  server = await TestServer.start({ env: { TUIT_IOS_APP_IDS: app } });
  const r = await fetch(`${server.url}/.well-known/apple-app-site-association`);
  expect(r.headers.get("content-type")).toContain("application/json");
  const body = await r.json();
  expect(body).toEqual({
    applinks: {
      details: [{ appIDs: [app], components: APP_LINK_COMPONENTS }],
    },
    webcredentials: { apps: [app] },
  });

  const components = body.applinks.details[0].components;
  for (const claimed of [
    "/.well-known/app-auth-callback",
    "",
    "/",
    "/tasks",
    "/tasks/",
    "/tasks/mygvj5ep",
    "/tasks/mygvj5ep/",
    "/search",
    "/search/",
  ]) {
    expect(matchesAasa(components, claimed), `expected ${JSON.stringify(claimed)} to match`).toBe(
      true,
    );
  }

  for (const webOnly of [
    "/tasks/mygvj5ep/inspect",
    "/tasks/mygvj5ep/edit",
    "/settings",
    "/settings/notifications",
    "/queues",
    "/queues/open",
    "/queues/abc123",
    "/feed",
    "/login",
    "/auth/callback",
    "/oauth/authorize",
    "/api/tasks",
    "/mcp",
  ]) {
    expect(matchesAasa(components, webOnly), `expected ${webOnly} to stay on web`).toBe(false);
  }
});

test("without an app configured there is nothing to claim", async () => {
  server = await TestServer.start();
  const r = await fetch(`${server.url}/.well-known/apple-app-site-association`);
  expect(r.status).toBe(404);
});
