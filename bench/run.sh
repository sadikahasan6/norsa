#!/usr/bin/env bash
# Benchmark harness: builds nothing (see bench/README.md for setup), starts
# each server on its own port, warms up, then measures /plaintext and /html
# with autocannon (3 runs of 10s at 50 connections; summary takes medians).
#
# Usage: bench/run.sh [norsa|axum|django|sveltekit|ziex|laravel ...]
set -u
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"

CONNS="${CONNS:-50}"
DUR="${DUR:-10}"
RUNS="${RUNS:-3}"
RAW="results/raw"
mkdir -p "$RAW"
AC="loadgen/node_modules/.bin/autocannon"

start_wait() { # name port ; returns pid in $PID
    local port="$1"
    for _ in $(seq 1 60); do
        if curl -s "http://127.0.0.1:$port/plaintext" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    echo "TIMEOUT waiting for port $port" >&2
    return 1
}

bench_framework() {
    local name="$1" port="$2" pid=""
    case "$name" in
        norsa)
            (cd norsa && exec ./norsa-server --port "$port" >"../$RAW/$name-server.log" 2>&1) &
            pid=$!
            ;;
        axum)
            (exec env PORT="$port" ./axum/target/release/bench-axum >"$RAW/$name-server.log" 2>&1) &
            pid=$!
            ;;
        django)
            (cd django && exec .venv/bin/gunicorn config.wsgi --bind "127.0.0.1:$port" \
                --workers 2 --threads 2 >"../$RAW/$name-server.log" 2>&1) &
            pid=$!
            ;;
        sveltekit)
            (cd sveltekit && exec env PORT="$port" HOST=127.0.0.1 bun build/index.js >"../$RAW/$name-server.log" 2>&1) &
            pid=$!
            ;;
        ziex)
            (cd ziex/bundle && exec env PORT="$port" ./ziex_app >"../../$RAW/$name-server.log" 2>&1) &
            pid=$!
            ;;
        laravel)
            # Laravel Rust serves on the APP_URL port (8000), ignoring PORT.
            (cd laravel-rust-app && exec ./target/release/laravel-rust-skeleton >"../$RAW/$name-server.log" 2>&1) &
            pid=$!
            ;;
        *)
            echo "unknown framework: $name" >&2
            return 1
            ;;
    esac

    if ! start_wait "$port"; then
        kill "$pid" 2>/dev/null
        return 1
    fi

    "$AC" -c 10 -d 3 "http://127.0.0.1:$port/plaintext" >/dev/null 2>&1

    local ep
    for ep in plaintext html; do
        local run
        for run in $(seq 1 "$RUNS"); do
            echo "== $name /$ep run $run"
            "$AC" -c "$CONNS" -d "$DUR" -j "http://127.0.0.1:$port/$ep" \
                >"$RAW/$name-$ep-run$run.json"
        done
    done

    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    return 0
}

declare -A PORTS=(
    [norsa]=18101 [django]=18102 [axum]=18103 [sveltekit]=18104 [ziex]=18105 [laravel]=8000
)

if [ "$#" -gt 0 ]; then
    TARGETS=("$@")
else
    TARGETS=(norsa axum django sveltekit ziex laravel)
fi

for name in "${TARGETS[@]}"; do
    bench_framework "$name" "${PORTS[$name]:-18199}" || echo "FAILED: $name"
done

echo "done. raw results in $RAW; summarize with: python3 summarize.py"
