#!/usr/bin/env bash
set -euo pipefail

# Benchmark harness for Norsa.
# Run from the project root: bash benchmarks/run.sh
# Prints a Summary block at the end with one key=value per line, easy to compare.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TIME_BIN=""
if [ -x /usr/bin/time ]; then TIME_BIN="/usr/bin/time"; fi

echo "=== Norsa benchmark ==="
echo "Date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "CPU:  $(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | xargs || uname -m)"
echo "Zig:  $(zig version 2>/dev/null || echo 'not found')"
echo

# 1. Build the CLI
echo "--- Build CLI (ReleaseSmall) ---"
rm -rf zig-out
START=$(date +%s.%N)
zig build -Doptimize=ReleaseSmall
END=$(date +%s.%N)
CLI_BUILD_S=$(awk "BEGIN{printf \"%.2f\", $END-$START}")
CLI_SIZE=$(stat -c%s zig-out/bin/ns)
echo "Build time: ${CLI_BUILD_S}s"
echo "Binary size: $(du -h zig-out/bin/ns | cut -f1) (${CLI_SIZE} bytes)"
echo

# 2. Cold start: first invocation of ns version
echo "--- Cold start (ns version) ---"
if [ -n "$TIME_BIN" ]; then
  $TIME_BIN -f "cold_start_s=%e peak_rss_kb=%M" -o /tmp/ns_cold.txt \
    ./zig-out/bin/ns version >/dev/null 2>&1 || true
  COLD_LINE=$(cat /tmp/ns_cold.txt 2>/dev/null || echo "cold_start_s=NA peak_rss_kb=NA")
  echo "$COLD_LINE"
  COLD_S=$(echo "$COLD_LINE" | sed -n 's/.*cold_start_s=\([^ ]*\).*/\1/p')
  COLD_RSS=$(echo "$COLD_LINE" | sed -n 's/.*peak_rss_kb=\([^ ]*\).*/\1/p')
else
  python3 "$ROOT/benchmarks/measure.py" --out /tmp/ns_cold.txt --cwd "$ROOT" --label cold_start_s \
    --stdout /dev/null --stderr /dev/null -- \
    ./zig-out/bin/ns version || true
  COLD_LINE=$(cat /tmp/ns_cold.txt 2>/dev/null || echo "cold_start_s=NA peak_rss_kb=NA")
  echo "$COLD_LINE"
  COLD_S=$(echo "$COLD_LINE" | sed -n 's/.*cold_start_s=\([^ ]*\).*/\1/p')
  COLD_RSS=$(echo "$COLD_LINE" | sed -n 's/.*peak_rss_kb=\([^ ]*\).*/\1/p')
fi
echo

# 3. Build the static site (with peak RSS)
echo "--- Build static site ---"
rm -rf site/dist-static
if [ -n "$TIME_BIN" ]; then
  ( cd site && $TIME_BIN -f "site_build_s=%e peak_rss_kb=%M" -o /tmp/ns_site.txt \
      ../zig-out/bin/ns build --static > /tmp/ns_site_out.txt 2>&1 ) || true
  tail -3 /tmp/ns_site_out.txt
  SITE_LINE=$(cat /tmp/ns_site.txt 2>/dev/null || echo "site_build_s=NA peak_rss_kb=NA")
  echo "$SITE_LINE"
  SITE_BUILD_S=$(echo "$SITE_LINE" | sed -n 's/.*site_build_s=\([^ ]*\).*/\1/p')
  SITE_RSS=$(echo "$SITE_LINE" | sed -n 's/.*peak_rss_kb=\([^ ]*\).*/\1/p')
else
  python3 "$ROOT/benchmarks/measure.py" --out /tmp/ns_site.txt --cwd "$ROOT/site" --label site_build_s \
    --stdout /tmp/ns_site_out.txt --stderr /tmp/ns_site_out.txt -- \
    ../zig-out/bin/ns build --static || true
  tail -3 /tmp/ns_site_out.txt
  SITE_LINE=$(cat /tmp/ns_site.txt 2>/dev/null || echo "site_build_s=NA peak_rss_kb=NA")
  echo "$SITE_LINE"
  SITE_BUILD_S=$(echo "$SITE_LINE" | sed -n 's/.*site_build_s=\([^ ]*\).*/\1/p')
  SITE_RSS=$(echo "$SITE_LINE" | sed -n 's/.*peak_rss_kb=\([^ ]*\).*/\1/p')
fi
SITE_BYTES=$(du -sb site/dist-static 2>/dev/null | cut -f1 || echo 0)
SITE_HTML=$(find site/dist-static -name '*.html' 2>/dev/null | wc -l)
echo "Site output size: ${SITE_BYTES} bytes"
echo "HTML files: ${SITE_HTML}"
echo

# 4. Build the dynamic site (server bundle)
echo "--- Build dynamic site ---"
rm -rf site/dist
if [ -n "$TIME_BIN" ]; then
  ( cd site && $TIME_BIN -f "dyn_build_s=%e peak_rss_kb=%M" -o /tmp/ns_dyn.txt \
      ../zig-out/bin/ns build > /tmp/ns_dyn_out.txt 2>&1 ) || true
  tail -2 /tmp/ns_dyn_out.txt
  DYN_LINE=$(cat /tmp/ns_dyn.txt 2>/dev/null || echo "dyn_build_s=NA peak_rss_kb=NA")
  echo "$DYN_LINE"
  DYN_BUILD_S=$(echo "$DYN_LINE" | sed -n 's/.*dyn_build_s=\([^ ]*\).*/\1/p')
  DYN_RSS=$(echo "$DYN_LINE" | sed -n 's/.*peak_rss_kb=\([^ ]*\).*/\1/p')
else
  python3 "$ROOT/benchmarks/measure.py" --out /tmp/ns_dyn.txt --cwd "$ROOT/site" --label dyn_build_s \
    --stdout /tmp/ns_dyn_out.txt --stderr /tmp/ns_dyn_out.txt -- \
    ../zig-out/bin/ns build || true
  tail -2 /tmp/ns_dyn_out.txt
  DYN_LINE=$(cat /tmp/ns_dyn.txt 2>/dev/null || echo "dyn_build_s=NA peak_rss_kb=NA")
  echo "$DYN_LINE"
  DYN_BUILD_S=$(echo "$DYN_LINE" | sed -n 's/.*dyn_build_s=\([^ ]*\).*/\1/p')
  DYN_RSS=$(echo "$DYN_LINE" | sed -n 's/.*peak_rss_kb=\([^ ]*\).*/\1/p')
fi
DYN_BYTES=$(du -sb site/dist 2>/dev/null | cut -f1 || echo 0)
DYN_HTML=$(find site/dist -name '*.html' 2>/dev/null | wc -l)
echo "Dynamic output size: ${DYN_BYTES} bytes"
echo "Dynamic HTML files: ${DYN_HTML}"
echo

# 5. Dev render + hot-reload poll + production serve throughput
echo "--- Dev render, poll, and production serve ---"
DEV_PORT=8199
SERVE_PORT=8200
DEV_PID=""
SERVE_PID=""
cleanup_servers() {
    if [ -n "$DEV_PID" ]; then kill "$DEV_PID" 2>/dev/null || true; fi
    if [ -n "$SERVE_PID" ]; then kill "$SERVE_PID" 2>/dev/null || true; fi
}
trap cleanup_servers EXIT

wait_for_port() {
    for _ in $(seq 1 60); do
        if curl -fsS --max-time 2 -o /dev/null "http://127.0.0.1:$1/" 2>/dev/null; then return 0; fi
        sleep 0.5
    done
    return 1
}

DEV_RENDER_MS=NA
POLL_AVG_MS=NA
(cd site && ../zig-out/bin/ns dev --port $DEV_PORT >/tmp/ns_bench_dev.log 2>&1 & echo $! >/tmp/ns_bench_dev.pid)
DEV_PID=$(cat /tmp/ns_bench_dev.pid)
if wait_for_port $DEV_PORT; then
    DEV_RENDER_MS=$(python3 - "$DEV_PORT" <<'PY' || true
import json, re, statistics, sys, urllib.request
port = sys.argv[1]
def fetch(path):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=30) as r:
        return r.read().decode("utf-8", "replace")
fetch("/components/button")  # warm: component index + analysis cache
fetch("/components/button")
samples = []
for _ in range(3):
    doc = fetch("/components/button")
    m = re.search(r"__norsaDebug\s*=\s*(\{.*?\});", doc, re.S)
    if m:
        samples.append(json.loads(m.group(1))["renderMs"])
print(int(statistics.median(samples)) if samples else "NA")
PY
)
    POLL_AVG_MS=$(python3 - "$DEV_PORT" <<'PY' || true
import sys, time, urllib.request
port = sys.argv[1]
times = []
for _ in range(20):
    t0 = time.time()
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/?__norsa_reload=1", timeout=30) as r:
        r.read()
    times.append((time.time() - t0) * 1000)
print(round(sum(times) / len(times), 1))
PY
)
fi
kill "$DEV_PID" 2>/dev/null || true
DEV_PID=""
echo "dev_render_ms=${DEV_RENDER_MS}"
echo "poll_avg_ms=${POLL_AVG_MS}"

SERVE_REQ_S=NA
LOAD_P95_MS=NA
(cd site && ../zig-out/bin/ns serve --port $SERVE_PORT >/tmp/ns_bench_serve.log 2>&1 & echo $! >/tmp/ns_bench_serve.pid)
SERVE_PID=$(cat /tmp/ns_bench_serve.pid)
if wait_for_port $SERVE_PORT; then
    SERVE_REQ_S=$(python3 - "$SERVE_PORT" <<'PY' || true
import sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
port = sys.argv[1]
url = f"http://127.0.0.1:{port}/components/button"
def one(_):
    try:
        with urllib.request.urlopen(url, timeout=30) as r:
            r.read()
        return True
    except Exception:
        return False
start = time.time()
with ThreadPoolExecutor(max_workers=20) as ex:
    results = list(ex.map(one, range(400)))
elapsed = time.time() - start
ok = sum(results)
print(round(ok / elapsed) if elapsed > 0 and ok == len(results) else "NA")
PY
)
    # Concurrent load with percentiles against the same production server
    # (benchmarks/load.py; persistent connections, worker-pool backed).
    LOAD_OUT=$(python3 "$ROOT/benchmarks/load.py" --url "http://127.0.0.1:$SERVE_PORT/components/button" --concurrency 20 --requests 400 2>/dev/null || true)
    echo "$LOAD_OUT"
    LOAD_P95_MS=$(echo "$LOAD_OUT" | sed -n 's/^load_p95_ms=//p')
    [ -n "$LOAD_P95_MS" ] || LOAD_P95_MS=NA
fi
kill "$SERVE_PID" 2>/dev/null || true
SERVE_PID=""
trap - EXIT
echo "serve_req_s=${SERVE_REQ_S}"
echo

# 6. SQLite micro-benchmark (CPython's sqlite3 in memory — a reference
# number for the storage format, NOT the vendored Norsa engine. Engine
# write latency is dominated by the per-statement store snapshot and the
# whole-image re-encode on commit — commits rewrite only changed pages,
# but the encode is still O(database); NORSA_SQLITE_TIMING=1 on `ns dev`
# prints the clone/encode split per write. See CHANGELOG.)
echo "--- SQLite micro-benchmark (CPython sqlite3 reference) ---"
SQLITE_OUT=$(python3 "$ROOT/benchmarks/sqlite_bench.py")
echo "$SQLITE_OUT"
SQLITE_INSERT_S=$(echo "$SQLITE_OUT" | sed -n 's/^sqlite_insert_s=//p')
SQLITE_QUERY_S=$(echo "$SQLITE_OUT" | sed -n 's/^sqlite_query_s=//p')
echo

# 7. Version
echo "--- Version ---"
./zig-out/bin/ns version
echo

# Summary
echo "=== Summary ==="
echo "cli_build_s=${CLI_BUILD_S}"
echo "cli_size_bytes=${CLI_SIZE}"
echo "cold_start_s=${COLD_S}"
echo "cold_start_peak_rss_kb=${COLD_RSS}"
echo "site_build_s=${SITE_BUILD_S}"
echo "site_peak_rss_kb=${SITE_RSS}"
echo "site_size_bytes=${SITE_BYTES}"
echo "site_html_files=${SITE_HTML}"
echo "dyn_build_s=${DYN_BUILD_S}"
echo "dyn_peak_rss_kb=${DYN_RSS}"
echo "dyn_size_bytes=${DYN_BYTES}"
echo "dyn_html_files=${DYN_HTML}"
echo "dev_render_ms=${DEV_RENDER_MS}"
echo "poll_avg_ms=${POLL_AVG_MS}"
echo "serve_req_s=${SERVE_REQ_S}"
echo "load_p95_ms=${LOAD_P95_MS}"
echo "sqlite_insert_s=${SQLITE_INSERT_S}"
echo "sqlite_query_s=${SQLITE_QUERY_S}"
echo "Done."