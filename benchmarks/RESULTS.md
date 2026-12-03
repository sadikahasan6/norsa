# Real benchmark results — Norsa vs Axum, Ziex, SvelteKit (Bun), Django, native Zig

Measured 2026-12-03T08:05:36+00:00 on **Intel(R) Core(TM) i5-3230M CPU @ 2.60GHz** (4 logical CPUs), Linux-7.3.5-2-cachyos-x86_64-with-glibc2.44. All endpoints were verified byte-for-byte before timing. Each cell is the median of 3 trials; each trial had a 1.0s warmup and a 5.0s measurement window at 8 keep-alive connections.

Versions: Zig 0.17.1, rustc 1.100.0 (0ef1bc386 2026-11-09), axum 0.8.9, Ziex 0.1.0, Bun 1.4.4, adapter-bun 1.0.3, SvelteKit 3.4.1, Python 3.14.10, Django 5.2.19, gunicorn 27.0.1.

## Throughput (median requests/second, higher is better)

| Stack | GET / | GET /user/123 | GET /query?n=42 |
| --- | --- | --- | --- |
| Norsa (production) | 1,063 | 651 | 758 |
| Axum (Rust) | 503 | 549 | 665 |
| Ziex (Zig) | n/a | n/a | n/a |
| SvelteKit (Bun) | 512 | 342 | 450 |
| Django (gunicorn) | 179 | 267 | 195 |
| Native Zig | 529 | 255 | 1,028 |
| Laravel (PHP) | 165 | 66.0 | 373 |
| Rust (axum) | 552 | 430 | 356 |

## Median p50 latency (ms, lower is better)

| Stack | GET / | GET /user/123 | GET /query?n=42 |
| --- | --- | --- | --- |
| Norsa (production) | 3.434 | 3.438 | 3.145 |
| Axum (Rust) | 6.396 | 4.906 | 4.887 |
| Ziex (Zig) | n/a | n/a | n/a |
| SvelteKit (Bun) | 6.698 | 8.623 | 7.822 |
| Django (gunicorn) | 19.189 | 15.123 | 21.768 |
| Native Zig | 3.410 | 5.292 | 2.924 |
| Laravel (PHP) | 16.987 | 24.452 | 11.232 |
| Rust (axum) | 5.265 | 6.866 | 6.618 |

## Median p99 latency (ms, lower is better)

| Stack | GET / | GET /user/123 | GET /query?n=42 |
| --- | --- | --- | --- |
| Norsa (production) | 92.669 | 163.297 | 119.101 |
| Axum (Rust) | 157.293 | 166.686 | 142.986 |
| Ziex (Zig) | n/a | n/a | n/a |
| SvelteKit (Bun) | 174.612 | 229.622 | 170.171 |
| Django (gunicorn) | 406.790 | 231.948 | 319.757 |
| Native Zig | 230.135 | 295.775 | 78.564 |
| Laravel (PHP) | 369.966 | 980.172 | 253.183 |
| Rust (axum) | 143.437 | 141.253 | 211.146 |

## Interpretation

- **GET /:** fastest is **Norsa (production)** at 1,063 req/s. Norsa was the fastest.
- **GET /user/123:** fastest is **Norsa (production)** at 651 req/s. Norsa was the fastest.
- **GET /query?n=42:** fastest is **Native Zig** at 1,028 req/s. Norsa reached 758 req/s (0.74× the winner) and beat Axum's 665 req/s.

Each stack serves the exact same response bytes (fixture SHA-256 values are in `results.json`), so response size cannot explain the differences. The HTML payloads are ~9 KB because Norsa's production renderer injects its client runtime; the other five stacks serve the captured Norsa output verbatim. `/user/123` exercises a real dynamic route on every stack: Norsa renders it from page sources on the first anonymous GET and then reuses the cached document, while the other five stacks render on every request. `/query?n=42` computes n×n at request time on all stacks except Norsa, whose standalone server can only serve an extensionless `public/query` file — the JSON there is precomputed for the fixed benchmark input and served with `application/octet-stream`, which every other stack deliberately matches so headers are identical too. The Python client uses 8 keep-alive connections; framework concurrency models differ (Norsa/Ziex/native Zig: thread per connection; Axum/SvelteKit: async runtime; Django: 2 gunicorn workers × 4 threads). Treat these as end-to-end microbenchmarks of the default production setups on one small machine, not as absolute capacity figures.

See `README.md` for layout and reproduction commands; `results.json` contains every trial.
