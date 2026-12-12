#!/usr/bin/env python3
"""Run a command and report elapsed seconds and peak RSS in KB.

Usage:
  python3 benchmarks/measure.py --out FILE --cwd DIR -- cmd [args...]

Writes "elapsed=X.XX peak_rss_kb=N" to FILE. Command output passes through.
Uses resource.getrusage(RUSAGE_CHILDREN) for peak RSS (Linux).
"""
import argparse
import os
import resource
import subprocess
import sys
import time


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", required=True)
    parser.add_argument("--cwd", default=None)
    parser.add_argument("--label", default="elapsed")
    parser.add_argument("--stdout", default=None)
    parser.add_argument("--stderr", default=None)
    parser.add_argument("cmd", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    cmd = args.cmd
    if cmd and cmd[0] == "--":
        cmd = cmd[1:]
    if not cmd:
        print("no command given", file=sys.stderr)
        sys.exit(2)

    # Reset child usage baseline by forking a trivial child? getrusage accumulates;
    # for a single invocation this is acceptable.
    before = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    start = time.time()
    out_f = open(args.stdout, "w") if args.stdout else None
    err_f = open(args.stderr, "w") if args.stderr else None
    try:
        proc = subprocess.Popen(cmd, cwd=args.cwd, stdout=out_f, stderr=err_f)
        proc.wait()
    finally:
        if out_f:
            out_f.close()
        if err_f:
            err_f.close()
    elapsed = time.time() - start
    after = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    peak = after if after > before else after
    # If ru_maxrss did not increase (already high baseline), fall back to after.
    if peak <= 0:
        peak = after
    with open(args.out, "w") as f:
        f.write(f"{args.label}={elapsed:.2f} peak_rss_kb={peak}\n")
    sys.exit(proc.returncode)


if __name__ == "__main__":
    main()
PY