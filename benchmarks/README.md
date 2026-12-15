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

2026-12-15 on this machine (Intel Core i5-3230M, Zig 0.17.1, warm
`.zig-cache` — a cold-cache CLI build measured 149.9 s the same day):

```
cli_build_s=0.39            (warm cache; cold: 149.94)
cli_size_bytes=6955280
cold_start_s=0.02
cold_start_peak_rss_kb=16376
site_build_s=4.15           (static, --static)
site_peak_rss_kb=138956
site_size_bytes=36963856    (includes the release tarballs under dist/)
dyn_build_s=6.17            (dynamic bundle)
dyn_peak_rss_kb=138756
dev_render_ms=50            (median renderMs, /components/button, ns dev)
poll_avg_ms=2.8             (hot-reload poll round-trip, cheap path)
serve_req_s=546             (ns serve static bundle, 20-way urllib —
                             client-limited: no keep-alive reuse)
sqlite_insert_s=0.194       (CPython sqlite3 reference, 100k rows — not
sqlite_query_s=6.652         the Norsa engine; see CHANGELOG limitations)
```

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