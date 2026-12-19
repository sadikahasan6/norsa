<!-- Generated from site/src/pages/docs/benchmarks/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Benchmarks

Norsa against Axum, Django, SvelteKit (on Bun), Ziex, and Laravel for Rust. Every framework serves the same two endpoints — `/plaintext` (“Hello, World!”) and `/html` (a 10-item list rendered through the framework) — measured production-style on loopback. Full methodology, raw runs, and reproduction steps live in `bench/` in the repository.

## Results

Session `clean-httpz-20261219`: median of 3 runs (2 load-generator worker threads, 50 connections, 10 s each, autocannon). 30 successful runs, zero errors. Norsa uses the current standalone server from the 0.1.5 tree (`production.serve` on the vendored `src/httpz` event loop and worker pool, about 28 MB, 28,682,888 B). It is about 12% below Ziex on both `/plaintext` and `/html`. Django was skipped because its bench venv is stale on this machine.

- Place — Framework — Endpoint — Median req/s — Avg latency — p99 latency — Bytes/resp

- 1st — ziex — /plaintext — 29,093 — 1.28 ms — 5.00 ms — 70
- 2nd — axum — /plaintext — 27,064 — 1.38 ms — 5.00 ms — 130
- 3rd — norsa — /plaintext — 25,669 — 1.45 ms — 5.00 ms — 490
- 4th — sveltekit — /plaintext — 4,365 — 10.96 ms — 30.00 ms — 136
- 5th — laravel — /plaintext — 3,250 — 14.86 ms — 46.00 ms — 1,078
- 1st — ziex — /html — 26,893 — 1.40 ms — 5.00 ms — 287
- 2nd — axum — /html — 26,752 — 1.40 ms — 6.00 ms — 387
- 3rd — norsa — /html — 23,723 — 1.60 ms — 7.00 ms — 843
- 4th — laravel — /html — 2,146 — 22.81 ms — 93.00 ms — 1,336
- 5th — sveltekit — /html — 1,882 — 26.13 ms — 55.00 ms — 4,201

## When and where
- Run (this page): session `clean-httpz-20261219`, 2026-12-19 08:45 (+06:00), clean machine, full suite except Django (stale bench venv). Raw files live in one isolated session folder, the harness refuses a busy port and checks the server process, both endpoints are warmed up, and each binary’s SHA-256 is recorded.
- Where: loopback (127.0.0.1) on the maintainer’s machine — Intel Core i5-3230M (2 cores / 4 threads) @ 2.6 GHz, 7 GiB RAM, CachyOS Linux 7.3.9 (x86_64). The load generator shares the same 4 threads with the server under test, so absolute numbers are relative.

## Versions and sizes

- Framework — Version built — Server binary — Notes

- Norsa — 0.1.5 tree — 28,682,888 B — ReleaseFast, native linux x86_64 standalone (production.serve on vendored src/httpz); Zig 0.17.1
- Axum — 0.8.9 (Tokio 1.54.2, Hyper 1.13.1) — 1,844,728 B — Release build; Rust 1.100.1
- Django — 5.2.20 — — (interpreter) — Gunicorn 27.0.1 sync 2×2; Python 3.14.10 (not measured: stale venv)
- SvelteKit — 3.5.2 — — (interpreter) — adapter-node build on Bun 1.4.5
- Ziex — 0.2.0-dev — 16,544,568 B — Release-fast bundle; SQLite/KV features compiled in
- Laravel Rust — framework 0.3.0 — 40,837,816 B — Release build; SQLite, memory session/cache

Toolchains: Zig 0.17.1 · Rust 1.100.1 · Node v26.15.0 (autocannon 8.0.0) · Bun 1.4.5 · Python 3.14.10.

## Methodology
- Load: autocannon 8.0.0, 2 load-generator worker threads (`-w 2`), 50 connections, 10 s per run, 3 runs per endpoint, median reported; both endpoints warmed up (10 connections, 2 s). A single autocannon process caps near 17k req/s on this 4-thread host, so 2 workers keep the load generator above the servers. Sessions are isolated under `results/raw/<session>/`; the summary reads only one session.
- Norsa: standalone server binary built from the current tree (ReleaseFast, 28,682,888 B), serving `dist/` from memory via `production.serve` on the vendored `src/httpz` event loop and worker pool. Security headers and the HTML CSRF cookie are kept; dynamic routes render per request.
- Axum: release binary, multi-thread Tokio runtime.
- Django: Gunicorn sync workers (2 × 2 threads), `DEBUG=False`.
- SvelteKit: adapter-node build executed on the Bun runtime.
- Ziex: release-fast bundle binary (template defaults).
- Laravel Rust: release skeleton build on SQLite with in-memory session/cache drivers; plain handlers, no frontend build.

## Reading the numbers
- `/plaintext` mostly measures framework + HTTP-stack overhead per request; `/html` adds template/render work.
- Bytes/resp counts headers (autocannon throughput). Norsa’s larger response size comes from security headers and a CSRF cookie on HTML; the other bare handlers send minimal headers.
- Norsa and Ziex both use the vendored httpz stack with similar settings (one event-loop worker and 4 request-pool threads). Norsa’s server CPU per request measured at or below Ziex’s (about 18.2 µs vs 18.3 µs on `/plaintext`, and 21.6 µs vs 25.1 µs on `/html` in a short paired diagnostic). Raising the load generator to 4 workers and 100 connections narrowed the gap to about 5% (39,144 vs 41,202 req/s on `/plaintext`), so the 2-worker session gap is mostly response-size parsing in the shared load generator: Norsa keeps its security headers (about 420 extra bytes per `/plaintext` response and 556 on `/html`).
- Rank is per endpoint by median req/s (1st = highest). Absolute numbers vary by machine/load and run-to-run spread is reported in the session summary; treat comparisons as relative.

[← Development toolbar](/docs/devtools) [Production →](/docs/production)
