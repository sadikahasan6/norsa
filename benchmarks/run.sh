#!/usr/bin/env bash
# Reproducible benchmark orchestrator: build -> start -> verify -> measure -> stop.
# Usage: ./run.sh [--duration 5] [--warmup 1] [--trials 3] [--concurrency 8]
set -euo pipefail

BENCH="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$BENCH/.." && pwd)"
APPS="$BENCH/apps"
FIX="$BENCH/fixtures"
RAW="$BENCH/results/raw"
mkdir -p "$RAW" "$BENCH/results"

CONCURRENCY=8
DURATION=5
WARMUP=1
TRIALS=3
while [[ $# -gt 0 ]]; do
  case "$1" in
    --concurrency) CONCURRENCY="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --warmup) WARMUP="$2"; shift 2 ;;
    --trials) TRIALS="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
export CONCURRENCY DURATION WARMUP TRIALS

PORT_norsa=9100
PORT_axum=9101
PORT_sveltekit=9102
PORT_django=9103
PORT_zig_native=9104
PORT_ziex=9105
PORT_laravel=9106
PORT_rust=9107

PIDS=()
stop_all() {
  for pid in "${PIDS[@]:-}"; do
    kill "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
}
trap stop_all EXIT

wait_port() {
  local port="$1" name="$2" i
  for i in $(seq 1 100); do
    if python3 -c "import socket,sys; s=socket.create_connection(('127.0.0.1',$port),0.2); s.close()" 2>/dev/null; then
      return 0
    fi
    sleep 0.2
  done
  echo "ERROR: $name did not listen on $port" >&2
  cat /tmp/norsa-bench-$name.log 2>/dev/null || true
  exit 1
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

build_all() {
  echo "== Building =="
  # Norsa CLI is built from the repository root. Only zig-out/ output changes.
  if [[ ! -x "$ROOT/zig-out/bin/ns" ]]; then
    (cd "$ROOT" && zig build)
  fi

  if [[ ! -f "$APPS/norsa/src/pages/page.nsn" ]]; then
    (cd "$APPS/norsa" && "$ROOT/zig-out/bin/ns" init </dev/null >/dev/null)
  fi
  (cd "$APPS/norsa" && "$ROOT/zig-out/bin/ns" build --binary)

  for app in axum sveltekit django zig-native laravel rust; do
    mkdir -p "$APPS/$app/fixtures"
    cp "$FIX/index.html" "$FIX/user-123.html" "$APPS/$app/fixtures/"
  done
  mkdir -p "$APPS/ziex/app/fixtures"
  cp "$FIX/index.html" "$FIX/user-123.html" "$APPS/ziex/app/fixtures/"

  (cd "$APPS/axum" && cargo build --release)
  (cd "$APPS/zig-native" && zig build-exe main.zig -O ReleaseFast -femit-bin=zig-native-server)
  (cd "$APPS/ziex" && zig build -Doptimize=ReleaseFast)

  (cd "$APPS/rust" && cargo build --release)

  (cd "$APPS/sveltekit" && bun install --frozen-lockfile)
  (cd "$APPS/sveltekit" && bun run --bun build)

  if [[ ! -x "$APPS/django/.venv/bin/gunicorn" ]]; then
    if have_cmd uv; then
      uv venv --python 3.14 "$APPS/django/.venv"
      uv pip install --python "$APPS/django/.venv/bin/python" -r "$APPS/django/requirements.txt"
    else
      python3 -m venv "$APPS/django/.venv"
      "$APPS/django/.venv/bin/pip" install -r "$APPS/django/requirements.txt"
    fi
  fi
}

start_all() {
  echo "== Checking ports =="
  for port in "$PORT_norsa" "$PORT_axum" "$PORT_sveltekit" "$PORT_django" "$PORT_zig_native" "$PORT_ziex" "$PORT_laravel" "$PORT_rust"; do
    if python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); sys.exit(0 if s.connect_ex(('127.0.0.1',$port))==0 else 1)"; then
      echo "ERROR: port $port is already in use; stop the existing server first" >&2
      exit 1
    fi
  done
  echo "== Starting servers =="
  # `exec` makes $! the actual server PID, so the EXIT trap stops the server
  # itself rather than only the short-lived subshell around `cd`.
  (cd "$APPS/norsa" && exec ./norsa-server --host 127.0.0.1 --port "$PORT_norsa") \
    >/tmp/norsa-bench-norsa.log 2>&1 & PIDS+=($!)
  (cd "$APPS/axum" && exec ./target/release/norsa-bench-axum "$PORT_axum") \
    >/tmp/norsa-bench-axum.log 2>&1 & PIDS+=($!)
  (cd "$APPS/sveltekit" && export BUN_ENV=production PORT="$PORT_sveltekit" && exec bun ./build) \
    >/tmp/norsa-bench-sveltekit.log 2>&1 & PIDS+=($!)
  (cd "$APPS/django" && exec .venv/bin/gunicorn --bind 127.0.0.1:"$PORT_django" \
    --workers 2 --threads 4 bench.wsgi:application) \
    >/tmp/norsa-bench-django.log 2>&1 & PIDS+=($!)
  (cd "$APPS/zig-native" && exec ./zig-native-server --port "$PORT_zig_native") \
    >/tmp/norsa-bench-zig-native.log 2>&1 & PIDS+=($!)
  (cd "$APPS/ziex" && export PORT="$PORT_ziex" && exec ./zig-out/bin/ziex_app) \
    >/tmp/norsa-bench-ziex.log 2>&1 & PIDS+=($!)

  (cd "$APPS/laravel" && exec php -S 127.0.0.1:"$PORT_laravel" server.php) \
    >/tmp/norsa-bench-laravel.log 2>&1 & PIDS+=($!)

  (cd "$APPS/rust" && exec ./target/release/norsa-bench-rust "$PORT_rust") \
    >/tmp/norsa-bench-rust.log 2>&1 & PIDS+=($!)

  wait_port "$PORT_norsa" norsa
  wait_port "$PORT_axum" axum
  wait_port "$PORT_sveltekit" sveltekit
  wait_port "$PORT_django" django
  wait_port "$PORT_zig_native" zig-native
  wait_port "$PORT_ziex" ziex
  wait_port "$PORT_laravel" laravel
  wait_port "$PORT_rust" rust
}

verify_and_measure() {
  echo "== Verifying and measuring =="
  for name in norsa axum ziex sveltekit django zig-native laravel rust; do
    port_var="PORT_${name//-/_}"
    port="${!port_var}"
    echo "-- $name on $port --"
    python3 "$BENCH/client.py" --port "$port" --path / \
      --expect "$FIX/index.html" --expect-content-type 'text/html; charset=utf-8' --verify-only
    python3 "$BENCH/client.py" --port "$port" --path /user/123 \
      --expect "$FIX/user-123.html" --expect-content-type 'text/html; charset=utf-8' --verify-only
    python3 "$BENCH/client.py" --port "$port" --path '/query?n=42' \
      --expect "$FIX/query.json" --expect-content-type 'application/octet-stream' --verify-only

    for ep in root user query; do
      case "$ep" in
        root) path="/"; fixture="$FIX/index.html"; ctype='text/html; charset=utf-8' ;;
        user) path="/user/123"; fixture="$FIX/user-123.html"; ctype='text/html; charset=utf-8' ;;
        query) path='/query?n=42'; fixture="$FIX/query.json"; ctype='application/octet-stream' ;;
      esac
      python3 "$BENCH/client.py" \
        --port "$port" --path "$path" --label "$name" \
        --expect "$fixture" --expect-content-type "$ctype" \
        --concurrency "$CONCURRENCY" --warmup "$WARMUP" --duration "$DURATION" --trials "$TRIALS" \
        --json-out "$RAW/${name}__${ep}.json"
    done
  done
}

build_all
start_all
verify_and_measure
python3 "$BENCH/aggregate.py" "$RAW" "$BENCH"
echo "== Done: $BENCH/RESULTS.md and $BENCH/results.json =="
