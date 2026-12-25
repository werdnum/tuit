import { once } from "node:events";
import pg from "pg";
import { expect, test } from "vitest";
import { createDatabase, dropDatabase } from "../harness/postgres.ts";
import { TestServer } from "../harness/server.ts";

// The harness cleans up after itself even on a PostgreSQL that outlives the run (TEST_DATABASE_URL).

const adminUrl = process.env.TUIT_TEST_PG_URL as string;

async function exists(dbUrl: string): Promise<boolean> {
  const c = new pg.Client(adminUrl);
  await c.connect();
  const r = await c.query("SELECT 1 FROM pg_database WHERE datname = $1", [
    new URL(dbUrl).pathname.slice(1),
  ]);
  await c.end();
  return r.rowCount === 1;
}

test("stopping a server drops its own database and no other", async () => {
  const other = await createDatabase(adminUrl);
  const server = await TestServer.start({ devLogin: true });
  expect(await exists(server.dbUrl)).toBe(true);

  await server.stop();

  expect(await exists(server.dbUrl)).toBe(false);
  expect(await exists(other)).toBe(true);
  await dropDatabase(adminUrl, other);
});

test("a server already ended by a signal can still be stopped", async () => {
  const server = await TestServer.start({ devLogin: true });
  const proc = server.proc;
  if (!proc) throw new Error("no server process");
  proc.kill("SIGKILL");
  await once(proc, "exit");

  await server.stop();

  expect(await exists(server.dbUrl)).toBe(false);
});
