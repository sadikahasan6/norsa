# Benchmarks

Norsa against Axum, Django, SvelteKit (on Bun), Ziex, and Laravel for Rust.
Every framework serves the same two endpoints:

- `GET /plaintext` — bare body `Hello, World!` (13 bytes, `text/plain`)
- `GET /html` — bare 270-byte HTML document with a list of 10 items (`Item 1` … `Item 10`), with no scripts

## Methodology

- **Machine:** Intel Core i5-3230M (2 cores / 4 threads) @ 2.6 GHz, 7 GiB RAM, CachyOS Linux (kernel 7.3.7-2-cachyos, x86_64), maintainer's home machine. All traffic is loopback (127.0.0.1); the load generator runs on the same host and shares its 4 threads with the server under test, so absolute numbers are modest and comparisons are relative.
- **Server configs (production-style):**
  - Norsa: standalone server binary from `ns build --binary` (ReleaseSmall), serving the prebuilt bare bundle from memory; documents with no markup are served as `text/plain`.
  - Axum: `cargo build --release` binary (Tokio multi-thread runtime, Axum 0.8).
  - Django: Gunicorn sync workers (2 workers × 2 threads), `DEBUG=False`.
  - SvelteKit: `adapter-node` build executed on the **Bun** runtime (`bun build/index.js`). `svelte-adapter-bun` 1.0.2 is incompatible with SvelteKit 3's builder API, hence adapter-node on Bun.
  - Ziex: `zig build --release=fast` + `zig build zx -- bundle` binary (template defaults: SQLite/KV features enabled).
  - Laravel Rust: skeleton `cargo build --release` (pinned commit, see `laravel-rust/setup.sh`), switched to SQLite with in-memory session/cache drivers (0.3.0's database session driver rejects SQLite, which otherwise 500s every request); serves on its default port 8000; routes added are plain handlers, no Inertia/frontend build involved.
- **Load:** [autocannon](https://github.com/mcollina/autocannon) 8.0.0 on Node v26.15.0, 50 connections, 10 s per run, 3 runs per endpoint, median reported. Warmup run before measuring. Raw JSON in `results/raw/` (gitignored locally; medians are committed in `results/summary.md`).
- **Response bytes** are reported per endpoint. Norsa and Axum serve identical bare bodies (13 B plaintext, 270 B HTML) with no scripts. Their Bytes/resp difference is headers: Norsa sends security headers and a CSRF cookie on HTML.
- Reproduce: build each app (below), then `./run.sh [framework ...]`, then `python3 summarize.py`.

## Provenance (when, where, versions)

- **Run A (full suite):** 2026-12-13 23:45 – 2026-12-14 00:06 local time (+06:00), clean machine (no other servers running; earlier contaminated attempts with leaked servers were discarded).
- **Run B (Norsa only, after the precompression change):** 2026-12-14 ~00:20 (+06:00). Only the two Norsa rows come from Run B; everything else is Run A.
- **Run C (Norsa + Axum bare-payload rerun):** 2026-12-16, same machine. Both apps serve identical script-free bodies. Another Cargo build shared the 4 CPU threads during this run, so absolute req/s are lower and latency higher than Run A; both servers ran under the same load.
- **Where:** loopback on the machine above; client and server share the same 4 hardware threads.

| Framework | Version built | Server binary (bytes) | Notes |
|-----------|---------------|----------------------:|-------|
| Norsa | 0.1.1 tree (Run C) | 2,029,008 | ReleaseSmall, linux-musl x86_64 standalone; toolchains: Zig 0.17.1 |
| Axum | 0.8.9 (Tokio 1.54.2, Hyper 1.13.1) | 1,844,728 | `cargo build --release`; Rust 1.100.1 |
| Django | 5.2.20 | — (interpreter) | Gunicorn 27.0.1, sync 2 workers × 2 threads; Python 3.14.10 |
| SvelteKit | 3.5.2 | — (interpreter) | adapter-node build run on Bun 1.4.5 |
| Ziex | 0.2.0-dev (`ziex-dev/ziex@6f466c4`) | 16,544,568 | `--release=fast` bundle; SQLite/KV features compiled in |
| Laravel Rust | framework 0.3.0, skeleton @ `dba6abd` | 40,837,816 | release build; SQLite feature, memory session/cache (see Methodology) |

Toolchains: Zig 0.17.1 · Rust 1.100.1 · Node v26.15.0 · Bun 1.4.5 · Python 3.14.10.

## Setup per framework

```bash
# Norsa (binary already produced by: cd norsa && ../../zig-out/bin/ns build --binary)
# Axum
cargo build --release --manifest-path axum/Cargo.toml
# Django
python3 -m venv django/.venv && django/.venv/bin/pip install -r django/requirements.txt
# SvelteKit
cd sveltekit && bun install && bun run build
# Ziex
cd ziex && zig build --release=fast && zig build zx -- bundle
# Laravel Rust (pinned skeleton + bench patches, then a long release build)
./laravel-rust/setup.sh && cargo build --release --manifest-path laravel-rust-app/Cargo.toml
```

Generated projects, vendored dependencies, and build outputs are covered by the root `.gitignore` (`bench/**/node_modules/`, `target/`, `.venv/`, `build/`, `bundle/`, `zig-out/`, the Laravel skeleton checkout, raw results, …). Sources needed to rebuild are tracked.

## Results

Median of 3 runs (50 connections, 10 s each), autocannon. Zero errors in all 72 runs. Norsa and Axum rows are Run C (bare payloads); other rows are Run A (see Provenance).

| Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |
|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|
| norsa | /plaintext | 5,405 | 8.79 | 52.00 | 492 | 0 |
| norsa | /html | 4,836 | 9.95 | 71.00 | 845 | 0 |
| axum | /plaintext | 4,102 | 11.71 | 69.00 | 130 | 0 |
| axum | /html | 3,836 | 12.79 | 85.00 | 387 | 0 |
| django | /plaintext | 2,199 | 22.21 | 42.00 | 189 | 0 |
| django | /html | 1,521 | 32.32 | 43.00 | 517 | 0 |
| sveltekit | /plaintext | 6,389 | 7.34 | 18.00 | 136 | 0 |
| sveltekit | /html | 2,577 | 18.89 | 36.00 | 4,201 | 0 |
| ziex | /plaintext | 18,859 | 2.17 | 5.00 | 70 | 0 |
| ziex | /html | 22,533 | 1.76 | 4.00 | 287 | 0 |
| laravel | /plaintext | 3,705 | 12.99 | 40.00 | 1,078 | 0 |
| laravel | /html | 2,232 | 21.85 | 72.00 | 1,336 | 0 |

Norsa rows re-measured after the precompression change (other rows are from
the full clean-machine run). Run-to-run spread (min–max req/s): most pairs
are tight (±5%) on a clean machine; laravel /plaintext (2.9k–5.3k) and
ziex /plaintext (18.4k–23.5k) vary most on this shared, throttling-prone CPU. Bytes/resp counts headers
(autocannon throughput), which is why bare-text endpoints show ~70–190
bytes. Previous runs on a contaminated machine (leaked servers from the
harness's own subshell kills) read lower for axum /html and django; the
harness now `exec`s servers so cleanup actually reaps them.

## Reading the numbers

- `/plaintext` measures framework and HTTP-stack overhead with an identical 13-byte body.
- `/html` measures the same overhead with an identical 270-byte HTML body.
- Norsa's two benchmark routes are pre-rendered into `dist/` by `ns build`; the standalone server answers them from memory. Axum builds its response in its handler.
- Norsa's larger Bytes/resp count comes from extra headers: security headers on both endpoints and a CSRF cookie on `/html`.
- Binary sizes are in the Provenance table. Django and SvelteKit-on-Bun run on their language runtimes and have no comparable single binary.
