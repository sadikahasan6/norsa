# Benchmarks

Norsa against Axum, Django, SvelteKit (on Bun), Ziex, and Laravel for Rust.
Every framework serves the same two endpoints:

- `GET /plaintext` — body `Hello, World!` (13 bytes where the framework allows a bare response)
- `GET /html` — a small HTML document rendering a list of 10 items (`Item 1` … `Item 10`) through the framework's normal rendering path

## Methodology

- **Machine:** Intel Core i5-3230M (4 threads) @ 2.6 GHz, 7 GB RAM, Linux x86_64. Load generator runs on the same machine, so absolute numbers are modest; treat comparisons as relative.
- **Server configs (production-style):**
  - Norsa: standalone server binary from `ns build --binary` (ReleaseSmall), per-request rendering from `dist/` sources.
  - Axum: `cargo build --release` binary (Tokio multi-thread runtime, Axum 0.8).
  - Django: Gunicorn sync workers (2 workers × 2 threads), `DEBUG=False`.
  - SvelteKit: `adapter-node` build executed on the **Bun** runtime (`bun build/index.js`). `svelte-adapter-bun` 1.0.2 is incompatible with SvelteKit 3's builder API, hence adapter-node on Bun.
  - Ziex: `zig build --release=fast` + `zig build zx -- bundle` binary (template defaults: SQLite/KV features enabled).
  - Laravel Rust: skeleton `cargo build --release` (pinned commit, see `laravel-rust/setup.sh`), switched to SQLite with in-memory session/cache drivers (0.3.0's database session driver rejects SQLite, which otherwise 500s every request); serves on its default port 8000; routes added are plain handlers, no Inertia/frontend build involved.
- **Load:** [autocannon](https://github.com/mcollina/autocannon) (Node), 50 connections, 10 s per run, 3 runs per endpoint, median reported. Warmup run before measuring. Raw JSON in `results/raw/` (gitignored).
- **Response bytes** are reported per endpoint — frameworks differ inherently (Norsa always emits a full document with its navigation runtime; Axum/Django/SvelteKit plaintext is a bare 13-byte body). Throughput comparisons should be read together with bytes moved.
- Reproduce: build each app (below), then `./run.sh [framework ...]`, then `python3 summarize.py`.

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

Median of 3 runs (50 connections, 10 s each), autocannon. Zero errors in all 72 runs.

| Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |
|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|
| norsa | /plaintext | 18,599 | 2.21 | 5.00 | 6,384 | 0 |
| norsa | /html | 16,308 | 2.55 | 6.00 | 16,950 | 0 |
| axum | /plaintext | 23,294 | 1.61 | 4.00 | 130 | 0 |
| axum | /html | 23,184 | 1.62 | 4.00 | 387 | 0 |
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

- `/plaintext` mostly measures framework + HTTP-stack overhead per request.
- `/html` adds template/render work.
- Norsa renders from source files per request (routing → page/layer/component composition → bindings) — that composition work is the app's cost center, and its dev-mode timings waterfall shows exactly where it goes. Static `ns build --static` output removes it entirely by pre-rendering.
- Binary sizes (`ls -l` per build): Norsa standalone server 1.80 MB; Axum 1.87 MB; Ziex `ziex_app` 16.5 MB (SQLite/KV features compiled in); Laravel Rust skeleton 40.8 MB (full framework + auth/queues/notifications). Django and SvelteKit-on-Bun run on their language runtimes and have no comparable single binary.
- Norsa's per-response bytes are dominated by the client runtimes shipped inline in every document head: the navigation runtime (~5.8 KB, always) plus the bindings runtime (~10 KB, only on pages that actually use bindings or scripts — binding-free pages skip it, which is why `/plaintext` dropped from 16.6 KB to 6.1 KB identity). The production server also gzips compressible bodies when the client sends `Accept-Encoding: gzip` (the 6.1 KB plaintext response goes out as 2,207 bytes); autocannon does not send that header, so the table's bytes are identity sizes. Gzipped variants are precomputed once (bundle assets at startup, dynamic entries on first render) and served from memory, so a gzip response costs the same per-request CPU as identity — verified sequentially; autocannon's own gunzip is what makes gzip look slower in-process on this shared CPU. Its server re-reads and re-composes sources per request, which is exactly the work the dev toolbar's Timers waterfall itemizes; a pre-rendered `ns build --static` site removes that cost by serving files.
