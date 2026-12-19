# Benchmarks

Norsa against Axum, Django, SvelteKit (on Bun), Ziex, and Laravel for Rust.
Every framework serves the same two endpoints:

- `GET /plaintext` — bare body `Hello, World!` (13 bytes, `text/plain`)
- `GET /html` — bare 270-byte HTML document with a list of 10 items (`Item 1` … `Item 10`), with no scripts

## Benchmark server

Publishable numbers should come from a dedicated machine, not the maintainer's laptop:

- at least 8 physical cores (16+ preferred) and 16 GiB RAM, with nothing else running: no editor, builds, containers, or browser;
- loopback load generation is acceptable at that size; a second host for autocannon is better still;
- `run.sh` records the CPU model, core count, memory and load average in `session-meta.txt`, and warns when it sees fewer than 8 CPUs or a non-idle load average. On a shared or small machine treat results as relative only.

All six frameworks are covered by the default target list (`norsa axum django sveltekit ziex laravel`); a framework whose binary/build is missing is skipped with the command that builds it, and the rest still run.

## Methodology

- **Machine:** Intel Core i5-3230M (2 cores / 4 threads) @ 2.6 GHz, 7 GiB RAM, CachyOS Linux (kernel 7.3.9-1-cachyos, x86_64), maintainer's home machine. All traffic is loopback (127.0.0.1); the load generator runs on the same host and shares its 4 threads with the server under test, so absolute numbers are relative.
- **Server configs (production-style):**
  - Norsa: standalone server binary built from the current tree (ReleaseFast, ~28 MB host build), serving the prebuilt bare bundle from memory through `production.serve` on the vendored `src/httpz` event loop and worker pool; documents with no markup are served as `text/plain`. The binary serves the same security headers as `ns serve` and issues a CSRF cookie on HTML.
  - Axum: `cargo build --release` binary (Tokio multi-thread runtime, Axum 0.8).
  - Django: Gunicorn sync workers (2 workers × 2 threads), `DEBUG=False`. Not measured in the clean session below: the local venv's `gunicorn` launcher points to a missing Python path, so the harness refused to run it.
  - SvelteKit: `adapter-node` build executed on the **Bun** runtime (`bun build/index.js`). `svelte-adapter-bun` 1.0.2 is incompatible with SvelteKit 3's builder API, hence adapter-node on Bun.
  - Ziex: `zig build --release=fast` + `zig build zx -- bundle` binary (template defaults: SQLite/KV features enabled; 4 request-pool threads).
  - Laravel Rust: skeleton `cargo build --release` (pinned commit, see `laravel-rust/setup.sh`), switched to SQLite with in-memory session/cache drivers (0.3.0's database session driver rejects SQLite, which otherwise 500s every request); serves on its default port 8000; routes added are plain handlers, no Inertia/frontend build involved.
- **Load:** [autocannon](https://github.com/mcollina/autocannon) 8.0.0 on Node v26.15.0, **2 load-generator worker threads** (`-w 2`), 50 connections, 10 s per run, 3 runs per endpoint, median reported. Both endpoints are warmed up (10 connections, 2 s each) before measuring. A single autocannon process saturates around 17k req/s on this 4-thread machine and becomes the bottleneck; `-w 2` raises that ceiling so the server is measured instead of the client. The worker count is recorded in `session-meta.txt` and can be set with `LOADGEN_WORKERS`.
- **Response bytes** are reported per endpoint. Norsa and Axum serve identical bare bodies (13 B plaintext, 270 B HTML) with no scripts. Their Bytes/resp difference is headers: Norsa sends security headers on both endpoints and a CSRF cookie on HTML.
- **Accuracy guards:** `run.sh` uses one folder per session (`results/raw/<session>/`), refuses to start a framework when its port is already answering (so a stale server can never answer the load), checks the server process is still alive while waiting for it, traps Ctrl+C/EXIT to reap the server, warms both endpoints, and records host/tool/load settings plus each server binary's size and SHA-256. `summarize.py` reads exactly one session (argument or `BENCH_SESSION`, else newest), so old JSON files cannot leak into a median, and prints the min–max run spread.
- Reproduce: build each app (below), then `DRY_RUN=1 ./run.sh` to check the host and which frameworks are ready, `./run.sh [framework ...]` to measure, and `BENCH_SESSION=<session> python3 summarize.py` to summarize.

## Provenance (when, where, versions)

- **Session `clean-httpz-20261219`:** 2026-12-19 08:45 (+06:00), same machine, no other servers or builds running. `norsa`, `axum`, `sveltekit`, `ziex`, `laravel` all completed 3 runs per endpoint with 0 errors (30 runs). Django failed to start because its bench venv is stale (missing interpreter path).
- **Where:** loopback on the machine above; client and server share the same 4 hardware threads.
- Earlier raw files from mixed dates and single-process autocannon were discarded from the summary; results now come from one isolated session.

| Framework | Version built | Server binary (bytes) | Notes |
|-----------|---------------|----------------------:|-------|
| Norsa | 0.1.5 tree | ~28 MB | ReleaseFast, native linux x86_64 standalone (`production.serve` on vendored `src/httpz`); Zig 0.17.1 |
| Axum | 0.8.9 (Tokio 1.54.2, Hyper 1.13.1) | 1,844,728 | `cargo build --release`; Rust 1.100.1 |
| Django | 5.2.20 | — (interpreter) | Gunicorn 27.0.1, sync 2 workers × 2 threads; Python 3.14.10; not measured (stale venv) |
| SvelteKit | 3.5.2 | — (interpreter) | adapter-node build run on Bun 1.4.5 |
| Ziex | 0.2.0-dev (`ziex-dev/ziex@6f466c4`) | 16,544,568 | `--release=fast` bundle; SQLite/KV features compiled in |
| Laravel Rust | framework 0.3.0, skeleton @ `dba6abd` | 40,837,816 | release build; SQLite feature, memory session/cache |

Toolchains: Zig 0.17.1 · Rust 1.100.1 · Node v26.15.0 · Bun 1.4.5 · Python 3.14.10.

## Setup per framework

```bash
# Norsa: build standalone server and copy it beside the bench app
zig build
cp zig-out/bin/norsa-server bench/norsa/norsa-server
# (rebuild bench/norsa/dist after page changes: cd bench/norsa && ../../zig-out/bin/ns build)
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

Generated projects, vendored dependencies, and build outputs are covered by the root `.gitignore` (`bench/**/node_modules/`, `target/`, `.venv/`, `build/`, `bundle/`, `zig-out/`, the Laravel skeleton checkout, raw results, …). Sources needed to rebuild are tracked. Raw JSON lives under `bench/results/raw/<session>/` (ignored); the medians are committed in `bench/results/summary.md`.

## Results

Session `clean-httpz-20261219`: median of 3 runs (2 loadgen workers, 50 connections, 10 s each), autocannon. 0 errors in all 30 runs; Django is omitted because its stale venv failed to start. Norsa is about 12% below Ziex on both `/plaintext` and `/html`.

| Place | Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |
|------:|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|
| 1st | ziex | /plaintext | 29,093 | 1.28 | 5.00 | 70 | 0 |
| 2nd | axum | /plaintext | 27,064 | 1.38 | 5.00 | 130 | 0 |
| 3rd | norsa | /plaintext | 25,669 | 1.45 | 5.00 | 490 | 0 |
| 4th | sveltekit | /plaintext | 4,365 | 10.96 | 30.00 | 136 | 0 |
| 5th | laravel | /plaintext | 3,250 | 14.86 | 46.00 | 1,078 | 0 |
| 1st | ziex | /html | 26,893 | 1.40 | 5.00 | 287 | 0 |
| 2nd | axum | /html | 26,752 | 1.40 | 6.00 | 387 | 0 |
| 3rd | norsa | /html | 23,723 | 1.60 | 7.00 | 843 | 0 |
| 4th | laravel | /html | 2,146 | 22.81 | 93.00 | 1,336 | 0 |
| 5th | sveltekit | /html | 1,882 | 26.13 | 55.00 | 4,201 | 0 |

Run-to-run spread (min–max in each session's `summary.md`) is mostly 1–5% of the median for norsa, ziex, and axum on this shared CPU; norsa /plaintext was 4.5% and /html 4.0%. Laravel had wider swings in this session (53% on /plaintext, 16% on /html).

## Reading the numbers

- `/plaintext` measures framework and HTTP-stack overhead with an identical 13-byte body.
- `/html` measures the same overhead with an identical 270-byte HTML body. Norsa also issues a CSRF cookie and scans cookies on HTML pages; that costs a few percent at most.
- Norsa's two benchmark routes are pre-rendered into `dist/` by `ns build`; the standalone server answers them from memory. Axum builds its response in its handler.
- Norsa's larger Bytes/resp count comes from extra headers: security headers on both endpoints and a CSRF cookie on `/html`. Ziex and Axum send minimal headers, so their responses cost the client less to parse.
- Norsa and Ziex now use the same vendored httpz stack and similar settings: one event-loop worker, 4 request-pool threads, and a prebuilt static response path. Norsa's server CPU per request measured at or below Ziex's (about 18.2 µs vs 18.3 µs on `/plaintext`, and 21.6 µs vs 25.1 µs on `/html` in a short paired diagnostic). In that diagnostic, raising the load generator to 4 workers and 100 connections narrowed the gap to about 5% (39,144 vs 41,202 req/s on `/plaintext`), which points to response-size parsing in the shared 2-worker load generator rather than server headroom. Norsa keeps its security headers (about 420 extra bytes per `/plaintext` response and 556 on `/html`).
- Binary sizes are in the Provenance table. Django and SvelteKit-on-Bun run on their language runtimes and have no comparable single binary.
