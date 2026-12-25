import { createServer } from "node:net";
import pg from "pg";
import { expect, test, vi } from "vitest";
import { runOfflineTests } from "./harness/ios-offline.ts";
import { TestServer } from "./harness/server.ts";

const adminUrl = process.env.TUIT_TEST_PG_URL as string;

async function databaseExists(dbUrl: string): Promise<boolean> {
  const c = new pg.Client(adminUrl);
  await c.connect();
  const r = await c.query("SELECT 1 FROM pg_database WHERE datname = $1", [
    new URL(dbUrl).pathname.slice(1),
  ]);
  await c.end();
  return r.rowCount === 1;
}

function makeFakeDeps() {
  const pgStop = vi.fn(async () => {});
  let server: TestServer | undefined;
  return {
    pgStop,
    getServer: () => server,
    startPostgres: async () => ({ url: adminUrl, stop: pgStop }),
    startServer: async () => {
      server = await TestServer.start({ devLogin: true });
      return server;
    },
    auditObjCCallbacks: vi.fn(),
  };
}

test("releases server, database, and postgres when xcodebuild fails to spawn", async () => {
  const deps = makeFakeDeps();
  await expect(
    runOfflineTests({
      port: 0,
      xcodebuildCommand: "/nonexistent/xcodebuild-missing",
      xcodebuildArgs: ["test"],
      startPostgres: deps.startPostgres,
      startServer: deps.startServer,
      auditObjCCallbacks: deps.auditObjCCallbacks,
    }),
  ).rejects.toMatchObject({ code: "ENOENT" });

  const server = deps.getServer();
  expect(server).toBeDefined();
  expect(deps.pgStop).toHaveBeenCalledTimes(1);
  expect(server?.proc?.exitCode !== null || server?.proc?.signalCode !== null).toBe(true);
  if (server) expect(await databaseExists(server.dbUrl)).toBe(false);
});

test("releases server, database, and postgres on proxy startup failure", async () => {
  const blocker = createServer();
  await new Promise<void>((resolve) => blocker.listen(0, "127.0.0.1", resolve));
  const addr = blocker.address();
  const occupiedPort = typeof addr === "object" && addr ? addr.port : 0;
  const deps = makeFakeDeps();
  try {
    await expect(
      runOfflineTests({
        port: occupiedPort,
        xcodebuildCommand: process.execPath,
        xcodebuildArgs: ["-e", "process.exit(0)"],
        startPostgres: deps.startPostgres,
        startServer: deps.startServer,
        auditObjCCallbacks: deps.auditObjCCallbacks,
      }),
    ).rejects.toMatchObject({ code: "EADDRINUSE" });
  } finally {
    await new Promise<void>((resolve) => blocker.close(() => resolve()));
  }

  const server = deps.getServer();
  expect(server).toBeDefined();
  expect(deps.pgStop).toHaveBeenCalledTimes(1);
  expect(server?.proc?.exitCode !== null || server?.proc?.signalCode !== null).toBe(true);
  if (server) expect(await databaseExists(server.dbUrl)).toBe(false);
});

test("enables fixture-required mode, propagates failure exit code, and rejects missing fixture coverage", async () => {
  const missingCoverageDeps = makeFakeDeps();
  await expect(
    runOfflineTests({
      port: 0,
      xcodebuildCommand: process.execPath,
      xcodebuildArgs: [
        "-e",
        'if (process.env.TEST_RUNNER_TUIT_OFFLINE_FIXTURE_REQUIRED !== "1") process.exit(99);',
      ],
      startPostgres: missingCoverageDeps.startPostgres,
      startServer: missingCoverageDeps.startServer,
      auditObjCCallbacks: missingCoverageDeps.auditObjCCallbacks,
    }),
  ).rejects.toThrow("Offline integration/UI coverage did not run against the real fixture");
  expect(missingCoverageDeps.pgStop).toHaveBeenCalledTimes(1);
  expect(missingCoverageDeps.auditObjCCallbacks).not.toHaveBeenCalled();

  const failedRunDeps = makeFakeDeps();
  const failedCode = await runOfflineTests({
    port: 0,
    xcodebuildCommand: process.execPath,
    xcodebuildArgs: ["-e", "process.exit(65)"],
    startPostgres: failedRunDeps.startPostgres,
    startServer: failedRunDeps.startServer,
    auditObjCCallbacks: failedRunDeps.auditObjCCallbacks,
  });
  expect(failedCode).toBe(65);
  expect(failedRunDeps.pgStop).toHaveBeenCalledTimes(1);
  expect(failedRunDeps.auditObjCCallbacks).not.toHaveBeenCalled();

  const proxyServer = createServer();
  await new Promise<void>((resolve) => proxyServer.listen(0, "127.0.0.1", resolve));
  const freePort = (proxyServer.address() as { port: number }).port;
  await new Promise<void>((resolve) => proxyServer.close(() => resolve()));

  const okDeps = makeFakeDeps();
  const okCode = await runOfflineTests({
    port: freePort,
    derivedData: "/tmp/tuit-test-derived",
    xcodebuildCommand: process.execPath,
    xcodebuildArgs: [
      "-e",
      `
      (async () => {
        if (process.env.TEST_RUNNER_TUIT_OFFLINE_FIXTURE_REQUIRED !== "1") process.exit(2);
        const cfg = await (await fetch("http://localhost:${freePort}/config")).json();
        await fetch(cfg.base + "/mode/lose-write");
        await fetch(cfg.base + "/api/tasks", {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ title: "Dropped write" }),
        }).catch(() => {});
      })();
      `,
    ],
    startPostgres: okDeps.startPostgres,
    startServer: okDeps.startServer,
    auditObjCCallbacks: okDeps.auditObjCCallbacks,
  });
  expect(okCode).toBe(0);
  expect(okDeps.pgStop).toHaveBeenCalledTimes(1);
  expect(okDeps.auditObjCCallbacks).toHaveBeenCalledWith("/tmp/tuit-test-derived");
});
