#!/usr/bin/env bash
# Reproduce the Laravel Rust bench app from the upstream skeleton.
#
# The application skeleton (github.com/laravel/rust @ dba6abd) is checked out
# to ../laravel-rust-app/ (gitignored) and patched for benchmarking:
#   - database feature: postgres+redis+sqs -> sqlite (no external services)
#   - .env: sqlite connection, debug off, generated APP_KEY, and in-memory
#     session/cache drivers (0.3.0's database session driver rejects the
#     sqlite driver, which otherwise 500s every request)
#   - routes/web.rs: add GET /plaintext and GET /html bench endpoints
# Then: cargo build --release (in ../laravel-rust-app)
set -eu
cd "$(dirname "$0")/.."

PIN=dba6abd42c380021c57457c77e37c9b1178c62de
APP=laravel-rust-app

if [ ! -d "$APP/.git" ]; then
    git clone https://github.com/laravel/rust "$APP"
fi
cd "$APP"
git checkout -q "$PIN"

sed -i 's/features = \["database-postgres", "redis", "sqs"\]/features = ["database-sqlite"]/' Cargo.toml

cp -n .env.example .env
sed -i 's/^DB_CONNECTION=postgres/DB_CONNECTION=sqlite/' .env
sed -i 's/^APP_DEBUG=true/APP_DEBUG=false/' .env
sed -i 's/^SESSION_DRIVER=database/SESSION_DRIVER=memory/' .env
sed -i 's/^CACHE_STORE=database/CACHE_STORE=memory/' .env
sed -i 's/^QUEUE_CONNECTION=database/QUEUE_CONNECTION=sync/' .env
python3 - <<'PY'
import base64, os, re

path = ".env"
text = open(path).read()
key = "APP_KEY=base64:" + base64.b64encode(os.urandom(32)).decode()
text = re.sub(r"^APP_KEY=.*$", key, text, count=1, flags=re.M)
open(path, "w").write(text)
PY

python3 - <<'PY'
path = "src/routes/web.rs"
text = open(path).read()
if "/plaintext" not in text:
    text = text.replace(
        '    route.get("/", welcome::show);',
        '''    route.get("/", welcome::show);
    route.get("/plaintext", async || "Hello, World!");
    route.get("/html", async || {
        let mut out = String::from(
            "<!DOCTYPE html><html lang=\\"en\\"><head><meta charset=\\"UTF-8\\"><title>Benchmark</title></head><body><ul>",
        );
        for i in 1..=10 {
            out.push_str(&format!("<li>Item {}</li>", i));
        }
        out.push_str("</ul></body></html>");
        out
    });''',
    )
    open(path, "w").write(text)
print("patched routes/web.rs")
PY

echo "ready: cargo build --release (from $APP)"
