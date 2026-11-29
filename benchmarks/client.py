#!/usr/bin/env python3
"""Threaded, keep-alive HTTP load generator using only the Python standard library.

Every stack in this benchmark is measured with this exact client: N worker threads,
each holding one persistent HTTP/1.1 connection, issuing requests back-to-back for a
fixed wall-clock duration. Latency is measured around the full request/response
exchange (headers + body). Throughput is measured over the whole measurement window,
including the final in-flight requests.

Usage:
    python3 client.py --port 9100 --path / --expect ../fixtures/index.html \
        --concurrency 8 --warmup 1 --duration 5 --trials 3 --json-out out.json
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import statistics
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable


@dataclass
class Result:
    label: str
    url: str
    path: str
    concurrency: int
    duration: float
    warmup: float
    trials: list[dict] = field(default_factory=list)

    def summary(self) -> dict:
        def median(key: str) -> float:
            return statistics.median(t[key] for t in self.trials)

        ok = all(t["errors"] == 0 for t in self.trials)
        return {
            "label": self.label,
            "path": self.path,
            "concurrency": self.concurrency,
            "duration_seconds": self.duration,
            "warmup_seconds": self.warmup,
            "trials": self.trials,
            "median_throughput_rps": round(median("throughput_rps"), 1),
            "median_p50_ms": round(median("p50_ms"), 3),
            "median_p95_ms": round(median("p95_ms"), 3),
            "median_p99_ms": round(median("p99_ms"), 3),
            "all_trials_clean": ok,
        }


def percentile(sorted_values: list[float], fraction: float) -> float:
    if not sorted_values:
        return 0.0
    idx = min(len(sorted_values) - 1, max(0, int(fraction * len(sorted_values))))
    return sorted_values[idx]


def exchange(conn: http.client.HTTPConnection, path: str) -> tuple[int, bytes, str]:
    conn.request("GET", path, headers={"Connection": "keep-alive"})
    response = conn.getresponse()
    body = response.read()
    return response.status, body, response.getheader("content-type", "")


def verify(host: str, port: int, path: str, expected: bytes | None,
           expected_status: int, expected_content_type: str | None) -> dict:
    conn = http.client.HTTPConnection(host, port, timeout=10)
    try:
        status, body, content_type = exchange(conn, path)
    finally:
        conn.close()
    info = {
        "status": status,
        "body_bytes": len(body),
        "content_type": content_type,
        "sha256": hashlib.sha256(body).hexdigest(),
    }
    if status != expected_status:
        raise RuntimeError(f"verification failed: status {status}, expected {expected_status}")
    if expected is not None and body != expected:
        raise RuntimeError(
            f"verification failed: body mismatch ({len(body)} bytes, "
            f"sha256 {info['sha256']}; expected {len(expected)} bytes, "
            f"sha256 {hashlib.sha256(expected).hexdigest()})"
        )
    if expected_content_type is not None and content_type != expected_content_type:
        raise RuntimeError(
            f"verification failed: content-type {content_type!r}, "
            f"expected {expected_content_type!r}"
        )
    return info


def run_phase(host: str, port: int, path: str, workers: int, duration: float,
              budget: int | None) -> dict:
    barrier = threading.Barrier(workers + 1)
    latencies: list[list[int]] = [[] for _ in range(workers)]
    errors = [0] * workers
    stop = threading.Event()
    counts = [0] * workers

    def worker(index: int) -> None:
        conn = http.client.HTTPConnection(host, port, timeout=10)
        mine = latencies[index]
        try:
            barrier.wait()  # all threads start together
            while not stop.is_set() and (budget is None or counts[index] < budget):
                start = time.perf_counter_ns()
                try:
                    conn.request("GET", path, headers={"Connection": "keep-alive"})
                    response = conn.getresponse()
                    response.read()
                    if response.status != 200:
                        errors[index] += 1
                except Exception:
                    errors[index] += 1
                    try:
                        conn.close()
                    except Exception:
                        pass
                    conn = http.client.HTTPConnection(host, port, timeout=10)
                mine.append(time.perf_counter_ns() - start)
                counts[index] += 1
        finally:
            conn.close()

    threads = [threading.Thread(target=worker, args=(i,), daemon=True) for i in range(workers)]
    for thread in threads:
        thread.start()
    barrier.wait()
    started = time.perf_counter()
    time.sleep(duration)
    stop.set()
    for thread in threads:
        thread.join()
    elapsed = time.perf_counter() - started

    all_latencies = sorted(value for thread_latencies in latencies for value in thread_latencies)
    total = len(all_latencies)
    ms = [value / 1e6 for value in all_latencies]
    return {
        "requests": total,
        "errors": sum(errors),
        "elapsed_seconds": round(elapsed, 6),
        "throughput_rps": round(total / elapsed, 1),
        "p50_ms": round(percentile(ms, 0.50), 3),
        "p95_ms": round(percentile(ms, 0.95), 3),
        "p99_ms": round(percentile(ms, 0.99), 3),
        "min_ms": round(ms[0], 3) if ms else 0.0,
        "max_ms": round(ms[-1], 3) if ms else 0.0,
        "mean_ms": round(statistics.fmean(ms), 3) if ms else 0.0,
    }


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--path", default="/")
    parser.add_argument("--label", default="")
    parser.add_argument("--concurrency", type=int, default=8)
    parser.add_argument("--duration", type=float, default=5.0)
    parser.add_argument("--warmup", type=float, default=1.0)
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--max-requests", type=int, default=None,
                        help="optional per-worker request cap")
    parser.add_argument("--expect", type=Path, default=None,
                        help="file whose exact bytes the endpoint must return")
    parser.add_argument("--expect-status", type=int, default=200)
    parser.add_argument("--expect-content-type", default=None)
    parser.add_argument("--json-out", type=Path, default=None)
    parser.add_argument("--verify-only", action="store_true")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    expected = args.expect.read_bytes() if args.expect else None
    try:
        info = verify(args.host, args.port, args.path, expected,
                      args.expect_status, args.expect_content_type)
    except Exception as error:
        print(f"VERIFY FAILED {args.path}: {error}", file=sys.stderr)
        return 2
    print(f"verified {args.path}: status={info['status']} bytes={info['body_bytes']} "
          f"content-type={info['content_type']!r} sha256={info['sha256'][:12]}", flush=True)
    if args.verify_only:
        return 0

    result = Result(
        label=args.label,
        url=f"http://{args.host}:{args.port}{args.path}",
        path=args.path,
        concurrency=args.concurrency,
        duration=args.duration,
        warmup=args.warmup,
    )
    for trial in range(1, args.trials + 1):
        if args.warmup > 0:
            run_phase(args.host, args.port, args.path, args.concurrency, args.warmup, None)
        measured = run_phase(args.host, args.port, args.path, args.concurrency,
                             args.duration, args.max_requests)
        measured["trial"] = trial
        result.trials.append(measured)
        print(f"  trial {trial}: {measured['throughput_rps']:>10.1f} req/s  "
              f"p50 {measured['p50_ms']:>7.3f} ms  p99 {measured['p99_ms']:>7.3f} ms  "
              f"requests={measured['requests']} errors={measured['errors']}", flush=True)

    summary = result.summary()
    print(f"MEDIAN {args.path}: {summary['median_throughput_rps']:.1f} req/s  "
          f"p50 {summary['median_p50_ms']:.3f} ms  p99 {summary['median_p99_ms']:.3f} ms",
          flush=True)
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(summary, indent=2) + "\n")
    return 0 if summary["all_trials_clean"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
