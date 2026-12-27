#!/usr/bin/python3
"""Compares two commits' speed and memory use.

usage: perf/compare.py BASE [HEAD] [--rounds N] [--iterations N]

Builds both (ReleaseSafe) in temporary git worktrees, alternates their
benchmark and end-to-end runs, and prints a table. Exits 1 if a hot-path
time is worse by more than 5% and by more than an absolute floor: 20 us end
to end, 2 us for a micro-benchmark. It must also be worse in every round, which
is what separates a regression from noise.

The daemon's memory is held to limits too, by the same rule. See LIMITS.
"""
import argparse
import json
import os
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
# `first-mixed` is only timed once each round, so it varies too much.
NOT_GATED = {"startup-to-first-frame", "scan-apps", "first-mixed"}
# How much worse is a regression: by more than this fraction, and by more than
# this much. In nanoseconds, or KiB for memory.
E2E_LIMIT, BENCH_LIMIT = (0.05, 20_000), (0.05, 2_000)
LIMITS = {
    # Varies by up to about 40 KiB.
    "own-memory-kib": (0, 64),
    "own-memory-mixed-kib": (0, 64),
    # Varies by over 100 KiB. This is to catch a new library, or the like.
    "rss-kib": (0.05, 256),
}


def run_json(cmd, cwd):
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, text=True)
    try:
        out = p.communicate()[0]
    finally:
        if p.poll() is None:
            p.terminate()  # not kill: e2e.py has a session to clean up
            p.wait()
    if p.returncode:
        sys.exit(f"{cmd[0]} {cmd[1:2]} failed")
    return [json.loads(l) for l in out.splitlines() if l.startswith("{")]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("base")
    ap.add_argument("head", nargs="?", default="HEAD")
    ap.add_argument("--base-optimize", default="ReleaseSafe", help="how BASE is built, if not as xfjmp ships now")
    ap.add_argument("--rounds", type=int, default=6)
    ap.add_argument("--iterations", type=int, default=15)
    args = ap.parse_args()

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    tmp = tempfile.mkdtemp(prefix="xfjmp-perf-")
    trees, data, bench = {}, {}, set()
    try:
        for side, ref, mode in (("base", args.base, args.base_optimize), ("head", args.head, "ReleaseSafe")):
            tree = trees[side] = os.path.join(tmp, side)
            subprocess.check_call(["git", "-C", REPO, "worktree", "add", "-q", "--detach", tree, ref])
            subprocess.check_call(["zig", "build", f"-Doptimize={mode}", "install", "bench-build"], cwd=tree)
        sides = ("base", "head")
        binaries = [os.path.join(trees[s], "zig-out/bin/xfjmp") for s in sides]
        for n in range(args.rounds):
            print(f"round {n + 1}/{args.rounds}", file=sys.stderr)
            # Swap the order each round, so drift doesn't favour one side.
            order = sides if n % 2 == 0 else sides[::-1]
            rows = []
            for side in order:
                for r in run_json(["zig-out/bin/xfjmp-bench"], trees[side]):
                    bench.add(r["name"])
                    rows.append((side, r))
            # The same driver and session for both: only the binary differs.
            e2e = run_json([sys.executable, os.path.join(HERE, "e2e.py"), *(binaries if n % 2 == 0 else binaries[::-1]),
                            "--iterations", str(args.iterations)], REPO)
            rows += [(order[r["side"]], r) for r in e2e]
            for side, r in rows:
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
        scale = 1 if name.endswith("-kib") else 1000
        if len(d) < 2:
            side, v = next(iter(d.items()))
            print(f"{name:24}  only in {side}: {statistics.median(v['median']) / scale:.1f}")
            continue
        m = {s: statistics.median(d[s]["median"]) for s in d}
        p = {s: statistics.median(d[s]["p95"]) for s in d}
        deltas = [h - b for b, h in zip(d["base"]["median"], d["head"]["median"])]
        delta = statistics.median(deltas)
        fraction, floor = LIMITS.get(name, BENCH_LIMIT if name in bench else E2E_LIMIT)
        bad = name not in NOT_GATED and min(deltas) > 0 and delta > fraction * m["base"] and delta > floor
        if bad:
            failed.append(name)
        print(f"{name:24}{m['base'] / scale:11.1f}{m['head'] / scale:11.1f}{delta / m['base']:+9.1%}"
              f"{p['base'] / scale:11.1f}{p['head'] / scale:11.1f}{'  WORSE' if bad else ''}")
    print("times in us; memory in KiB")
    if failed:
        sys.exit("regressed: " + ", ".join(failed))


main()
