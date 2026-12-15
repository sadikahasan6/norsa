# Changelog

## 0.1.3

- Fixed bindings writing to detached nodes after client-side navigation:
  the runtime's element cache was never invalidated when the body swap
  replaced the document, so layout bindings (and any re-registered marker
  ids) kept writing into the previous document's tree. `lookup` now
  re-queries when the cached node is disconnected.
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
- The shared runtime asset tag now rides in <head> instead of <body>:
  body swaps were removing and re-appending it on every navigation,
  re-executing the runtime into a fresh instance that raced the new
  document's script evaluation (registrations and flushes landing in
  different instances — loop items and search results stayed unpainted
  after navigation). It now executes exactly once per load. The
  navigation runtime also flushes on the next frame after a swap and
  falls back to applying directly if a view transition stalls without
  invoking its callback, so URL and DOM can never disagree.

## 0.1.2

- Security fix: a request with no body stopped the server in optimized
  builds. `POST /_norsa/auth/signin` (or `/signup`, `/signout`) with no
  body — one unauthenticated `curl` — segfaulted the process, because the
  body reader used std's shared `ending` reader and even a zero-byte read
  writes its seek field, which is read-only outside Debug builds. The
  reader now returns an empty body without touching the request reader.
- Static builds with a `--base` no longer rewrite path strings inside
  scripts. `rewriteBaseAlloc` now restates only `href=`/`src=`/`action=`
  attributes and CSS `url()`; `goto()`/`redirect()` add the base at
  runtime instead (from the runtime asset's own URL). A script that
  joined or compared paths — the site search's
  `base + "/search-index.json"`, a `path.indexOf("/docs")` — had its
  literals rewritten to `/base/…`, producing `/base/base/…` and silent
  404s on sub-path sites.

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
