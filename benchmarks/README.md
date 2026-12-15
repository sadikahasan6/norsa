# Norsa benchmarks

This folder holds a small benchmark harness for the Norsa CLI and static site build.

## Run locally

From the project root:

```bash
bash benchmarks/run.sh
```

It prints:
- CLI build time and binary size
- Cold-start time and peak RSS (`ns version`)
- Static and dynamic site build times, output sizes, and peak RSS
- Dev render time (median `renderMs` on `/components/button`), hot-reload
  poll latency, and production serve throughput (`ns serve`, 20-way
  concurrent)
- Concurrent load percentiles (p50/p95/p99) via `benchmarks/load.py`
  against the same production server, persistent connections
- A SQLite micro-benchmark — CPython's `sqlite3` in memory, kept as a
  storage-format reference only. It does **not** measure Norsa's vendored
  engine (whose commits rewrite only changed pages but still clone the
  target table and re-encode the image per write; `NORSA_SQLITE_TIMING=1`
  on `ns dev` prints that clone/encode split)
- `ns version`

## Latest results

2026-12-15 on this machine (Intel Core i5-3230M, Zig 0.17.1), after the
scale pass + Phase 0/1 hardening (connection pooling, prepared
statement cache, request-granular worker pools, parallel builds,
changed-page SQLite commits):

```
cli_build_s=97.84           (ReleaseSmall artifacts recompiled over a
                             warm debug cache; warm-debug ~0.39 s,
                             full cold-cache 149.94 s earlier the same day)
cli_size_bytes=7270456
cold_start_s=0.01
cold_start_peak_rss_kb=16396
site_build_s=3.27           (static, --static; parallel route rendering)
site_peak_rss_kb=144552
site_size_bytes=36542353    (includes the release tarballs under dist/)
dyn_build_s=5.16            (dynamic bundle)
dyn_peak_rss_kb=144272
dyn_size_bytes=36443149
dyn_html_files=79
dev_render_ms=50            (median renderMs, /components/button, ns dev)
poll_avg_ms=2.7             (hot-reload poll round-trip, cheap path)
serve_req_s=637             (ns serve static bundle, 20-way urllib —
                             client-limited: no keep-alive reuse)
load_req_s=1478             (benchmarks/load.py, persistent connections,
load_p50_ms=9.52             20-way × 400 on ns serve: p95 27.23 ms,
load_p95_ms=27.23            p99 38.12 ms, max 48.63 ms, retries 0)
sqlite_insert_s=0.201       (CPython sqlite3 reference, 100k rows — not
sqlite_query_s=5.184         the Norsa engine; see CHANGELOG limitations)
```

Engine numbers from the same day's live measurements (not in run.sh):
Postgres query round trip through `ns dev` ~43 ms → ~1.7 ms mean
(pool + coalesced writes); SQLite insert at ~500 rows ~29 ms → ~5 ms
(scoped snapshots; clone slice 7.3 ms → 0.37 ms per write, whole-image
re-encode remains the floor).

## Run on Google Colab

1. Open Google Colab: https://colab.research.google.com
2. File -> Upload notebook, choose `benchmarks/norsa_colab.ipynb`.
3. Run all cells. The notebook installs Zig, clones this repo, builds Norsa, and runs the benchmark.

Or run this in a Colab cell:

```python
%cd /content
!apt-get -qq install xz-utils git time
!wget https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz
!tar -xf zig-x86_64-linux-0.17.1.tar.xz
!git clone https://github.com/sadikahasan6/norsa.git
%cd /content/Norsa
import os
os.environ['PATH'] = '/content/zig-x86_64-linux-0.17.1:' + os.environ['PATH']
!bash benchmarks/run.sh
```