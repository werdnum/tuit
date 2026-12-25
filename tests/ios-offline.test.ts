import { execFile } from "node:child_process";
import { promisify } from "node:util";
import pg from "pg";
import { expect, test } from "vitest";
import { startPostgres } from "./harness/postgres.ts";

const execFileP = promisify(execFile);

test("releases server, database, and proxy when xcodebuild fails to spawn", async () => {
  const savedTestDbUrl = process.env.TEST_DATABASE_URL;
  delete process.env.TEST_DATABASE_URL;
  const cluster = await startPostgres();
  if (savedTestDbUrl !== undefined) process.env.TEST_DATABASE_URL = savedTestDbUrl;

  try {
    let err: { code?: number | string; stderr?: string } | undefined;
    try {
      await execFileP(process.execPath, ["tests/harness/ios-offline.ts"], {
        env: {
          ...process.env,
          PATH: "",
          TEST_DATABASE_URL: cluster.url,
        },
      });
    } catch (e) {
      err = e as { code?: number | string; stderr?: string };
    }

    expect(err).toBeDefined();
    expect(err?.code).not.toBe(0);
    expect(err?.stderr).toContain("ENOENT");

    const client = new pg.Client(cluster.url);
    await client.connect();
    const dbs = await client.query(
      "SELECT datname FROM pg_database WHERE datname LIKE 'tuit_test_%'",
    );
    await client.end();
    expect(dbs.rows).toEqual([]);

    await expect(fetch("http://localhost:18089/config")).rejects.toThrow();
  } finally {
    await cluster.stop();
  }
});
