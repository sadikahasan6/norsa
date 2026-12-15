#!/usr/bin/env python3
"""Concurrent load client for a running Norsa server.

Persistent connections per worker thread, so keep-alive and the worker
pool are exercised the way a browser exercises them. Prints key=value
lines (load_req_s, load_p50_ms, ...) for benchmarks/run.sh to collect.

Examples:
  python3 benchmarks/load.py --url http://127.0.0.1:8200/components/button
  python3 benchmarks/load.py --url http://127.0.0.1:4321/_norsa/query \
      --method POST --header 'content-type: application/json' \
      --header 'x-csrf-token: TOKEN' --cookie 'norsa_csrf=TOKEN' \
      --data @body.json --concurrency 10 --requests 200
"""

import argparse
import http.client
import json
import statistics
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlparse

local = threading.local()


def percentile(sorted_values, pct):
    if not sorted_values:
        return 0.0
    idx = min(len(sorted_values) - 1, int(pct / 100 * len(sorted_values)))
    return sorted_values[idx]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True)
    parser.add_argument("--method", default="GET")
    parser.add_argument("--data", help="request body: @file or literal text (with --data-text)")
    parser.add_argument("--data-text", action="store_true", help="treat --data as literal text, not a file")
    parser.add_argument("--header", action="append", default=[], help="'Name: value', repeatable")
    parser.add_argument("--cookie", action="append", default=[], help="'name=value', repeatable")
    parser.add_argument("--concurrency", type=int, default=20)
    parser.add_argument("--requests", type=int, default=400)
    args = parser.parse_args()

    parsed = urlparse(args.url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or 80
    path = parsed.path or "/"
    if parsed.query:
        path += "?" + parsed.query

    body = None
    if args.data is not None:
        if args.data_text:
            body = args.data.encode()
        else:
            with open(args.data, "rb") as fh:
                body = fh.read()

    headers = {}
    for item in args.header:
        name, _, value = item.partition(":")
        headers[name.strip()] = value.strip()
    if args.cookie:
        headers["cookie"] = "; ".join(args.cookie)

    def connection():
        conn = getattr(local, "conn", None)
        if conn is None:
            conn = http.client.HTTPConnection(host, port, timeout=30)
            local.conn = conn
        return conn

    def one(_index):
        # One retry on a fresh connection: a server that idles out a
        # keep-alive socket mid-pool can strand a reused connection, and
        # browsers simply reopen — the retry counts separately below so
        # the race stays visible in the numbers.
        start = time.perf_counter()
        for attempt in range(2):
            conn = connection()
            try:
                conn.request(args.method, path, body, headers)
                response = conn.getresponse()
                response.read()
                elapsed = (time.perf_counter() - start) * 1000
                return (response.status < 400, elapsed, attempt)
            except Exception:
                local.conn = None
                try:
                    conn.close()
                except Exception:
                    pass
        return (False, (time.perf_counter() - start) * 1000, 1)

    start = time.time()
    with ThreadPoolExecutor(max_workers=args.concurrency) as executor:
        results = list(executor.map(one, range(args.requests)))
    elapsed_s = time.time() - start

    ok = sum(1 for success, _, _ in results if success)
    retries = sum(attempts for _, _, attempts in results)
    times = sorted(ms for _, ms, _ in results)
    print(f"load_requests={args.requests}")
    print(f"load_ok={ok}")
    print(f"load_retries={retries}")
    print(f"load_req_s={round(ok / elapsed_s) if elapsed_s > 0 and ok else 'NA'}")
    print(f"load_mean_ms={round(statistics.mean(times), 2) if times else 'NA'}")
    print(f"load_p50_ms={round(percentile(times, 50), 2)}")
    print(f"load_p95_ms={round(percentile(times, 95), 2)}")
    print(f"load_p99_ms={round(percentile(times, 99), 2)}")
    print(f"load_max_ms={round(max(times), 2) if times else 'NA'}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
