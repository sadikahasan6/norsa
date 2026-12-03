#!/usr/bin/env python3
"""Aggregate raw client.py measurements into RESULTS.md and results.json."""

from __future__ import annotations

import hashlib
import json
import os
import platform
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

STACKS = ["norsa", "axum", "ziex", "sveltekit", "django", "zig-native", "laravel", "rust"]
LABELS = {
    "norsa": "Norsa (production)",
    "axum": "Axum (Rust)",
    "ziex": "Ziex (Zig)",
    "sveltekit": "SvelteKit (Bun)",
    "django": "Django (gunicorn)",
    "zig-native": "Native Zig",
    "laravel": "Laravel (PHP)",
    "rust": "Rust (axum)",
}
ENDPOINTS = [
    ("root", "GET /"),
    ("user", "GET /user/123"),
    ("query", "GET /query?n=42"),
]


def command(*parts: str) -> str:
    try:
        return subprocess.run(parts, capture_output=True, text=True, timeout=30,
                              check=True).stdout.strip().splitlines()[0]
    except Exception:
        return "unknown"


def cpu_model() -> str:
    try:
        text = Path("/proc/cpuinfo").read_text()
        match = re.search(r"^model name\s*:\s*(.+)$", text, re.MULTILINE)
        if match:
            return match.group(1).strip()
    except OSError:
        pass
    return platform.processor() or "unknown"


def package_version(path: Path) -> str:
    try:
        return json.loads(path.read_text()).get("version", "unknown")
    except Exception:
        return "unknown"


def environment(bench: Path) -> dict:
    root = bench.parent
    raw_dir = bench / "results/raw"
    raw_files = list(raw_dir.glob("*.json")) if raw_dir.exists() else []
    measured = (datetime.fromtimestamp(max(p.stat().st_mtime for p in raw_files), timezone.utc)
                if raw_files else datetime.now(timezone.utc))
    return {
        "measured_at_utc": measured.isoformat(timespec="seconds"),
        "platform": platform.platform(),
        "cpu": cpu_model(),
        "logical_cpus": os.cpu_count() or 0,
        "versions": {
            "zig": command("zig", "version"),
            "rustc": command("rustc", "--version"),
            "cargo": command("cargo", "--version"),
            "axum": "0.8.9",
            "node": command("node", "--version"),
            "npm": command("npm", "--version"),
            "bun": command("bun", "--version"),
            "adapter_bun": package_version(
                bench / "apps/sveltekit/node_modules/@sveltejs/adapter-bun/package.json"),
            "sveltekit": package_version(
                bench / "apps/sveltekit/node_modules/@sveltejs/kit/package.json"),
            "svelte": package_version(
                bench / "apps/sveltekit/node_modules/svelte/package.json"),
            "ziex": "0.1.0",
            "python": command("python3", "--version"),
            "django": command(str(bench / "apps/django/.venv/bin/python"),
                              "-c", "import django;print(django.get_version())"),
            "gunicorn": command(str(bench / "apps/django/.venv/bin/gunicorn"), "--version"),
        },
        "fixtures_sha256": {
            path.name: hashlib.sha256(path.read_bytes()).hexdigest()
            for path in sorted((bench / "fixtures").glob("*"))
        },
        "commands": {
            "norsa": "zig build && (cd benchmarks/apps/norsa && ../../../zig-out/bin/ns build --binary && ./norsa-server --host 127.0.0.1 --port 9100)",
            "axum": "cd benchmarks/apps/axum && cargo build --release && ./target/release/norsa-bench-axum 9101",
            "ziex": "cd benchmarks/apps/ziex && zig build -Doptimize=ReleaseFast && PORT=9105 ./zig-out/bin/ziex_app",
            "sveltekit": "cd benchmarks/apps/sveltekit && bun install --frozen-lockfile && bun run --bun build && BUN_ENV=production PORT=9102 bun ./build",
            "django": "cd benchmarks/apps/django && uv venv --python 3.14 .venv && uv pip install --python .venv/bin/python -r requirements.txt && .venv/bin/gunicorn --bind 127.0.0.1:9103 --workers 2 --threads 4 bench.wsgi:application",
            "zig-native": "cd benchmarks/apps/zig-native && zig build-exe main.zig -O ReleaseFast -femit-bin=zig-native-server && ./zig-native-server --port 9104",
            "laravel": "cd benchmarks/apps/laravel && php -S 127.0.0.1:9106 server.php",
            "rust": "cd benchmarks/apps/rust && cargo build --release && ./target/release/norsa-bench-rust 9107",
        },
    }


def cell(raw: Path, stack: str, endpoint: str) -> dict | None:
    path = raw / f"{stack}__{endpoint}.json"
    if not path.exists():
        return None
    return json.loads(path.read_text())


def fmt(value: float) -> str:
    return f"{value:,.0f}" if value >= 100 else f"{value:,.1f}"


def table(headers: list[str], rows: list[list[str]]) -> str:
    out = ["| " + " | ".join(headers) + " |",
           "| " + " | ".join("---" for _ in headers) + " |"]
    out += ["| " + " | ".join(row) + " |" for row in rows]
    return "\n".join(out)


def main() -> int:
    raw = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).parent / "results/raw"
    bench = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(__file__).parent

    data = {
        "environment": environment(bench),
        "results": {},
    }
    for stack in STACKS:
        data["results"][stack] = {}
        for ep, _ in ENDPOINTS:
            entry = cell(raw, stack, ep)
            if entry is not None:
                data["results"][stack][ep] = entry

    (bench / "results.json").write_text(json.dumps(data, indent=2) + "\n")

    env = data["environment"]
    versions = env["versions"]
    md: list[str] = []
    md.append("# Real benchmark results — Norsa vs Axum, Ziex, SvelteKit (Bun), Django, native Zig")
    md.append("")
    sample = next((c for s in STACKS for c in data["results"][s].values()), {})
    md.append(
        f"Measured {env['measured_at_utc']} on **{env['cpu']}** "
        f"({env['logical_cpus']} logical CPUs), {env['platform']}. "
        "All endpoints were verified byte-for-byte before timing. "
        f"Each cell is the median of {len(sample.get('trials', []))} trials; "
        f"each trial had a {sample.get('warmup_seconds', '?')}s warmup and a "
        f"{sample.get('duration_seconds', '?')}s measurement window at "
        f"{sample.get('concurrency', '?')} keep-alive connections."
    )
    md.append("")
    md.append("Versions: " + ", ".join([
        f"Zig {versions['zig']}", versions["rustc"], "axum 0.8.9",
        f"Ziex {versions['ziex']}", f"Bun {versions['bun']}",
        f"adapter-bun {versions['adapter_bun']}", f"SvelteKit {versions['sveltekit']}",
        versions["python"], f"Django {versions['django']}",
        "gunicorn " + (re.search(r"(\d+\.\d+\.\d+)", versions["gunicorn"]).group(1)
                       if re.search(r"(\d+\.\d+\.\d+)", versions["gunicorn"]) else "unknown"),
    ]) + ".")
    md.append("")
    md.append("## Throughput (median requests/second, higher is better)")
    md.append("")
    md.append(table(
        ["Stack"] + [label for _, label in ENDPOINTS],
        [[LABELS[s]] + [
            fmt(data["results"][s][ep]["median_throughput_rps"])
            if ep in data["results"][s] else "n/a"
            for ep, _ in ENDPOINTS
        ] for s in STACKS],
    ))
    md.append("")
    for key, title in [("median_p50_ms", "Median p50 latency (ms, lower is better)"),
                       ("median_p99_ms", "Median p99 latency (ms, lower is better)")]:
        md.append(f"## {title}")
        md.append("")
        md.append(table(
            ["Stack"] + [label for _, label in ENDPOINTS],
            [[LABELS[s]] + [
                f"{data['results'][s][ep][key]:.3f}" if ep in data["results"][s] else "n/a"
                for ep, _ in ENDPOINTS
            ] for s in STACKS],
        ))
        md.append("")

    # Honest interpretation, computed from the measurements.
    md.append("## Interpretation")
    md.append("")
    for ep, label in ENDPOINTS:
        present = [(s, data["results"][s][ep]["median_throughput_rps"])
                   for s in STACKS if ep in data["results"][s]]
        if not present:
            continue
        present.sort(key=lambda pair: pair[1], reverse=True)
        winner, value = present[0]
        norsa = dict(present).get("norsa")
        axum_rps = dict(present).get("axum")
        beat_axum = (f" and beat Axum's {fmt(axum_rps)} req/s"
                     if axum_rps is not None and norsa is not None and norsa > axum_rps
                     else "")
        relative = (f" Norsa reached {fmt(norsa)} req/s "
                    f"({norsa / value:.2f}× the winner){beat_axum}."
                    if norsa and norsa != value else
                    " Norsa was the fastest." if winner == "norsa" else "")
        md.append(f"- **{label}:** fastest is **{LABELS[winner]}** at {fmt(value)} req/s.{relative}")
    md.append("")
    md.append(
        "Each stack serves the exact same response bytes (fixture SHA-256 values are in `results.json`), "
        "so response size cannot explain the differences. The HTML payloads are ~9 KB because Norsa's "
        "production renderer injects its client runtime; the other five stacks serve the captured "
        "Norsa output verbatim. `/user/123` exercises a real dynamic route on every stack: "
        "Norsa renders it from page sources on the first anonymous GET and then reuses the cached "
        "document, while the other five stacks render on every request. "
        "`/query?n=42` computes n×n at request time on all stacks except Norsa, whose standalone "
        "server can only serve an extensionless `public/query` file — the JSON there is precomputed "
        "for the fixed benchmark input and served with `application/octet-stream`, which every "
        "other stack deliberately matches so headers are identical too. "
        "The Python client uses 8 keep-alive connections; framework concurrency models differ "
        "(Norsa/Ziex/native Zig: thread per connection; Axum/SvelteKit: async runtime; "
        "Django: 2 gunicorn workers × 4 threads). Treat these as end-to-end microbenchmarks of "
        "the default production setups on one small machine, not as absolute capacity figures."
    )
    md.append("")
    md.append("See `README.md` for layout and reproduction commands; `results.json` contains every trial.")
    (bench / "RESULTS.md").write_text("\n".join(md) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
