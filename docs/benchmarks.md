<!-- Generated from site/src/pages/docs/benchmarks/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Benchmarks

Norsa against Axum, Django, SvelteKit (on Bun), Ziex, and Laravel for Rust. Every framework serves the same two endpoints — `/plaintext` (“Hello, World!”) and `/html` (a 10-item list rendered through the framework) — measured production-style on loopback. Full methodology, raw runs, and reproduction steps live in `bench/` in the repository.

## Results

Median of 3 runs (50 connections, 10 s each, autocannon). Zero errors in all 72 runs. Norsa rows are from the later re-run after precompressed responses; all other rows are from the full-suite run.

- Framework — Endpoint — Median req/s — Avg latency — p99 latency — Bytes/resp

- axum — /plaintext — 23,294 — 1.61 ms — 4 ms — 130
- axum — /html — 23,184 — 1.62 ms — 4 ms — 387
- ziex — /plaintext — 18,859 — 2.17 ms — 5 ms — 70
- ziex — /html — 22,533 — 1.76 ms — 4 ms — 287
- norsa — /plaintext — 18,599 — 2.21 ms — 5 ms — 6,384
- norsa — /html — 16,308 — 2.55 ms — 6 ms — 16,950
- sveltekit — /plaintext — 6,389 — 7.34 ms — 18 ms — 136
- sveltekit — /html — 2,577 — 18.89 ms — 36 ms — 4,201
- laravel — /plaintext — 3,705 — 12.99 ms — 40 ms — 1,078
- laravel — /html — 2,232 — 21.85 ms — 72 ms — 1,336
- django — /plaintext — 2,199 — 22.21 ms — 42 ms — 189
- django — /html — 1,521 — 32.32 ms — 43 ms — 517

## When and where
- Run A (full suite): 2026-12-13 23:45 – 2026-12-14 00:06 (+06:00), clean machine.
- Run B (Norsa only, after precompressed responses): 2026-12-14 ~00:20 (+06:00).
- Where: loopback (127.0.0.1) on the maintainer’s machine — Intel Core i5-3230M (2 cores / 4 threads) @ 2.6 GHz, 7 GiB RAM, CachyOS Linux (kernel 7.3.7-2-cachyos, x86_64). The load generator shares the same 4 threads with the server under test, so absolute numbers are modest; treat comparisons as relative.

## Versions and sizes

- Framework — Version built — Server binary — Notes

- Norsa — 0.0.8-dev tree (see repo) — 1,817,896 B (A) / 1,818,944 B (B) — ReleaseSmall, linux-musl x86_64 standalone; Zig 0.17.1
- Axum — 0.8.9 (Tokio 1.54.2, Hyper 1.13.1) — 1,867,840 B — Release build; Rust 1.100.1
- Django — 5.2.20 — — (interpreter) — Gunicorn 27.0.1 sync 2×2; Python 3.14.10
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
- Bytes/resp counts headers (autocannon throughput), which is why bare-text endpoints show ~70–190 bytes. Norsa’s per-response bytes are dominated by the client runtimes shipped inline in every document head: the navigation runtime (~5.8 KB, always) plus the bindings runtime (~10 KB, only on pages that use bindings or scripts — binding-free pages skip it).
- The production server gzips when the client sends `Accept-Encoding: gzip` (the 6.1 KB plaintext response goes out as 2,207 bytes); autocannon does not send that header, so the bench table’s bytes are identity sizes. Gzipped variants are precomputed once — bundle assets at startup, dynamic entries on first render — so a gzip response costs the same per-request CPU as identity.
- Run-to-run spread: most pairs are tight (±5%) on a clean machine; Laravel /plaintext and Ziex /plaintext vary most on this shared, throttling-prone CPU.

[← Development toolbar](/docs/devtools) [Production →](/docs/production)
