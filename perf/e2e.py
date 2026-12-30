#!/usr/bin/python3
"""End-to-end timings of an xfjmp binary, in a private Xvfb session.

usage: perf/e2e.py path/to/xfjmp [path/to/another] [--iterations N]

Given two binaries, it alternates between them in the same session.

Prints one JSON object per measurement, in nanoseconds (memory in KiB).
"""
import argparse
import json
import os
import statistics
import subprocess
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "test"))
import session
from session import keys, popup_open, wait_for

WORKSPACES, WINDOWS, APPS = 13, 40, 300
QUERY = "firefox"
# Titles that the main font can't draw alone: symbols, as terminal programs
# use, and other scripts. Some are long enough to be cut short.
MIXED = ("\u2733 Firefox \u25d0 building", "Firefox \u65e5\u672c\u8a9e\u306e\u30a6\u30a3\u30f3\u30c9\u30a6",
         "\U0001f98a Firefox \U0001f680 notes", "Firefox " + "\u4e2d\u6587 \u2713 mixed " * 12)
WORDS = ("Text Terminal Image Viewer Firefox Web Browser Settings Manager Disk File Music Network Monitor Archive "
         "Video Player Office Writer Calculator").split()


def word(n):
    return WORDS[(n * 7919 + n // 20 * 31) % len(WORDS)]


def write_apps():
    apps = os.path.join(os.environ["XDG_DATA_HOME"], "applications")
    for i in range(APPS):
        with open(os.path.join(apps, f"app{i:03}.desktop"), "w") as f:
            f.write(f"[Desktop Entry]\nType=Application\nName={word(i)} {word(i + 11)} {i}\n"
                    f"GenericName={word(i + 3)} {word(i + 5)}\n"
                    f"Keywords={';'.join(word(i + k) for k in (1, 2, 4, 6, 8, 9))};\nExec=/bin/true\n"
                    + "".join(f"Comment[l{n}]=A translated comment of ordinary length\n" for n in range(40)))


class Daemon(session.Daemon):
    """One binary's daemon, with its timings."""

    def __init__(self, binary, name, spawn):
        super().__init__(binary, name, spawn, steady=True)
        self.results = {}

    def record(self, name, *values):
        self.results.setdefault(name, []).extend(values)

    def start(self):
        self.record("startup-to-first-frame", super().start())

    def open_and_type(self, command, label=None):
        before = len(self.lines())
        if not self.request(command):
            sys.exit("e2e: daemon is gone")
        wait_for(f"{command} to open", lambda: len(self.lines()) > before)
        keys(*QUERY)
        want = before + 1 + len(QUERY)
        wait_for(f"{command} key frames", lambda: len(self.lines()) >= want)
        keys("Escape")
        time.sleep(0.03)  # let the windows underneath settle
        got = [l.split() for l in self.lines()[before:]]
        if len(got) != 1 + len(QUERY) or got[0][0] != command or any(g[0] != "key" for g in got[1:]):
            sys.exit(f"e2e: unexpected trace: {got}")
        self.record(f"open-{label or command}", int(got[0][1]))
        self.record(f"key-{label or command}", *(int(g[1]) for g in got[1:]))

    def rotate(self):
        """Times rotating to each Mode; records nothing if the binary can't."""
        before = len(self.lines())
        self.request("jump")
        wait_for("jump to open", lambda: len(self.lines()) > before)
        modes = ("workspaces", "launch", "windows", "jump")
        keys(*["Right"] * len(modes))
        wait_for("rotate frames", lambda: len(self.lines()) >= before + 1 + len(modes))
        keys("Escape")
        time.sleep(0.03)
        for mode, line in zip(modes, self.lines()[before + 1:]):
            label, ns = line.split()
            if label == "rotate":
                self.record(f"rotate-{mode}", int(ns))

    def supports(self, command):
        usage = subprocess.run([self.binary, "--help"], stderr=subprocess.PIPE, text=True).stderr
        return f"xfjmp {command}" in usage or command == "jump"

    def time_client(self):
        t0 = time.perf_counter_ns()
        subprocess.check_call([self.binary, "jump"], env=self.env)
        self.record("client", time.perf_counter_ns() - t0)


def measure(args, spawn):
    write_apps()
    daemons = [Daemon(b, i, spawn) for i, b in enumerate(args.binaries)]

    def alternate(n, action):
        for i in range(n):
            for d in daemons if i % 2 == 0 else daemons[::-1]:
                action(d)

    def restart(d):
        d.start()
        d.stop()

    alternate(10, restart)
    for d in daemons:
        d.start()
        if not popup_open():
            sys.exit("e2e: no popup after a jump request")
        keys("Escape")
        wait_for("popup to close on Escape", lambda: not popup_open())
    for command in ("jump", "windows", "workspaces", "launch"):
        having = [d for d in daemons if d.supports(command)]
        # Warm up first, then forget those samples.
        for d in having:
            d.open_and_type(command)
            del d.results[f"open-{command}"], d.results[f"key-{command}"]
        alternate(args.iterations, lambda d: d in having and d.open_and_type(command))

    for d in daemons:
        d.rotate()
        for name in [n for n in d.results if n.startswith("rotate-")]:
            del d.results[name]
    alternate(args.iterations, Daemon.rotate)

    # The client, with Jump Mode already open so the daemon does nothing.
    for d in daemons:
        d.request("jump")
        wait_for("popup", popup_open)
        for _ in range(args.iterations * 2):
            d.time_client()
        keys("Escape")
        time.sleep(0.05)
        own, total = d.memory()
        d.record("own-memory-kib", own)
        d.record("rss-kib", total)

    # Last, so that the fonts this needs don't count in the rest.
    ids = [l.split()[0] for l in session.out("wmctrl", "-l").splitlines()]
    for i, w in enumerate(ids):
        subprocess.check_call(["xdotool", "set_window", "--name", f"{MIXED[i % len(MIXED)]} {i}", str(int(w, 16))])
    time.sleep(0.3)
    for d in daemons:
        d.open_and_type("windows", "mixed")
        # The first opening of all loads the fonts.
        d.results["first-mixed"] = d.results.pop("open-mixed")
        del d.results["key-mixed"]
    alternate(args.iterations, lambda d: d.open_and_type("windows", "mixed"))
    for d in daemons:
        d.record("own-memory-mixed-kib", d.memory()[0])
    for side, d in enumerate(daemons):
        d.stop()
        for name, v in d.results.items():
            v.sort()
            print(json.dumps({"name": name, "side": side, "median": int(statistics.median(v)),
                              "p95": v[len(v) * 95 // 100], "n": len(v)}))


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("binaries", nargs="+", metavar="binary", type=os.path.abspath)
    ap.add_argument("--iterations", type=int, default=100)
    ap.add_argument("--inner", action="store_true", help=argparse.SUPPRESS)
    a = ap.parse_args()
    session.run(lambda spawn: measure(a, spawn), WORKSPACES, WINDOWS, steady=True)
