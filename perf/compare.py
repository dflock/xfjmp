#!/usr/bin/python3
"""Compares two commits' performance.

usage: perf/compare.py BASE [HEAD] [--rounds N] [--iterations N]

Builds both (ReleaseSmall) in temporary git worktrees, alternates their
benchmark and end-to-end runs, and prints a table. Exits 1 if a hot-path
time is worse by more than 5% and by more than an absolute floor: 50 us end
to end, 2 us for a micro-benchmark.
"""
import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
NOT_GATED = {"startup-to-first-frame", "rss-kib"}


def run_json(cmd, cwd):
    out = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, text=True, check=True).stdout
    return [json.loads(l) for l in out.splitlines() if l.startswith("{")]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("base")
    ap.add_argument("head", nargs="?", default="HEAD")
    ap.add_argument("--rounds", type=int, default=4)
    ap.add_argument("--iterations", type=int, default=50)
    args = ap.parse_args()

    tmp = tempfile.mkdtemp(prefix="xfjmp-perf-")
    trees, data, bench = {}, {}, set()
    try:
        for side, ref in (("base", args.base), ("head", args.head)):
            tree = trees[side] = os.path.join(tmp, side)
            subprocess.check_call(["git", "-C", REPO, "worktree", "add", "-q", "--detach", tree, ref])
            subprocess.check_call(["zig", "build", "-Doptimize=ReleaseSmall", "install", "bench-build"], cwd=tree)
        for n in range(args.rounds):
            # Swap the order each round, so drift doesn't favour one side.
            for side in (("base", "head") if n % 2 == 0 else ("head", "base")):
                print(f"round {n + 1}/{args.rounds}: {side}", file=sys.stderr)
                rows = run_json(["zig-out/bin/xfjmp-bench"], trees[side])
                bench.update(r["name"] for r in rows)
                # The same driver for both sides: only the binary differs.
                rows += run_json([sys.executable, os.path.join(HERE, "e2e.py"),
                                  os.path.join(trees[side], "zig-out/bin/xfjmp"),
                                  "--iterations", str(args.iterations)], REPO)
                for r in rows:
                    d = data.setdefault(r["name"], {}).setdefault(side, {"median": [], "p95": []})
                    d["median"].append(r["median"])
                    d["p95"].append(r["p95"])
    finally:
        for tree in trees.values():
            subprocess.call(["git", "-C", REPO, "worktree", "remove", "--force", tree])
        shutil.rmtree(tmp, ignore_errors=True)

    failed = []
    print(f"{'':24}{'base med':>11}{'head med':>11}{'change':>9}{'base p95':>11}{'head p95':>11}")
    for name, d in data.items():
        scale = 1 if name == "rss-kib" else 1000
        if len(d) < 2:
            side, v = next(iter(d.items()))
            print(f"{name:24}  only in {side}: {statistics.median(v['median']) / scale:.1f}")
            continue
        m = {s: statistics.median(d[s]["median"]) for s in d}
        p = {s: statistics.median(d[s]["p95"]) for s in d}
        delta = m["head"] - m["base"]
        floor = 2_000 if name in bench else 50_000
        bad = name not in NOT_GATED and delta > 0.05 * m["base"] and delta > floor
        if bad:
            failed.append(name)
        print(f"{name:24}{m['base'] / scale:11.1f}{m['head'] / scale:11.1f}{delta / m['base']:+9.1%}"
              f"{p['base'] / scale:11.1f}{p['head'] / scale:11.1f}{'  WORSE' if bad else ''}")
    print("times in us; rss in KiB")
    if failed:
        sys.exit("regressed: " + ", ".join(failed))


main()
