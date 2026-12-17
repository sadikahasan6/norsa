<!-- Generated from site/src/pages/docs/benchmarks/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Benchmarks

Norsa against Axum, Django, SvelteKit (on Bun), Ziex, and Laravel for Rust. Every framework serves the same two endpoints — `/plaintext` (“Hello, World!”) and `/html` (a 10-item list rendered through the framework) — measured production-style on loopback. Full methodology, raw runs, and reproduction steps live in `bench/` in the repository.

## Results

Median of 3 runs (50 connections, 10 s each, autocannon). 30 successful runs, zero errors. This run used the current httpz-based Norsa build (working tree) rebuilt with `ns build --binary`; Django was skipped because its bench venv was stale on this machine.

- Place — Framework — Endpoint — Median req/s — Avg latency — p99 latency — Bytes/resp

- 1st — ziex — /plaintext — 12,456 — 3.52 ms — 13 ms — 70
- 2nd — axum — /plaintext — 12,358 — 3.53 ms — 10 ms — 130
- 3rd — norsa — /plaintext — 11,173 — 4.00 ms — 13 ms — 202
- 4th — sveltekit — /plaintext — 4,224 — 11.32 ms — 34 ms — 136
- 5th — laravel — /plaintext — 2,170 — 22.98 ms — 83 ms — 1,078
- 1st — ziex — /html — 12,322 — 3.57 ms — 12 ms — 287
- 2nd — norsa — /html — 11,358 — 3.92 ms — 12 ms — 459
- 3rd — axum — /html — 10,931 — 4.06 ms — 13 ms — 387
- 4th — laravel — /html — 2,120 — 23.43 ms — 78 ms — 1,336
- 5th — sveltekit — /html — 1,548 — 31.84 ms — 85 ms — 4,201

## When and where
- Run (this page): 2026-12-17 (+06:00), clean machine, full suite (Django skipped: stale local venv path).
- Where: loopback (127.0.0.1) on the maintainer’s machine — Intel Core i5-3230M (2 cores / 4 threads) @ 2.6 GHz, 7 GiB RAM, CachyOS Linux (x86_64). The load generator shares the same 4 threads with the server under test, so absolute numbers are modest; treat comparisons as relative.

## Versions and sizes

- Framework — Version built — Server binary — Notes

- Norsa — 0.1.4 working tree (httpz) — 5,205,728 B — ReleaseSmall, linux-musl x86_64 standalone; Zig 0.17.1
- Axum — 0.8.9 (Tokio 1.54.2, Hyper 1.13.1) — 1,844,728 B — Release build; Rust 1.100.1
- Django — 5.2.20 — — (interpreter) — Gunicorn 27.0.1 sync 2×2; Python 3.14.10 (not measured this run)
- SvelteKit — 3.5.2 — — (interpreter) — adapter-node build on Bun 1.4.5
- Ziex — 0.2.0-dev — 16,544,568 B — Release-fast bundle; SQLite/KV features compiled in
- Laravel Rust — framework 0.3.0 — 40,837,816 B — Release build; SQLite, memory session/cache

Toolchains: Zig 0.17.1 · Rust 1.100.1 · Node v26.15.0 (autocannon 8.0.0) · Bun 1.4.5 · Python 3.14.10.

## Methodology
- Load: autocannon, 50 connections, 10 s per run, 3 runs per endpoint, median reported; warmup before measuring.
- Norsa: standalone server binary from `ns build --binary` (ReleaseSmall), serving the prebuilt bundle from memory; dynamic routes render per request.
- Axum: release binary, multi-thread Tokio runtime.
- Django: Gunicorn sync workers (2 × 2 threads), `DEBUG=False`.
- SvelteKit: adapter-node build executed on the Bun runtime.
- Ziex: release-fast bundle binary (template defaults).
- Laravel Rust: release skeleton build on SQLite with in-memory session/cache drivers; plain handlers, no frontend build.

## Reading the numbers
- `/plaintext` mostly measures framework + HTTP-stack overhead per request; `/html` adds template/render work.
- Bytes/resp counts headers (autocannon throughput). Norsa’s larger response size comes from security headers and a CSRF cookie on HTML; the other bare handlers send minimal headers.
- Rank is per endpoint by median req/s (1st = highest). Absolute numbers vary by machine/load; treat comparisons as relative.

[← Development toolbar](/docs/devtools) [Production →](/docs/production)
