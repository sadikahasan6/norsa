# Changelog

## 0.1.7 — 2026-12-19

- CLI styling: one palette shared by every command (`src/cli_style.zig`) -
  green for created or finished, yellow for warnings, red for failures, cyan
  for URLs and commands, dim for hints. Colors are only emitted on a terminal
  and respect `NO_COLOR`, so piped output and logs stay plain text.
- `ns dev` and `ns serve` print a compact Vite-style banner: version, startup
  time, the local URL, a `--host` hint and the server time in UTC.
- `ns init` lists each scaffolded file with the same markers instead of a
  mixed plain/green block, and the port-in-use warning is one styled line
  with its hint dimmed.
- `ns upgrade` styles its update line and result; the installer shows a curl
  progress bar on a terminal and a green checksum/install summary.
- `ns build --binary` and `ns build --vercel` name the server after
  `APP_NAME`; `ns create <name>` scaffolds a project in a new folder; `ns
  init` writes `APP_NAME` as the first `.env` line and bundles the JSON API
  example at `/api/notes`, whose endpoint the welcome page reads live next
  to the framework version.
- Fix: an empty `NORSA_SIGN_CERT` (CI forwards an unset secret as an empty
  string) no longer enables Windows code signing, which failed every
  windows target with an empty certificate path.

## 0.1.6 — 2026-12-19

- Production server on httpz: `ns serve` and the standalone binary now run on
  the vendored `src/httpz` event loop. Static assets leave as prebuilt wire
  blocks (header bytes and body in one write), and dynamic requests keep the
  existing handlers behind a bridge, so auth, query, mail, upload, WebSocket
  and page rendering behave as before. The separate `production_httpz.zig`
  server is gone: there is one production server again.
- WebSocket client: the browser-side client now speaks through the httpz
  connection backend as well as the `std.http.Server` one, so rooms work on
  both servers. The test suite shares one httpz test server instead of
  starting one per test.
- SQLite: rowids are treated as signed (a zero or negative
  `INTEGER PRIMARY KEY` is a real key, not a reason to skip a row), the
  rowid-alias column keeps the exact stored value, and UPDATE/DELETE first
  snapshots their target rows so a `WHERE` subquery that reads the same table
  (a job claim) cannot change rows mid-pass.
- Auth: CSRF tokens come from a thread-local ChaCha8 CSPRNG seeded from the
  OS instead of a `getrandom` call per HTML response, and `verify-email`
  joins the rate-limited mail-sending actions (signin, signup, forgot,
  reset), so the verification endpoint cannot be used to flood an inbox or
  the SMTP server.
- Devtools: the Database tab's “Last statement” box no longer collapses to
  its padding when the SQL is short; long statements still cap at 150 px and
  scroll.
- `ns init` also scaffolds the JSON API example at `/api/notes`
  (`src/api/notes/page.nsn`), and the welcome page shows the framework version
  plus a live read of that endpoint (with a friendly note on static hosts,
  where no API runs). `ns create <name>` makes a project in a new folder named
  after the app; `APP_NAME` in `.env` names the standalone server and the
  Vercel bundle.
- Barcode component: `format="pdf417"` renders PDF417 (stacked 2D) symbols. The
  encoder is self-contained in `Barcode.nsn` like the QR one: text/byte
  compaction, Reed-Solomon error correction over GF(929), automatic columns,
  rows and error-correction level, and SVG output. No external library, CDN or
  network access is involved.
- Bench and docs: the harness reports per-session results, the benchmark page
  describes the httpz-based standalone server, and the standalone output in
  `site/` is ignored instead of committed.

## 0.1.5 — 2026-12-18

- Outgoing email: `src/mail.zig` speaks SMTP (plain, STARTTLS, or implicit
  TLS), builds MIME messages (text, or multipart with an HTML part), and is
  configured from `MAIL_HOST`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD`,
  `MAIL_ENCRYPTION`, `MAIL_FROM`, and `MAIL_INSECURE` like the `DB_*` settings.
  `ns mail:test [--to <address>] [--subject <text>] [--body <text>]` sends a
  test message, and `ns init` writes the mail block into `.env`.
  Page scripts call `mail(to, subject, body, html?)`, which posts to
  `POST /_norsa/mail` (same-origin + CSRF checked). The server only sends
  calls written in the project sources: literal arguments must match exactly,
  non-literals match anything, and the recipient must be a literal, so the
  endpoint cannot become an open relay.
- Background jobs: a `norsa_jobs` table in the project database (SQLite or
  Postgres) plus `ns jobs:work [--once] [--queue <name>]` and `ns jobs:list`.
  Workers claim rows atomically, retry with exponential backoff (5 attempts),
  recover jobs from crashed workers after a lock timeout, and run JSON payloads
  of `{"type":"mail", ...}` or `{"type":"sql", ...}`. No external broker.
- Recurring jobs: `norsa_jobs_schedule` entries (five-field cron
  expressions) that `ns jobs:work` enqueues as ordinary jobs when due, managed
  with `ns jobs:schedule list|add|remove`. Runs are deduplicated per minute and
  a missed minute is skipped, like cron.
- File uploads: `upload(file)` in page scripts posts to
  `POST /_norsa/upload` (same-origin + CSRF checked), which stores the file
  under `STORAGE_PATH` (default `storage/uploads`) and answers
  `{key, url, size, type}`. Types are sniffed from the bytes (PNG, JPEG, GIF,
  WebP, PDF; SVG and others are refused so nothing scriptable is served
  inline), size is capped by `STORAGE_MAX_BYTES` (8 MiB default), and files
  are served from `/uploads/<name>` in development and production alike.
  `STORAGE_DRIVER=s3` stores into any S3-compatible bucket instead
  (`S3_ENDPOINT`, `S3_BUCKET`, `S3_REGION`, `S3_ACCESS_KEY`, `S3_SECRET_KEY`),
  signing every request with AWS SigV4 and proxying reads from the bucket.
- Validation helpers in the runtime: `validate(value, rules)` and
  `validateFields(values, schema)` with required, email, url, integer,
  number, min, max, minValue, maxValue, oneOf, pattern, matches and custom
  rules, value normalization, and per-field messages for form actions.
- i18n helpers in the runtime: `setMessages({ locale: { key: text } })`,
  `setLocale(locale)` (remembered in localStorage, updates `<html lang>`),
  `t(key, params)` with `{name}` placeholders and an `en`/key fallback, and
  `tp(key, count)` for `.one`/`.other` plurals.
- Jobs gained an `http` payload type (GET or POST to a URL, failing on
  4xx/5xx) and `ns jobs:retry <id>` to requeue a failed or finished job.
- Production docs now include a Docker recipe for the standalone binary.
- `ns test`: runs the project's HTTP tests from `test/` or `tests/`
  (`*.test` files) against `ns serve` on a free port. Requests are
  `METHOD /target` lines with `expect <status>`, `expect body contains <text>`,
  `body <payload>` and `header <name>: <value>` directives; failures print the
  response. Exits non-zero for CI.
- Native middleware chain in the dev and production servers, configured
  from `.env`: maintenance mode (`MIDDLEWARE_MAINTENANCE`, with a path
  allowlist) and canonical host redirects (`MIDDLEWARE_REDIRECT_HOST`,
  308 to https). Runs as plain Zig before routing, with no interpreter.
- Observability slice: `METRICS=1` serves a Prometheus text endpoint at
  `GET /metrics` (request/error counters, latency histogram, RSS, uptime,
  build info), optionally protected by `METRICS_TOKEN` (Bearer). Request
  latency is recorded in both servers, and `LOG_FORMAT=json` prints one JSON
  access-log line per request. Disabled by default at no cost.
- `model(name, { method: "SQL" })` groups named parameterized statements in
  page scripts (`Order.find(1).first`); the statement scanner registers
  SQL-looking literals inside `model(...)` calls for the query allowlist.
- Mail attachments: `Message.attachments` (filename, content type, bytes)
  wraps the message as `multipart/mixed` with base64 parts, and
  `ns mail:test --attach <file>` sends one from the CLI.
- IMAP reading: `src/imap.zig` (LOGIN, LIST, SELECT, SEARCH, FETCH over
  plain/STARTTLS, exact literal handling) and `ns mail:read` to list folders,
  list the newest messages of one, or print a whole message with
  `--show <seq>`.
- Password reset through mail: `POST /_norsa/auth/forgot` mails a one-hour
  link (`norsa_resets` stores only the token's SHA-256) and
  `POST /_norsa/auth/reset` sets the new password. The demo auth page gained
  the forgot/reset forms, and `SITE_URL` controls the link's base.
- SMTP robustness: EHLO capabilities are tracked (AUTH is only offered when
  advertised), STARTTLS re-issues EHLO, and TLS buffering matches the std
  client's requirements.
- Admin scaffolding: `ns init admin` introspects the project database
  (SQLite or Postgres) and writes CRUD pages for every user table under
  `src/pages/+admin/` - overview, searchable/paginated list, and edit/create
  pages with norsa-components, using parameterized SQL from the page sources.
- API-route validation: `METHOD name(field: rules): SQL` in `<norsa:api>`
  blocks checks and coerces bound parameters (required, string, int,
  number, bool, email, min, max, minValue, maxValue, oneOf) before the
  statement runs, answering `400 {"error":"invalid request","fields":{...}}`.
- Uploads return image dimensions: PNG, JPEG, GIF and WebP sizes are read
  from the file header, checked against `STORAGE_MAX_DIMENSION` (8000
  default), and included as `width`/`height`. `shrinkImage(file, maxSize)`
  rescales an image in the browser with a canvas before upload.
- Dev toolbar: a Jobs tab shows queue counts, recent jobs and cron
  entries, read from the project database through the dev-only
  `/__norsa_jobs` endpoint.
- Email verification: new accounts are created unverified, a one-hour
  single-use link is mailed at sign-up (hash stored in `norsa_verifications`),
  `GET /_norsa/auth/verify?token=…` confirms it, and
  `POST /_norsa/auth/verify-email` resends. `norsa.user.verified` and the
  `/me` JSON expose the state. Existing accounts stay verified.
- Production builds mangle CSS class and id names to short `n<number>` codes
  and rewrite them consistently across HTML, CSS, and JavaScript. The mapping is
  written to `dist/_norsa-mangle.json`; dynamic routes rendered at request time
  use the same mapping. `ns build --no-minify` keeps original names.
- Components inside `{#each}` now instantiate per loop item: props and
  slot children may read loop variables, and each clone gets its own
  component instance (the bindings compiler emits the instantiation
  inside the loop factory, where the loop variable is in scope). Loops
  containing components render client-side without server-pre-filled
  clones. This replaces the brief compile-time guard error from earlier
  0.2.0 development.
- Security hardening: the production server and auth/query/API responses now
  send `Content-Security-Policy`, `X-Frame-Options`, `Referrer-Policy`
  and, over HTTPS, `Strict-Transport-Security`. HSTS and
  `Secure` cookies need `TRUST_PROXY_PROTO=1` behind a TLS proxy. API write
  routes (`src/api/**`) now require a same-origin request and an
  `X-CSRF-Token` header that matches the `norsa_csrf` cookie, answering 403
  otherwise. The auth rate limiter now applies a shared global limit and
  fails closed when its bucket map is full.
- Fixed a segfault in optimized (`ReleaseSmall`/`ReleaseSafe`) builds when
  reading a bodyless request — API GET routes hit it on the first request
  under `ns serve`: std's shared `ending` reader is read-only there, and
  even a zero-byte read writes its seek field. `body.zig` now returns an
  empty body without touching the request reader when there is none.
- Static builds with a `--base` no longer rewrite path strings inside
  scripts. `rewriteBaseAlloc` now restates only `href=`/`src=`/`action=`
  attributes and CSS `url()`; `goto()`/`redirect()` add the base at
  runtime instead (from the runtime asset's own URL). A script that
  joined or compared paths — the site search's
  `base + "/search-index.json"`, a `path.indexOf("/docs")` — had its
  literals rewritten to `/base/…`, producing `/base/base/…` and silent
  404s on sub-path sites.
- Fixed bindings writing to detached nodes after client-side navigation:
  the runtime's element cache was never invalidated when the body swap
  replaced the document, so layout bindings (and any re-registered marker
  ids) kept writing into the previous document's tree. `lookup` now
  re-queries when the cached node is disconnected.
- `onDestroy` now fires per component instance inside loops: callbacks
  registered by a loop clone's instance run when that clone is replaced
  (list re-render drops its scope), not only on page navigation. Page and
  layout scopes keep their existing semantics.
- The shared runtime asset tag now rides in <head> instead of <body>:
  body swaps were removing and re-appending it on every navigation,
  re-executing the runtime into a fresh instance that raced the inline
  block's evaluation (registrations and flushes landing in different
  instances — loop items and search results stayed unpainted after
  client-side navigation). It now executes exactly once per document
  load. The navigation runtime also flushes on the next frame after a
  swap and falls back to applying directly if a view transition stalls
  without invoking its callback, so URL and DOM can never disagree.
- Client-side navigation no longer leaves the previous document's
  bindings registered: each script block now starts by resetting the
  runtime's registries, so layout state (search query/results, tutorial
  progress) always comes from the current document's scripts instead of
  stale closures flushed alongside them.
  mid-flush are applied in a second pass of the same flush now, so search
  results and loop items paint on the first pass after navigation too.
- Hardening from the first load measurements: worker pools now dispatch
  per request (a keep-alive connection no longer parks a worker thread,
  which had starved queued connections for up to 30 s in local load
  tests — 400 requests at concurrency 20 now run at p95 ≈ 25 ms with no
  timeouts); `ns dev` closes connections idle for 30 s. Postgres
  connections cache prepared statements per connection (evicted and
  retried on server errors). The SQLite engine snapshots only the
  written table per statement (structural clone; full snapshot when
  triggers/FKs participate) instead of deep-cloning the whole store,
  with `NORSA_SQLITE_TIMING=1` reporting the clone/encode split.
  `benchmarks/load.py` adds concurrent percentile load measurement.
- API routes gain `$verify.hmac`: 1 when the `x-signature` (or
  `x-hub-signature-256`) header is the hex HMAC-SHA256 of the raw body
  under `NORSA_SIGNING_SECRET`, for webhook receivers; fail-closed.
- Scale pass over the servers and database layer, no syntax changes:
  Postgres connections are pooled (`DB_POOL`, default 8) and each query's
  protocol messages are written in one coalesced write (a local query
  round trip through the dev server measured ~44 ms → ~2 ms); `dev` and
  `serve` run on bounded worker pools instead of a thread per connection;
  `ns build` renders routes in parallel. SQLite commits now rewrite only
  changed pages through a subset rollback journal (crash recovery
  included), backup copies are taken at most once per 30 s, and the
  engine's per-write store clone/re-encode runs on a fast allocator
  (~29 ms → ~7 ms per insert at 316 rows locally).
- Transactions and migrations: `tx(fn)` in page scripts groups `query()`
  calls into one atomic transaction (all commit, or all roll back), and
  `migrations/*.sql` schema files apply in order at `ns dev`/`ns serve`
  startup or via the new `ns db:migrate`, each in a transaction and
  recorded with a checksum in `norsa_migrations` (editing an applied
  migration is an error). `ns init db` scaffolds the folder.
- Auth endpoints speak JSON on request: sign-in/sign-up with
  `Accept: application/json` answer `{ok:false,error}` (401 for bad
  credentials) or `{ok:true,redirect}` with the session cookie, so forms
  can show "wrong username or password" inline without reloading. The
  demo page written by `ns init auth` submits this way out of the box.
- Declarative JSON API routes (planned for 0.2.0): `<norsa:api>` blocks under
  `src/api/**` declare method + SQL endpoints answered directly as JSON —
  no page involved. Parameters bind from `$slug`, `$query.*`, `$body.*`,
  `$user.username`, and `$header.*`; `+` folders require a session (401
  JSON). 200/201/204 semantics, 405 with `Allow`, JSON errors throughout.

## 0.1.1

- Scoped `onDestroy(fn)` teardown hooks: registrations from a page script
  fire before client-side navigation swaps the body; registrations from a
  layout script fire only on unload (layouts persist across navigations
  while their scripts re-evaluate). Clear timers, sockets, and listeners
  there instead of leaking them across navigations.
- Server pre-rendering of static bindings: text, title, and attribute
  bindings the compiler can prove static (literals, literal-initialized
  variables, seeded `__norsaData` paths) ship filled in the HTML, `{#if}`
  branches pre-decide, and `{#each}` over static arrays ships pre-filled
  clones for first paint and no-JS readers. Anything unevaluable keeps
  client-side rendering; no syntax change.
- The shared bindings runtime ships as one content-hashed asset
  (`/_norsa.<hash>.js`, immutable caching) instead of inline in every
  page; client navigation now uses HTTP caching and hover prefetch.
- Postgres parameters encode booleans as `1`/`0` (accepted for both
  boolean and integer columns) instead of `true`/`false` text, which
  Postgres rejects for integer parameters.
- `ns upgrade` falls back to `fetch(1)` where `curl` is absent, and the
  install scripts verify downloads against the published
  `dist/checksums.txt` before installing.
- `ns upgrade` falls back to `fetch(1)` where `curl` is absent (FreeBSD),
  and the install scripts verify the downloaded archive against the
  published `dist/checksums.txt` before installing.

## 0.1.0

First feature milestone since 0.0.9. Still pre-1.0: breaking changes may
land in later 0.x releases.

### Features

- `<norsa:data>` server data blocks: read-only SELECTs that run at render
  time (layouts first, page wins), seeded into the browser as
  `__norsaData.<name>.rows`. Supports `$slug` and `$user.username`
  parameters, bound server-side. Writes stay with `query()`/form actions.
- WebSocket rooms: `ws(path, onMessage, onStatus?)` joins `/_norsa/ws/<room>`
  on the dev/production server; sends are broadcast to the room (sender
  included), objects travel as JSON, reconnects back off automatically.
- Site-wide search on the docs site (Ctrl/Cmd+K over a generated index).

### Performance

- Component resolution no longer walks `src/` per instance: a process-wide
  name→path index (directory-mtime fingerprint) serves lookups.
- Parsed component analysis (props, declarations, exports) is cached per
  distinct (script, markup) pair instead of re-parsed per instance.
  Together: docs-site dev renders 414 ms → ~107 ms, full build 25.7 s → 9.7 s.
- Hot-reload poll answers from a stat-only dependency identity instead of
  re-rendering the page every 300 ms (idle CPU per tab ~40% → ~0).
- `flush()` is now also a global, like `goto`/`ws`/`query`.

### Fixes

- SQLite encode: the schema b-tree root (page 1) now splits into leaves
  under an interior page instead of failing every write with
  `PageOverflow` once the schema outgrows one page.
- `ws()` sends made before the socket opens are queued and flushed on open.
- Dev toolbar database/server status is live: re-probed per render and
  carried by the poll; server connect/stop/back and database lost/restored
  transitions log to the DevTools console and the Log tab.

### Known limitations

- Components cannot yet take loop variables as props inside `{#each}`
  (expansion happens before loop scope exists).
- No `onDestroy` teardown hook; no transactions, connection pooling, or
  migration runner in the framework.
- SQLite writes rewrite the whole database image; plan data sizes
  accordingly.
