<!-- Generated from site/src/pages/docs/production/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Production

Norsa builds a static bundle plus a small server that can resolve dynamic routes. You can deploy either one, or both — and the standalone server needs no Zig toolchain on the host.

## Build the bundle

```
ns build
ns build --no-minify
ns serve --port 6677
```

`dist/` contains pre-rendered HTML, the compiled stylesheet, copied assets, and a filled `404.html`. Routes that need request-time data — dynamic slugs, protected pages, form actions, and queries — are resolved by the server.

## Class and id mangling

Production builds shorten CSS class and id names to compact codes (`n0`, `n1`, …) and rewrite the same names across HTML, CSS, and JavaScript. The result is a smaller bundle with the same behavior.

```
ns build            # minify + mangle (default)
ns build --no-minify # keep original names/readable output
```

The mapping is written to `dist/_norsa-mangle.json`. Rewrites are conservative: only names present in the mapping are changed, and JavaScript is rewritten by context (class/id access, selectors, attributes, markup strings) rather than by blind string replacement. Dynamic routes rendered at request time use the same mapping.

## Emit a standalone binary

```
ns build --binary
./my-app --port 6677
HOST=0.0.0.0 PORT=6677 ./my-app
```

The server is named after the project's `APP_NAME` (written by `ns init`; `norsa-server` when unset), so the same name follows `ns build --binary` and `ns build --vercel`.

The bytes are compiled into `ns` when the framework is built, then copied out by the CLI. A project never needs Zig installed to produce or run its own server. The server uses the same production HTTP server as `ns serve` (the vendored `src/httpz` event loop and worker pool). It is compiled for the host target; on Linux x86-64 a ReleaseFast build is about 28 MB (the exact size varies with the build). Dynamic routes, protected pages, form actions, and queries are resolved per request, and dynamic route support is checked on a dynamic site.

Portable

Built for the host target Zig supports, including Windows. Host and port come from flags or environment variables.

Self-contained

No npm, Python, or runtime packages. Copy `dist/`, the binary, and your `db/` folder if you use SQLite.

## Environment

The standalone server reads the project's `.env`, the same way `ns dev` and `ns serve` do. An exported environment variable wins over the file. Run the binary from the project root so it finds `.env`, `dist/`, the SQLite `db/` folder, and the dynamic route sources.

```
PORT=6677
HOST=0.0.0.0
DB_ENGINE=sqlite
DB_DATABASE=db/app.db
QUERY_ALLOW_ANONYMOUS=1
```

A page that calls `query(...)` from the browser needs `QUERY_ALLOW_ANONYMOUS=1`; the sample `/data` page gets the line from `ns init db`. Without it those requests answer `401 sign in required`.

## Metrics and logs

Off by default (a few atomics, zero cost when disabled). Enable the Prometheus endpoint and optional JSON access logs from `.env`:

```
METRICS=1
METRICS_TOKEN=long-random-secret   # optional: requires Authorization: Bearer …
LOG_FORMAT=json                   # optional: one JSON line per request
```

`GET /metrics` answers Prometheus text: request and error counters, a latency histogram, resident memory, uptime, and build info. It is aggregate only - no bodies, SQL, addresses or user data - and answers 404 while `METRICS` is unset, 401/403 without the right token when one is configured.

## Middleware

A small native chain runs before every request on `ns dev` and `ns serve`. It is plain Zig, configured from `.env` (or exported variables), with no interpreter on the hot path:

```
# Answer 503 everywhere except these path prefixes
MIDDLEWARE_MAINTENANCE=1
MIDDLEWARE_MAINTENANCE_ALLOW=/health,/docs

# 308 every request whose Host is not example.com (www -> apex, etc.)
MIDDLEWARE_REDIRECT_HOST=example.com
```

Both entries short-circuit the request: the response is sent instead of the normal page, asset, or API answer. Redirects keep the target (path and query) and always point at `https://`. Unset variables disable the entry, so nothing changes by default.

## Static hosting

If every route is pre-rendered, upload `dist/` to any static host. The filled `404.html` keeps error pages styled even when there is no Norsa server behind them.

A host that serves the site from a sub-path — GitHub Pages serves `user.github.io/repo` — needs the build to know that path, or the stylesheet and every link point at the domain root. `ns build --static` asks for it on a terminal, and `--base /repo` answers it directly. Upload the contents of `dist-static/` into that path.

```
ns build --static --base /norsa
ns serve --static   # previews the same /norsa/... urls
```

## Windows code signing

Windows Smart App Control blocks unsigned executables. Release builds of `ns.exe` and the extracted `norsa-server.exe` should be signed with a certificate from a trusted authority. Signing is driven by environment variables and is skipped when no certificate is configured, so ordinary builds are unaffected.

```
export NORSA_SIGN_CERT=/path/to/cert.pfx
export NORSA_SIGN_PASSWORD=your-password
bash scripts/build-all.sh
# or, for the embedded standalone server:
NORSA_SIGN_CERT=/path/to/cert.pfx NORSA_SIGN_PASSWORD=... zig build -Dtarget=x86_64-windows -Doptimize=ReleaseSmall
```

See `README.md` for the full release steps, certificate options, and verification commands. Users who cannot obtain a certificate can disable Smart App Control temporarily in Windows Security, run the tool, and re-enable it.

## Docker

The standalone server is a static binary, so the runtime image can be empty. Build the bundle and the binary in a Zig stage, then copy three things into `scratch`:

```
# Dockerfile
FROM ghcr.io/ziglang/zig:0.17.1 AS build
WORKDIR /app
COPY . .
RUN zig build -Doptimize=ReleaseSmall
RUN ./zig-out/bin/ns build --binary

FROM scratch
COPY --from=build /app/dist /app/dist
COPY --from=build /app/norsa-server /app/norsa-server
WORKDIR /app
ENV HOST=0.0.0.0 PORT=6677
EXPOSE 6677
ENTRYPOINT ["/app/norsa-server"]
```

```
# .dockerignore
.git
.zig-cache
zig-out
dist
dist-static
db
storage
.env
```

Settings come from the environment at run time (`docker run --env-file .env`), and the SQLite database plus uploaded files belong on volumes (`-v $PWD/db:/app/db -v $PWD/storage:/app/storage`). The same image runs on any host or PaaS that accepts a container.

## Deploy to Vercel

`ns build --vercel` writes `dist-vercel/`: the bundle in `dist/`, a server binary, `server.ts`, `vercel.json`, and `package.json`. The server is a static linux-musl x86_64 binary, so the same folder builds on any machine.

```
ns build --vercel
cd dist-vercel
vercel --cwd .
```

The project's `.env` is copied into the bundle when it exists, so database and port settings work there too. Otherwise set the variables in Vercel. Vercel runs `server.ts`, which starts the binary and forwards requests to it.
Reproducible builds The framework repository itself needs only `zig build`. There is no root `.env`, and removing one does not change the build.
