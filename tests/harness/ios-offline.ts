/** Real REST/Postgres fixture with controllable disconnection and lost write responses. */
import { spawn } from "node:child_process";
import { createServer, type Server } from "node:http";
import { assertNoObjCCallbackIsolationTraps } from "./ios-objc-callback-audit.ts";
import { startPostgres } from "./postgres.ts";
import { TestServer } from "./server.ts";

let pg: Awaited<ReturnType<typeof startPostgres>> | undefined;
let backend: TestServer | undefined;
let proxy: Server | undefined;
let onSigint: (() => void) | undefined;
let onSigterm: (() => void) | undefined;

try {
  pg = await startPostgres();
  process.env.TUIT_TEST_PG_URL = pg.url;
  const server = await TestServer.start({ devLogin: true });
  backend = server;
  const person = await server.human("alex");
  const task = await person.post("/api/tasks", {
    title: "Offline fixture task",
    brief: "A saved brief for a flight",
  });
  let mode = "online";
  let configReads = 0;
  let droppedWrites = 0;
  const httpProxy = createServer(async (req, res) => {
    if (req.url === "/config") {
      configReads += 1;
      res.setHeader("content-type", "application/json");
      res.end(
        JSON.stringify({
          base: "http://localhost:18089",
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
          ...(req.headers["tuit-as-of"] ? { "tuit-as-of": String(req.headers["tuit-as-of"]) } : {}),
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
    httpProxy.listen(18089, "127.0.0.1", () => {
      httpProxy.off("error", reject);
      resolve();
    });
  });
  console.log("Offline test fixture ready on localhost:18089 (credentials stay in memory).");
  const derivedData = process.env.TUIT_IOS_DERIVED_DATA ?? "/tmp/tuit-offline-derived";
  const child = spawn(
    "xcodebuild",
    [
      "-project",
      "ios/Tuit.xcodeproj",
      "-scheme",
      "Tuit",
      "-destination",
      process.env.TUIT_IOS_DESTINATION ?? "platform=iOS Simulator,name=iPhone 17 Pro",
      "-derivedDataPath",
      derivedData,
      "-parallel-testing-enabled",
      "NO",
      "test",
    ],
    {
      stdio: "inherit",
      env: {
        ...process.env,
        TEST_RUNNER_TUIT_OFFLINE_FIXTURE_REQUIRED: "1",
      },
    },
  );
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
  process.exitCode = code;
  if (code === 0 && (configReads < 4 || droppedWrites < 1)) {
    throw new Error("Offline integration/UI coverage did not run against the real fixture");
  }
  if (code === 0) {
    assertNoObjCCallbackIsolationTraps(derivedData);
  }
} finally {
  if (onSigint) process.off("SIGINT", onSigint);
  if (onSigterm) process.off("SIGTERM", onSigterm);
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
