#!/usr/bin/env python3
"""Summarize one benchmark session into a markdown table.

Results live in bench/results/raw/<session>/. A session is one clean run of
the harness, so stale files from earlier dates can never mix into a median.
Pass a session name as the first argument, or set BENCH_SESSION. With neither,
the newest session folder is used.

Takes the median requests/sec and average latency across the repeated runs
of each (framework, endpoint) pair and also prints the min-max spread.
Writes results/summary.md and prints it.
"""

import json
import os
import re
import statistics
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent
RAW_ROOT = ROOT / "results/raw"
FRAMEWORKS = ["norsa", "axum", "django", "sveltekit", "ziex", "laravel"]
ENDPOINTS = ["plaintext", "html"]


def find_session():
    if len(sys.argv) > 1 and sys.argv[1].strip():
        return sys.argv[1].strip()
    env = os.environ.get("BENCH_SESSION", "").strip()
    if env:
        return env
    sessions = []
    if RAW_ROOT.is_dir():
        for child in RAW_ROOT.iterdir():
            if child.is_dir() and any(child.glob("*-run*.json")):
                sessions.append(child)
    if sessions:
        sessions.sort(key=lambda p: p.name)
        return sessions[-1].name
    # Legacy layout: JSON files directly under results/raw/.
    return None


def load(raw, name, ep):
    rows = []
    for path in sorted(raw.glob(f"{name}-{ep}-run*.json")):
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


def read_session_meta(raw):
    meta_path = raw / "session-meta.txt"
    if not meta_path.is_file():
        return {}
    meta = {}
    for line in meta_path.read_text(encoding="utf-8").splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            meta[key.strip()] = value.strip()
    return meta


def main():
    session = find_session()
    raw = RAW_ROOT / session if session else RAW_ROOT
    if not raw.is_dir():
        print("no raw results found in %s" % raw, file=sys.stderr)
        return 1

    meta = read_session_meta(raw)
    records = []
    spread_lines = []
    for name in FRAMEWORKS:
        for ep in ENDPOINTS:
            rows = load(raw, name, ep)
            if not rows:
                continue
            rps_values = [
                r["requests"]["average"]
                for r in rows
                if isinstance(r.get("requests"), dict)
                and isinstance(r["requests"].get("average"), (int, float))
            ]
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
                "per_resp": per_resp, "errors": errors, "runs": len(rows),
            })
            if rps_values and max(rps_values) > 0:
                lo, hi = min(rps_values), max(rps_values)
                spread = (hi - lo) / statistics.median(rps_values) * 100
                spread_lines.append(
                    "  %-10s /%-9s %d runs, min %s, max %s (spread %.1f%% of median)"
                    % (name, ep, len(rows), f"{lo:,.0f}", f"{hi:,.0f}", spread)
                )

    if not records:
        print("no raw results found in %s" % raw, file=sys.stderr)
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

    lines = []
    if session:
        lines.append("Session: %s" % session)
    if meta.get("started"):
        lines.append("Started: %s" % meta["started"])
    if meta.get("cpus"):
        host = meta.get("uname", "unknown host")
        lines.append("Host: %s, %s CPUs, autocannon %s, %s loadgen workers, %s connections, %s s x %s runs"
                     % (host, meta["cpus"], meta.get("autocannon", "?"),
                        meta.get("loadgen_workers", "?"), meta.get("connections", "?"),
                        meta.get("duration_seconds", "?"), meta.get("runs", "?")))
    if lines:
        lines.append("")
    lines.extend([
        "| Place | Framework | Endpoint | Median req/s | Avg latency (ms) | p99 latency (ms) | Bytes/resp | Errors |",
        "|------:|-----------|----------|-------------:|-----------------:|-----------------:|-----------:|-------:|",
    ])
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
    if spread_lines:
        lines.append("")
        lines.append("Run-to-run spread:")
        lines.extend(spread_lines)
    table = "\n".join(lines) + "\n"
    out = ROOT / "results/summary.md"
    out.write_text(table, encoding="utf-8")
    print(table)
    print("wrote %s" % out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
