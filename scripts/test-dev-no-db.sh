#!/usr/bin/env bash
# Integration test: `ns dev` must start and serve a page when the project
# has no database configured. Before the fix, dev startup tried to connect
# to the default Postgres and crashed when no server was running.
set -euo pipefail

NS_BIN="$(realpath "${1:?usage: test-dev-no-db.sh <path-to-ns>}")"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
TMP="$(mktemp -d)"
LOG="$TMP/ns.log"

cleanup() {
    if [[ -n "${NS_PID:-}" ]]; then
        kill "$NS_PID" 2>/dev/null || true
        wait "$NS_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/src/pages"
cat > "$TMP/src/index.html" <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head><meta charset="UTF-8"><title>No DB</title></head>
<body><Norsa /></body>
</html>
HTML
cat > "$TMP/src/pages/page.nsn" <<'NSN'
<h1>Norsa without a database</h1>
NSN

(
    cd "$TMP"
    exec env -u PORT -u DB_ENGINE -u DB_CONNECTION -u DB_DATABASE \
        -u DB_HOST -u DB_PORT -u DB_USER -u DB_USERNAME -u DB_PASSWORD \
        -u QUERY_ALLOW_ANONYMOUS "$NS_BIN" dev --port "$PORT"
) >"$LOG" 2>&1 &
NS_PID=$!

READY=0
for _ in $(seq 1 100); do
    if ! kill -0 "$NS_PID" 2>/dev/null; then
        echo "ns dev exited before serving a page" >&2
        cat "$LOG" >&2
        exit 1
    fi
    if curl -fsS "http://127.0.0.1:$PORT/" -o "$TMP/body.html" 2>/dev/null; then
        READY=1
        break
    fi
    sleep 0.1
done

if [[ "$READY" -ne 1 ]]; then
    echo "ns dev did not answer GET / within 10 seconds" >&2
    cat "$LOG" >&2
    exit 1
fi

if ! grep -q "Norsa without a database" "$TMP/body.html"; then
    echo "ns dev returned an unexpected page body" >&2
    cat "$TMP/body.html" >&2
    exit 1
fi

echo "ok: ns dev served a page with no database configured"
