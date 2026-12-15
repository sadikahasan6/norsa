# Changelog

## Unreleased

- Scoped `onDestroy(fn)` teardown hooks: registrations from a page script
  fire before client-side navigation swaps the body; registrations from a
  layout script fire only on unload (layouts persist across navigations
  while their scripts re-evaluate). Clear timers, sockets, and listeners
  there instead of leaking them across navigations.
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
