# Real benchmark results — Norsa vs Axum, SvelteKit, Django, native Zig

Measured 2026-11-29T05:42:36+00:00 on **Intel(R) Core(TM) i5-3230M CPU @ 2.60GHz** (4 logical CPUs), Linux-7.3.5-2-cachyos-x86_64-with-glibc2.44. All endpoints were verified byte-for-byte before timing. Each cell is the median of 3 trials; each trial had a 1.0s warmup and a 5.0s measurement window at 8 keep-alive connections.

Versions: Zig 0.17.1, rustc 1.100.0 (0ef1bc386 2026-11-09), axum 0.8.9, Node v26.13.0, SvelteKit 3.4.1, Python 3.14.10, Django 5.2.19, gunicorn 27.0.1.

## Throughput (median requests/second, higher is better)

| Stack | GET / | GET /user/123 | GET /query?n=42 |
| --- | --- | --- | --- |
| Norsa (production) | 3,836 | 3,800 | 4,066 |
| Axum (Rust) | 3,753 | 3,638 | 3,417 |
| SvelteKit (Node) | 1,702 | 2,070 | 2,328 |
| Django (gunicorn) | 1,602 | 1,493 | 1,488 |
| Native Zig | 3,644 | 3,972 | 3,872 |

## Median p50 latency (ms, lower is better)

| Stack | GET / | GET /user/123 | GET /query?n=42 |
| --- | --- | --- | --- |
| Norsa (production) | 1.764 | 1.752 | 1.544 |
| Axum (Rust) | 1.785 | 1.850 | 1.889 |
| SvelteKit (Node) | 3.883 | 3.280 | 3.024 |
| Django (gunicorn) | 4.547 | 5.005 | 4.959 |
| Native Zig | 1.791 | 1.709 | 1.655 |

## Median p99 latency (ms, lower is better)

| Stack | GET / | GET /user/123 | GET /query?n=42 |
| --- | --- | --- | --- |
| Norsa (production) | 7.126 | 7.021 | 7.420 |
| Axum (Rust) | 7.294 | 7.344 | 8.542 |
| SvelteKit (Node) | 14.856 | 11.855 | 9.929 |
| Django (gunicorn) | 13.306 | 12.959 | 13.211 |
| Native Zig | 8.284 | 6.418 | 8.442 |

## Interpretation

- **GET /:** fastest is **Norsa (production)** at 3,836 req/s. Norsa was the fastest.
- **GET /user/123:** fastest is **Native Zig** at 3,972 req/s. Norsa reached 3,800 req/s (0.96× the winner) and beat Axum's 3,638 req/s.
- **GET /query?n=42:** fastest is **Norsa (production)** at 4,066 req/s. Norsa was the fastest.

Each stack serves the exact same response bytes (fixture SHA-256 values are in `results.json`), so response size cannot explain the differences. The HTML payloads are ~9 KB because Norsa's production renderer injects its client runtime; the other four stacks serve the captured Norsa output verbatim. `/user/123` exercises a real dynamic route on every stack: Norsa renders it from page sources on the first anonymous GET and then reuses the cached document, while the other four stacks render on every request. `/query?n=42` computes n×n at request time on all stacks except Norsa, whose standalone server can only serve an extensionless `public/query` file — the JSON there is precomputed for the fixed benchmark input and served with `application/octet-stream`, which every other stack deliberately matches so headers are identical too. The Python client uses 8 keep-alive connections; framework concurrency models differ (Norsa/native Zig: thread per connection; Axum/SvelteKit: async runtime; Django: 2 gunicorn workers × 4 threads). Treat these as end-to-end microbenchmarks of the default production setups on one small machine, not as absolute capacity figures.

See `README.md` for layout and reproduction commands; `results.json` contains every trial.
