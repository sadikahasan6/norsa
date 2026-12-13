#!/usr/bin/env python3
"""Summarize bench/results/raw/*.json (autocannon runs) into a markdown table.

Takes the median requests/sec and average latency across the repeated runs
of each (framework, endpoint) pair. Writes results/summary.md and prints it.
"""

import json
import statistics
import sys
from pathlib import Path

RAW = Path(__file__).resolve().parent / "results/raw"
FRAMEWORKS = ["norsa", "axum", "django", "sveltekit", "ziex", "laravel"]
ENDPOINTS = ["plaintext", "html"]


def load(name, ep):
    rows = []
    for path in sorted(RAW.glob(f"{name}-{ep}-run*.json")):
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        rows.append(data)
    return rows


def median(rows, *keys):
    values = []
    for row in rows:
        cur = row
        for key in keys:
            cur = cur.get(key) if isinstance(cur, dict) else None
            if cur is None:
                break
        if isinstance(cur, (int, float)):
            values.append(cur)
    return statistics.median(values) if values else None


def main():
    lines = [
        "| Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |",
        "|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|",
    ]
    any_data = False
    for name in FRAMEWORKS:
        for ep in ENDPOINTS:
            rows = load(name, ep)
            if not rows:
                continue
            any_data = True
            rps = median(rows, "requests", "average")
            avg = median(rows, "latency", "average")
            p99 = median(rows, "latency", "p99")
            errors = sum(int(r.get("errors", 0)) for r in rows)
            # autocannon reports throughput in bytes/sec (headers included);
            # bytes/response is throughput / requests, per run, then median.
            ratios = []
            for row in rows:
                thr = (row.get("throughput") or {}).get("average")
                req = (row.get("requests") or {}).get("average")
                if isinstance(thr, (int, float)) and isinstance(req, (int, float)) and req > 0:
                    ratios.append(thr / req)
            per_resp = statistics.median(ratios) if ratios else None
            fmt = lambda v, spec="{:,.0f}": (spec.format(v) if v is not None else "—")
            lines.append(
                "| %s | /%s | %s | %s | %s | %s | %s |"
                % (
                    name,
                    ep,
                    fmt(rps),
                    fmt(avg, "{:.2f}"),
                    fmt(p99, "{:.2f}"),
                    fmt(per_resp),
                    errors if errors else "0",
                )
            )
    table = "\n".join(lines) + "\n"
    if not any_data:
        print("no raw results found in %s" % RAW, file=sys.stderr)
        return 1
    out = RAW.parent / "summary.md"
    out.write_text(table, encoding="utf-8")
    print(table)
    print("wrote %s" % out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
