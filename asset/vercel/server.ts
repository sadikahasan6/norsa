// server.ts — Vercel Node function fronting the bundled norsa-server binary.
// Spawns the binary on a private loopback port on cold start and proxies
// requests to it. The binary serves dist/ (and renders dynamic routes from
// src/) relative to its working directory, which is this bundle's root.
import { spawn, type ChildProcess } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, mkdirSync } from "node:fs";
import * as http from "node:http";
import { basename, join } from "node:path";

// The binary's port must not collide with any port the platform itself
// binds (commonly 8080): if both want the same port, the binary dies with
// EADDRINUSE and every request would time out waiting for it.
const INTERNAL_PORT = 18080;
const ROOT_DIR = process.cwd();
const BIN_PATH = join(ROOT_DIR, "norsa-server");

// The function bundle is read-only, but SQLite needs to create journal
// files next to the database. Copy the bundled DB to /tmp on cold start so
// reads (and writes) work. The copy lives for the life of the instance.
function resolveDatabasePath(): string | undefined {
  const configured = process.env.DB_DATABASE;
  if (!process.env.VERCEL || !configured) {
    return configured;
  }
  const bundled = configured.startsWith("/") ? configured : join(ROOT_DIR, configured);
  if (!existsSync(bundled)) {
    return configured;
  }
  const tmpDir = "/tmp/norsa-db";
  const tmpDb = join(tmpDir, basename(configured));
  if (!existsSync(tmpDb)) {
    mkdirSync(tmpDir, { recursive: true });
    copyFileSync(bundled, tmpDb);
  }
  return tmpDb;
}

const DB_PATH = resolveDatabasePath();

let proc: ChildProcess | null = null;
let readyPromise: Promise<void> | null = null;

function tryConnectOnce(): Promise<boolean> {
  return new Promise((resolve) => {
    const req = http.get(
      { host: "127.0.0.1", port: INTERNAL_PORT, path: "/" },
      (res) => {
        res.resume();
        resolve(true);
      },
    );
    req.on("error", () => resolve(false));
  });
}

function ensureServerRunning(): Promise<void> {
  if (readyPromise) return readyPromise;

  readyPromise = (async () => {
    if (!existsSync(BIN_PATH)) {
      throw new Error(`Binary not found at ${BIN_PATH}`);
    }

    // Ensure executable permissions in the read-only bundle filesystem.
    try {
      chmodSync(BIN_PATH, 0o755);
    } catch {
      // Ignore if already executable on read-only layer
    }

    proc = spawn(BIN_PATH, [], {
      cwd: ROOT_DIR,
      env: {
        ...process.env,
        PORT: String(INTERNAL_PORT),
        TRUST_PROXY_PROTO: process.env.TRUST_PROXY_PROTO ?? (process.env.VERCEL ? "1" : ""),
        ...(DB_PATH ? { DB_DATABASE: DB_PATH } : {}),
      },
      stdio: "inherit",
    });

    // Wait for the binary's HTTP server to accept connections (up to 5s:
    // cold starts walk the whole bundle before listening).
    for (let i = 0; i < 100; i++) {
      if (await tryConnectOnce()) return;
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    throw new Error("Timed out waiting for custom binary to start");
  })().catch((err) => {
    // Allow a retry on the next request instead of caching the failure
    readyPromise = null;
    throw err;
  });

  return readyPromise;
}

export default async function handler(req: http.IncomingMessage, res: http.ServerResponse) {
  try {
    await ensureServerRunning();
  } catch (err) {
    res.writeHead(502, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: err instanceof Error ? err.message : String(err) }));
    return;
  }

  const proxyReq = http.request(
    {
      host: "127.0.0.1",
      port: INTERNAL_PORT,
      path: req.url || "/",
      method: req.method || "GET",
      headers: {
        ...req.headers,
        // The binary keep-alives its sockets; ask it to close after
        // responding so the upstream body terminates promptly.
        connection: "close",
        "x-forwarded-host": req.headers.host || "",
      },
    },
    (upstream) => {
      // Buffer the upstream body before answering: streaming it straight
      // through can leave the response unterminated (clients then see
      // complete headers but an empty body).
      const chunks: Buffer[] = [];
      upstream.on("data", (chunk: Buffer) => chunks.push(chunk));
      upstream.on("end", () => {
        const body = Buffer.concat(chunks);
        console.log(
          `proxy ${req.method} ${req.url} -> status=${upstream.statusCode} ` +
            `enc=${upstream.headers["content-encoding"] ?? ""} body=${body.length}`,
        );
        const headers: Record<string, string | string[]> = {};
        for (const [key, value] of Object.entries(upstream.headers)) {
          if (value !== undefined && key.toLowerCase() !== "content-length") {
            headers[key] = value;
          }
        }
        res.writeHead(upstream.statusCode || 502, headers);
        res.end(body);
      });
    },
  );

  proxyReq.on("error", (err) => {
    if (!res.headersSent) {
      res.writeHead(502, { "content-type": "application/json" });
    }
    res.end(JSON.stringify({ error: String(err) }));
  });

  req.pipe(proxyReq);
}
