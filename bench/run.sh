#!/usr/bin/env bash
# Benchmark harness. See bench/README.md for setup and methodology.
#
# Starts each server on its own port in a fresh session folder, warms up both
# endpoints, then measures /plaintext and /html with autocannon (3 runs of 10 s
# at 50 connections; summarize.py takes medians within one session).
#
# Usage: bench/run.sh [norsa|axum|django|sveltekit|ziex|laravel ...]
# Set BENCH_SESSION to name the session folder (default: timestamp).
set -u
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"

CONNS="${CONNS:-50}"
DUR="${DUR:-10}"
RUNS="${RUNS:-3}"
WARMUP_CONNS="${WARMUP_CONNS:-10}"
WARMUP_DUR="${WARMUP_DUR:-2}"
# One autocannon process caps out around 17k req/s on a 4-thread machine,
# which hides server differences. Two worker threads raise that ceiling.
LOADGEN_WORKERS="${LOADGEN_WORKERS:-2}"
SESSION="${BENCH_SESSION:-$(date +%Y%m%d-%H%M%S)}"
export BENCH_SESSION="$SESSION"
RAW="results/raw/$SESSION"
mkdir -p "$RAW"
RAW_ABS="$(pwd)/$RAW"
AC="loadgen/node_modules/.bin/autocannon"
CURRENT_PID=""

cleanup() {
    if [ -n "$CURRENT_PID" ] && kill -0 "$CURRENT_PID" 2>/dev/null; then
        kill "$CURRENT_PID" 2>/dev/null
        wait "$CURRENT_PID" 2>/dev/null
    fi
    CURRENT_PID=""
}
trap cleanup EXIT INT TERM

# A server that failed to bind must never be benchmarked by mistake: an old
# process on the same port would answer the probe and take the load instead.
port_in_use() {
    local port="$1"
    curl -s --max-time 1 "http://127.0.0.1:$port/plaintext" >/dev/null 2>&1
}

start_wait() { # port pid
    local port="$1" pid="$2"
    for _ in $(seq 1 60); do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "server exited before accepting on port $port" >&2
            return 1
        fi
        if curl -s --max-time 1 "http://127.0.0.1:$port/plaintext" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    echo "TIMEOUT waiting for port $port" >&2
    return 1
}

write_session_meta() {
    local meta="$RAW/session-meta.txt"
    {
        echo "session=$SESSION"
        echo "started=$(date -Iseconds)"
        echo "hostname=$(hostname)"
        echo "uname=$(uname -srmo)"
        echo "cpus=$(nproc 2>/dev/null || echo unknown)"
        echo "cpu_model=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ //' || echo unknown)"
        echo "memory_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo unknown)"
        echo "loadavg=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || echo unknown)"
        echo "autocannon=$("$AC" --version 2>/dev/null | head -1 || echo unknown)"
        echo "node=$(node --version 2>/dev/null || echo unknown)"
        echo "connections=$CONNS"
        echo "loadgen_workers=$LOADGEN_WORKERS"
        echo "duration_seconds=$DUR"
        echo "runs=$RUNS"
        echo "warmup_connections=$WARMUP_CONNS"
        echo "warmup_seconds=$WARMUP_DUR"
    } >"$meta"
}

# What each framework needs before it can be benchmarked. Missing pieces skip
# that framework with the command that builds it instead of a bare FAILED line.
framework_binary() {
    case "$1" in
        norsa) echo "norsa/norsa-server" ;;
        axum) echo "axum/target/release/bench-axum" ;;
        django) echo "django/.venv/bin/gunicorn" ;;
        sveltekit) echo "sveltekit/build/index.js" ;;
        ziex) echo "ziex/bundle/ziex_app" ;;
        laravel) echo "laravel-rust-app/target/release/laravel-rust-skeleton" ;;
        *) echo "" ;;
    esac
}

framework_hint() {
    case "$1" in
        norsa) echo "zig build && cp zig-out/bin/norsa-server bench/norsa/norsa-server (rebuild bench/norsa/dist after page changes)" ;;
        axum) echo "cargo build --release --manifest-path bench/axum/Cargo.toml" ;;
        django) echo "python3 -m venv bench/django/.venv && bench/django/.venv/bin/pip install -r bench/django/requirements.txt" ;;
        sveltekit) echo "(cd bench/sveltekit && bun install && bun run build)" ;;
        ziex) echo "(cd bench/ziex && zig build --release=fast && zig build zx -- bundle)" ;;
        laravel) echo "./bench/laravel-rust/setup.sh && cargo build --release --manifest-path bench/laravel-rust-app/Cargo.toml" ;;
        *) echo "" ;;
    esac
}

# The published numbers should come from an idle, roomy machine: the load
# generator and the server share the CPU, so a small or busy host compresses
# every framework's numbers.
warn_about_host() {
    local cpus load
    cpus="$(nproc 2>/dev/null || echo 0)"
    if [ "${cpus:-0}" -lt 8 ] 2>/dev/null; then
        echo "!! only $cpus CPUs: the load generator shares them with the server." >&2
        echo "!! For publishable numbers run this on a dedicated server (see bench/README.md)." >&2
    fi
    load="$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || echo 0)"
    if awk -v load="$load" 'BEGIN { exit !(load > 1.0) }' 2>/dev/null; then
        echo "!! load average is $load: stop other work before benchmarking." >&2
    fi
}

bench_framework() {
    local name="$1" port="$2" pid="" bin=""
    if port_in_use "$port"; then
        echo "port $port is already in use; refusing to benchmark $name on a stale server" >&2
        return 1
    fi
    case "$name" in
        norsa)
            bin="norsa/norsa-server"
            (cd norsa && exec ./norsa-server --port "$port" >"$RAW_ABS/$name-server.log" 2>&1) &
            pid=$!
            ;;
        axum)
            bin="axum/target/release/bench-axum"
            (exec env PORT="$port" "$bin" >"$RAW_ABS/$name-server.log" 2>&1) &
            pid=$!
            ;;
        django)
            (cd django && exec .venv/bin/gunicorn config.wsgi --bind "127.0.0.1:$port" \
                --workers 2 --threads 2 >"$RAW_ABS/$name-server.log" 2>&1) &
            pid=$!
            ;;
        sveltekit)
            (cd sveltekit && exec env PORT="$port" HOST=127.0.0.1 bun build/index.js >"$RAW_ABS/$name-server.log" 2>&1) &
            pid=$!
            ;;
        ziex)
            bin="ziex/bundle/ziex_app"
            (cd ziex/bundle && exec env PORT="$port" ./ziex_app >"$RAW_ABS/$name-server.log" 2>&1) &
            pid=$!
            ;;
        laravel)
            # Laravel Rust serves on the APP_URL port (8000), ignoring PORT.
            bin="laravel-rust-app/target/release/laravel-rust-skeleton"
            (cd laravel-rust-app && exec ./target/release/laravel-rust-skeleton >"$RAW_ABS/$name-server.log" 2>&1) &
            pid=$!
            ;;
        *)
            echo "unknown framework: $name" >&2
            return 1
            ;;
    esac
    CURRENT_PID="$pid"

    if ! start_wait "$port" "$pid"; then
        cleanup
        return 1
    fi

    {
        if [ -n "$bin" ] && [ -f "$bin" ]; then
            echo "binary=$bin"
            echo "binary_bytes=$(stat -c %s "$bin" 2>/dev/null || echo unknown)"
            echo "binary_sha256=$(sha256sum "$bin" 2>/dev/null | cut -d' ' -f1 || echo unknown)"
        else
            echo "binary=$name"
        fi
        echo "started=$(date -Iseconds)"
    } >"$RAW/$name-meta.txt"

    local ep
    for ep in plaintext html; do
        "$AC" -w "$LOADGEN_WORKERS" -c "$WARMUP_CONNS" -d "$WARMUP_DUR" "http://127.0.0.1:$port/$ep" >/dev/null 2>&1
    done

    for ep in plaintext html; do
        local run
        for run in $(seq 1 "$RUNS"); do
            echo "== $name /$ep run $run"
            "$AC" -w "$LOADGEN_WORKERS" -c "$CONNS" -d "$DUR" -j "http://127.0.0.1:$port/$ep" \
                >"$RAW/$name-$ep-run$run.json"
        done
    done

    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    CURRENT_PID=""
    return 0
}

declare -A PORTS=(
    [norsa]=18101 [django]=18102 [axum]=18103 [sveltekit]=18104 [ziex]=18105 [laravel]=8000
)

if [ ! -x "$AC" ]; then
    echo "missing $AC (run: cd loadgen && npm install)" >&2
    exit 1
fi

warn_about_host

if [ "$#" -gt 0 ]; then
    TARGETS=("$@")
else
    TARGETS=(norsa axum django sveltekit ziex laravel)
fi

# Every requested framework must have been built: a half-built one is skipped
# with its build command rather than reported as a mysterious failure.
READY=()
for name in "${TARGETS[@]}"; do
    needed="$(framework_binary "$name")"
    if [ -n "$needed" ] && [ ! -e "$needed" ]; then
        echo "SKIP $name: $needed is missing" >&2
        echo "     build it with: $(framework_hint "$name")" >&2
        continue
    fi
    READY+=("$name")
done
if [ "${#READY[@]}" -eq 0 ]; then
    echo "nothing to benchmark" >&2
    exit 1
fi

# DRY_RUN=1 prints the plan (host warning, ready and skipped frameworks)
# without starting a server or writing a session folder.
if [ "${DRY_RUN:-0}" = "1" ]; then
    echo "dry run: session $SESSION"
    echo "would benchmark: ${READY[*]}"
    exit 0
fi

write_session_meta

for name in "${READY[@]}"; do
    bench_framework "$name" "${PORTS[$name]:-18199}" || echo "FAILED: $name"
done

echo "done. session: $SESSION; raw results in $RAW"
echo "summarize with: BENCH_SESSION=$SESSION python3 summarize.py"
