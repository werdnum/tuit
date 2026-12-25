import pg from "pg";
import { afterEach, beforeEach, expect, test } from "vitest";
import { Database } from "../../src/db/db.ts";
import { createDatabase, dropDatabase } from "../harness/postgres.ts";

const adminUrl = process.env.TUIT_TEST_PG_URL as string;
let db: Database | undefined;
let url: string;

beforeEach(async () => {
  url = await createDatabase(adminUrl);
});

afterEach(async () => {
  await db?.close();
  db = undefined;
  await dropDatabase(adminUrl, url);
});

test("a read-only server is refused at connect time instead of failing every write", async () => {
  const admin = new pg.Client(url);
  await admin.connect();
  // New sessions on this database start read-only, as they would on a standby.
  await admin.query(
    `ALTER DATABASE ${new URL(url).pathname.slice(1)} SET default_transaction_read_only = on`,
  );
  await admin.end();

  db = new Database(url);

  await expect(db.query("SELECT 1")).rejects.toThrow(/read-only PostgreSQL server/);
  // The refused connection is not kept for the next caller.
  expect(db.pool.totalCount).toBe(0);
});

test("a writable server is used as normal", async () => {
  db = new Database(url);

  await db.query("CREATE TABLE t (i int)");
  await db.query("INSERT INTO t VALUES (1)");

  const { rows } = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM t");
  expect(rows).toEqual([{ n: 1 }]);
});
