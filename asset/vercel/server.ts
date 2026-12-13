// server.ts
import { chmodSync, copyFileSync, existsSync, mkdirSync } from "node:fs";
import { basename, join } from "node:path";

const INTERNAL_PORT = 8080;
const ROOT_DIR = process.cwd();
const BIN_PATH = join(ROOT_DIR, "norsa-server");

// Vercel's function bundle is read-only, but SQLite needs to create journal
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

let proc: ReturnType<typeof Bun.spawn> | null = null;
let readyPromise: Promise<void> | null = null;

function ensureServerRunning() {
  if (readyPromise) return readyPromise;

  readyPromise = (async () => {
    if (!existsSync(BIN_PATH)) {
      throw new Error(`Binary not found at ${BIN_PATH}`);
    }

    // Ensure executable permissions in Vercel's read-only filesystem
    try {
      chmodSync(BIN_PATH, 0o755);
    } catch {
      // Ignore if already executable on read-only layer
    }

    // The binary serves dist/ relative to its working directory, and dist/
    // lives next to it in the bundle root, so run it from the root.
    proc = Bun.spawn([BIN_PATH], {
      cwd: ROOT_DIR,
      env: {
        ...process.env,
        PORT: String(INTERNAL_PORT),
        TRUST_PROXY_PROTO: process.env.TRUST_PROXY_PROTO ?? (process.env.VERCEL ? "1" : ""),
        ...(DB_PATH ? { DB_DATABASE: DB_PATH } : {}),
      },
      stdout: "inherit",
      stderr: "inherit",
    });

    // Wait for the binary's HTTP server to accept connections (up to 3s)
    for (let i = 0; i < 60; i++) {
      try {
        await fetch(`http://127.0.0.1:${INTERNAL_PORT}/`);
        return;
      } catch {
        await Bun.sleep(50);
      }
    }
    throw new Error("Timed out waiting for custom binary to start");
  })().catch((err) => {
    // Allow a retry on the next request instead of caching the failure
    readyPromise = null;
    throw err;
  });

  return readyPromise;
}

Bun.serve({
  async fetch(req) {
    try {
      await ensureServerRunning();
    } catch (err) {
      return Response.json(
        { error: err instanceof Error ? err.message : String(err) },
        { status: 502 },
      );
    }

    const url = new URL(req.url);
    const targetUrl = `http://127.0.0.1:${INTERNAL_PORT}${url.pathname}${url.search}`;

    // Forward headers, method, and body to your binary
    const headers = new Headers(req.headers);
    headers.set("x-forwarded-host", url.host);

    return fetch(targetUrl, {
      method: req.method,
      headers,
      body: req.body,
      redirect: "manual",
    });
  },
});