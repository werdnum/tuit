/** Real REST/Postgres fixture with controllable disconnection and lost write responses. */
import { spawn } from "node:child_process";
import { createServer, type Server } from "node:http";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { assertNoObjCCallbackIsolationTraps } from "./ios-objc-callback-audit.ts";
import { startPostgres } from "./postgres.ts";
import { TestServer } from "./server.ts";

export interface RunOfflineTestsOptions {
  port?: number;
  derivedData?: string;
  destination?: string;
  xcodebuildCommand?: string;
  xcodebuildArgs?: string[];
  startPostgres?: typeof startPostgres;
  startServer?: () => Promise<TestServer>;
  auditObjCCallbacks?: typeof assertNoObjCCallbackIsolationTraps;
}

/**
 * Starts an isolated PostgreSQL cluster, test server, and fault-injecting proxy, then runs
 * `xcodebuild` in fixture-required mode and tears down all owned resources on any exit or error.
 */
export async function runOfflineTests(options: RunOfflineTestsOptions = {}): Promise<number> {
  const port = options.port ?? 18089;
  const derivedData =
    options.derivedData ?? process.env.TUIT_IOS_DERIVED_DATA ?? "/tmp/tuit-offline-derived";
  const destination =
    options.destination ??
    process.env.TUIT_IOS_DESTINATION ??
    "platform=iOS Simulator,name=iPhone 17 Pro";
  const xcodebuildCommand = options.xcodebuildCommand ?? "xcodebuild";
  const xcodebuildArgs = options.xcodebuildArgs ?? [
    "-project",
    "ios/Tuit.xcodeproj",
    "-scheme",
    "Tuit",
    "-destination",
    destination,
    "-derivedDataPath",
    derivedData,
    "-parallel-testing-enabled",
    "NO",
    "test",
  ];
  const startPostgresFn = options.startPostgres ?? startPostgres;
  const startServerFn = options.startServer ?? (() => TestServer.start({ devLogin: true }));
  const auditFn = options.auditObjCCallbacks ?? assertNoObjCCallbackIsolationTraps;

  const previousPgUrl = process.env.TUIT_TEST_PG_URL;
  let pg: Awaited<ReturnType<typeof startPostgres>> | undefined;
  let backend: TestServer | undefined;
  let proxy: Server | undefined;
  let onSigint: (() => void) | undefined;
  let onSigterm: (() => void) | undefined;

  try {
    pg = await startPostgresFn();
    process.env.TUIT_TEST_PG_URL = pg.url;
    const server = await startServerFn();
    backend = server;
    const person = await server.human("alex");
    const task = await person.post("/api/tasks", {
      title: "Offline fixture task",
      brief: "A saved brief for a flight",
    });
    let mode = "online";
    let configReads = 0;
    let droppedWrites = 0;
    let boundPort = port;
    const httpProxy = createServer(async (req, res) => {
      if (req.url === "/config") {
        configReads += 1;
        res.setHeader("content-type", "application/json");
        res.end(
          JSON.stringify({
            base: `http://localhost:${boundPort}`,
            token: person.token,
            taskID: task.task.id,
          }),
        );
        return;
      }
      if (req.url?.startsWith("/mode/")) {
        mode = req.url.slice(6);
        res.end("ok");
        return;
      }
      if (mode === "offline") {
        req.socket.destroy();
        return;
      }
      try {
        const chunks: Buffer[] = [];
        for await (const chunk of req) chunks.push(Buffer.from(chunk));
        const body = Buffer.concat(chunks);
        const reply = await fetch(server.url + req.url, {
          method: req.method,
          headers: {
            authorization: `Bearer ${person.token}`,
            "content-type": "application/json",
            ...(req.headers["tuit-as-of"]
              ? { "tuit-as-of": String(req.headers["tuit-as-of"]) }
              : {}),
          },
          body: body.length ? body : undefined,
        });
        const data = Buffer.from(await reply.arrayBuffer());
        if (mode === "lose-write" && req.method !== "GET") {
          droppedWrites += 1;
          mode = "offline";
          req.socket.destroy();
          return;
        }
        res.writeHead(reply.status, { "content-type": "application/json" });
        res.end(data);
      } catch {
        res.writeHead(502);
        res.end();
      }
    });
    proxy = httpProxy;
    // Avoid racing URLSession keep-alive reuse against Node's 5s default idle close.
    httpProxy.keepAliveTimeout = 65_000;
    httpProxy.headersTimeout = 66_000;
    await new Promise<void>((resolve, reject) => {
      httpProxy.once("error", reject);
      httpProxy.listen(port, "127.0.0.1", () => {
        httpProxy.off("error", reject);
        resolve();
      });
    });
    const address = httpProxy.address();
    if (typeof address === "object" && address) {
      boundPort = address.port;
    }
    console.log(
      `Offline test fixture ready on localhost:${boundPort} (credentials stay in memory).`,
    );
    const child = spawn(xcodebuildCommand, xcodebuildArgs, {
      stdio: "inherit",
      env: {
        ...process.env,
        TEST_RUNNER_TUIT_OFFLINE_FIXTURE_REQUIRED: "1",
      },
    });
    onSigint = () => {
      if (child.exitCode === null && child.signalCode === null) child.kill("SIGINT");
    };
    onSigterm = () => {
      if (child.exitCode === null && child.signalCode === null) child.kill("SIGTERM");
    };
    process.once("SIGINT", onSigint);
    process.once("SIGTERM", onSigterm);
    const code = await new Promise<number>((resolve, reject) => {
      child.once("error", reject);
      child.once("exit", (exitCode) => resolve(exitCode ?? 1));
    });
    if (code === 0 && (configReads < 1 || droppedWrites < 1)) {
      throw new Error("Offline integration/UI coverage did not run against the real fixture");
    }
    if (code === 0) {
      auditFn(derivedData);
    }
    return code;
  } finally {
    if (onSigint) process.off("SIGINT", onSigint);
    if (onSigterm) process.off("SIGTERM", onSigterm);
    if (previousPgUrl === undefined) {
      delete process.env.TUIT_TEST_PG_URL;
    } else {
      process.env.TUIT_TEST_PG_URL = previousPgUrl;
    }
    const openProxy = proxy;
    try {
      if (openProxy?.listening) {
        await new Promise<void>((resolve) => {
          openProxy.close(() => resolve());
          openProxy.closeAllConnections();
        });
      }
    } finally {
      try {
        await backend?.stop();
      } finally {
        await pg?.stop();
      }
    }
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  const code = await runOfflineTests();
  if (code !== 0) process.exitCode = code;
}
