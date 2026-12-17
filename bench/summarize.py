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


def _place(n):
    # 1 -> 1st, 2 -> 2nd, 3 -> 3rd, 4.. -> Nth
    if 10 <= (n % 100) <= 20:
        suf = "th"
    else:
        suf = {1: "st", 2: "nd", 3: "rd"}.get(n % 10, "th")
    return "%d%s" % (n, suf)


def main():
    records = []
    for name in FRAMEWORKS:
        for ep in ENDPOINTS:
            rows = load(name, ep)
            if not rows:
                continue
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
            records.append({
                "name": name, "ep": ep, "rps": rps, "avg": avg, "p99": p99,
                "per_resp": per_resp, "errors": errors,
            })

    if not records:
        print("no raw results found in %s" % RAW, file=sys.stderr)
        return 1

    # Rank by median req/s within each endpoint (1st = highest).
    ranks = {}
    for ep in ENDPOINTS:
        group = [(id(r), r["rps"]) for r in records if r["ep"] == ep and r["rps"] is not None]
        group.sort(key=lambda x: x[1], reverse=True)
        for place, (rid, _) in enumerate(group, start=1):
            ranks[rid] = place

    # Display grouped by endpoint, ranked by req/s.
    records.sort(key=lambda r: (ENDPOINTS.index(r["ep"]) if r["ep"] in ENDPOINTS else 99, -(r["rps"] or 0)))

    lines = [
        "| Place | Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |",
        "|------:|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|",
    ]
    fmt = lambda v, spec="{:,.0f}": (spec.format(v) if v is not None else "—")
    for r in records:
        place = _place(ranks[id(r)]) if id(r) in ranks else "—"
        lines.append(
            "| %s | %s | /%s | %s | %s | %s | %s | %s |"
            % (
                place,
                r["name"],
                r["ep"],
                fmt(r["rps"]),
                fmt(r["avg"], "{:.2f}"),
                fmt(r["p99"], "{:.2f}"),
                fmt(r["per_resp"]),
                r["errors"] if r["errors"] else "0",
            )
        )
    table = "\n".join(lines) + "\n"
    out = RAW.parent / "summary.md"
    out.write_text(table, encoding="utf-8")
    print(table)
    print("wrote %s" % out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
