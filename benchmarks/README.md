# Benchmark harness

Reproducible, localhost-only comparison of **production Norsa** against Axum, Ziex,
SvelteKit on Bun, Django, Laravel, Rust and native Zig. All eight servers return **the exact same response bytes** for each
task, so the numbers measure the stack rather than payload size.

## Layout

```
benchmarks/
  README.md          this file
  run.sh             build -> start -> verify -> measure -> stop -> aggregate
  client.py          threaded keep-alive HTTP load generator (stdlib only)
  aggregate.py       turns raw trial JSON into RESULTS.md + results.json
  fixtures/          canonical bodies captured from Norsa's production server
  results/raw/       one JSON per stack x endpoint (raw trials)
  RESULTS.md         human-readable results (link this from the site)
  results.json       machine-readable results + environment metadata
  apps/
    norsa/           `ns init` project + [slug] dynamic route + public/query
    axum/            axum 0.8.9, tokio multi-thread, release build
    ziex/            Ziex 0.1.0 API routes, ReleaseFast build
    sveltekit/       SvelteKit 3 + adapter-bun, production build
    django/          Django 5.2 behind gunicorn (2 workers x 4 threads)
    laravel/         Laravel (PHP) returning the canonical fixtures (optional)
    rust/            Rust (actix-web) returning the canonical fixtures (optional)
    zig-native/      std.http.Server, one thread per connection, ReleaseFast
```

## Tasks

| Endpoint | Task |
| --- | --- |
| `GET /` | One small HTML document, pre-rendered / embedded where the stack supports it |
| `GET /user/123` | Dynamic route; the path parameter is substituted into the same short document |
| `GET /query?n=42` | JSON body `{"n":42,"value":1764}` (n×n computed at request time) |

Norsa's standalone server only emits HTML for page routes, so the fixed JSON body is
served as an extensionless `public/query` file. Its content type is therefore
`application/octet-stream`; every other stack deliberately returns the **same header**
so responses are identical. The HTML fixtures include Norsa's production client runtime
(~9 KB) and are served verbatim by the other five stacks.

## Run it

From the repository root:

```bash
./benchmarks/run.sh                       # defaults: 8 conns, 1s warmup, 5s, 3 trials
./benchmarks/run.sh --duration 10 --trials 5 --concurrency 16
```

`run.sh` rebuilds the `ns` CLI with `zig build` only if `zig-out/bin/ns` is missing.
It uses ports **9100–9105** (8091/8092 are occupied in this environment).
It stops every server on exit, including on error.

To inspect one endpoint by hand:

```bash
python3 benchmarks/client.py --port 9100 --path /user/123 \
  --expect benchmarks/fixtures/user-123.html --verify-only
python3 benchmarks/client.py --port 9100 --path / \
  --concurrency 8 --warmup 1 --duration 5 --trials 3 \
  --json-out benchmarks/results/raw/manual.json
```

## Method

- One `http.client.HTTPConnection` per worker, reused with `Connection: keep-alive`
  for the whole phase; all workers start behind a `threading.Barrier`.
- Before any timing, a single request per endpoint must match the expected status,
  body bytes and `content-type`, or the run aborts.
- Each trial: warmup phase (results discarded), then a fixed-duration measurement
  phase. Latency is measured around the full request/response exchange.
- Reported throughput = completed requests / measured wall-clock seconds;
  p50/p95/p99 are percentiles of all individual latencies. The cell value is the
  **median across trials**. Raw per-trial numbers are in `results.json`.
- Request count is duration-driven (not fixed-count), so all stacks see the same
  load strategy and slow stacks are not truncated.
- Both servers and client run on the same 4-core Linux host over loopback.

## Fairness notes / caveats

- Concurrency models differ by design: Norsa, Ziex and native Zig spawn a thread per
  connection; Axum and SvelteKit use async runtimes; Django uses gunicorn workers
  and threads. These are the default production shapes, not tuned equivalents.
- Norsa's static `/` route is served from the in-memory `dist/` bundle. Its dynamic
  route is rendered from page sources on the first anonymous GET, then the finished
  document is cached in memory for the life of the process. Requests with a session
  cookie, POSTs and redirects still render on every request; the browser continues
  to receive `cache-control: no-store`. The other stacks render their dynamic
  response on every request, so `/user/123` measures Norsa's cached path.
- Native Zig, Axum and SvelteKit compute the query value at request time. Norsa's
  JSON is precomputed for the fixed input, as explained above.
- The Python client itself can become the bottleneck at high concurrency. Use the
  same `--concurrency` for all stacks when comparing, and prefer relative rankings
  over absolute numbers.
- No debug logging is enabled on any server; all builds are release/production.
