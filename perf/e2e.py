#!/usr/bin/python3
"""End-to-end timings of an xfjmp binary, in a private Xvfb session.

usage: perf/e2e.py path/to/xfjmp [path/to/another] [--iterations N]

Given two binaries, it alternates between them in the same session.

Prints one JSON object per measurement, in nanoseconds (RSS in KiB). The
session has its own HOME, D-Bus, xfconf, state and runtime directories, so
it can't touch the real desktop's settings or Workspace History.
"""
import argparse
import json
import os
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import time

WORKSPACES, WINDOWS, APPS = 13, 40, 300
QUERY = "firefox"
WORDS = ("Text Terminal Image Viewer Firefox Web Browser Settings Manager Disk File Music Network Monitor Archive "
         "Video Player Office Writer Calculator").split()


def word(n):
    return WORDS[(n * 7919 + n // 20 * 31) % len(WORDS)]




def wait_for(what, check, timeout=20):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        time.sleep(0.002)
    sys.exit(f"e2e: timed out waiting for {what}")


def outer(args):
    """Starts the private session, then re-runs this script inside it."""
    root = tempfile.mkdtemp(prefix="xfjp-")
    xvfb = None
    spinners = []
    session = None
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    try:
        env = {k: os.environ[k] for k in ("PATH", "LANG") if k in os.environ}
        env["HOME"] = root
        for var, name in (("XDG_RUNTIME_DIR", "run"), ("XDG_CONFIG_HOME", "cfg"), ("XDG_CACHE_HOME", "cache"),
                          ("XDG_STATE_HOME", "state"), ("XDG_DATA_HOME", "data")):
            env[var] = os.path.join(root, name)
            os.mkdir(env[var], 0o700)
        apps = os.path.join(root, "data", "applications")
        os.mkdir(apps)
        for i in range(APPS):
            with open(os.path.join(apps, f"app{i:03}.desktop"), "w") as f:
                f.write(f"[Desktop Entry]\nType=Application\nName={word(i)} {word(i + 11)} {i}\n"
                        f"GenericName={word(i + 3)} {word(i + 5)}\n"
                        f"Keywords={';'.join(word(i + k) for k in (1, 2, 4, 6, 8, 9))};\nExec=/bin/true\n"
                        + "".join(f"Comment[l{n}]=A translated comment of ordinary length\n" for n in range(40)))
        # The D-Bus services (xfconfd) still come from the system directories.
        env["XDG_DATA_DIRS"] = os.path.join(root, "none")
        env.update(XDG_CURRENT_DESKTOP="XFCE", NO_AT_BRIDGE="1", GIO_USE_VFS="local")
        r, w = os.pipe()
        xvfb = subprocess.Popen(["Xvfb", "-displayfd", str(w), "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
                                pass_fds=[w], stderr=subprocess.DEVNULL, env=env)
        os.close(w)
        pin(xvfb.pid, 1)
        display = os.read(r, 16).decode().strip()
        if not display:
            sys.exit("e2e: Xvfb did not start")
        env["DISPLAY"] = ":" + display
        conf = os.path.join(root, "bus.conf")
        with open(conf, "w") as f:
            f.write('<busconfig><type>session</type><listen>unix:tmpdir=' + root + '</listen>'
                    '<servicedir>/usr/share/dbus-1/services</servicedir>'
                    '<policy context="default"><allow send_destination="*" eavesdrop="true"/>'
                    '<allow eavesdrop="true"/><allow own="*"/></policy></busconfig>')
        spinners = [keep_awake(core) for core in (1, 2)]
        session = subprocess.Popen(["dbus-run-session", f"--config-file={conf}", "--", sys.executable,
                                os.path.abspath(__file__), *map(os.path.abspath, args.binaries),
                                "--iterations", str(args.iterations), "--inner"], env=env, start_new_session=True)
        code = session.wait()
    finally:
        if session and session.poll() is None:
            os.killpg(session.pid, signal.SIGTERM)
        for s in spinners:
            s.kill()
            s.wait()
        if xvfb:
            xvfb.terminate()
            xvfb.wait()
        shutil.rmtree(root, ignore_errors=True)
    sys.exit(code)


def inner(args):
    procs = []

    def spawn(*cmd, **kw):
        p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **kw)
        procs.append(p)
        return p

    def out(*cmd):
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout

    try:
        subprocess.check_call(["xfconf-query", "-c", "xfwm4", "-p", "/general/workspace_count", "-n", "-t", "int",
                               "-s", str(WORKSPACES)])
        spawn("xfwm4", "--compositor=off")
        wait_for("xfwm4", lambda: len(out("wmctrl", "-d").splitlines()) == WORKSPACES)
        for i in range(WINDOWS):
            spawn("xterm", "-T", f"{'Firefox' if i % 8 == 0 else 'Notes'} window {i:02}", "-e", "sleep", "100000")
        wait_for("xterms", lambda: len(out("wmctrl", "-l").splitlines()) == WINDOWS)
        for i, line in enumerate(sorted(out("wmctrl", "-l").splitlines())):
            subprocess.check_call(["wmctrl", "-i", "-r", line.split()[0], "-t", str(i % WORKSPACES)])
        time.sleep(0.5)
        measure(args, spawn)
    finally:
        for p in procs:
            p.terminate()
        for p in procs:
            p.wait()


class Daemon:
    """One binary's daemon, with its own runtime and state directories."""

    def __init__(self, binary, index, spawn):
        self.binary, self.spawn = binary, spawn
        self.dir = os.path.join(os.environ["XDG_RUNTIME_DIR"], str(index))
        os.mkdir(self.dir, 0o700)
        self.sock = os.path.join(self.dir, "xfjmp.sock")
        self.trace = os.path.join(self.dir, "trace")
        self.env = {**os.environ, "XDG_RUNTIME_DIR": self.dir, "XDG_STATE_HOME": self.dir, "XFJMP_TRACE": self.trace}
        self.results = {}

    def record(self, name, *values):
        self.results.setdefault(name, []).extend(values)

    def lines(self):
        try:
            with open(self.trace) as f:
                return f.read().splitlines()
        except FileNotFoundError:
            return []

    def request(self, command):
        try:
            with socket.socket(socket.AF_UNIX) as s:
                s.connect(self.sock)
                s.sendall(command.encode() + b"\n")
            return True
        except OSError:
            return False

    def start(self):
        if os.path.exists(self.trace):
            os.unlink(self.trace)
        t0 = time.perf_counter_ns()
        self.proc = self.spawn(self.binary, "daemon", env=self.env)
        pin(self.proc.pid, 2)
        wait_for("daemon", lambda: self.request("jump"))
        wait_for("first frame", self.lines)
        self.record("startup-to-first-frame", time.perf_counter_ns() - t0)

    def stop(self):
        self.proc.send_signal(signal.SIGTERM)
        try:
            self.proc.wait(2)
        except subprocess.TimeoutExpired:  # builds before the stop pipe can miss the signal
            self.proc.kill()
            self.proc.wait()
            os.unlink(self.sock)

    def open_and_type(self, command):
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
        self.record(f"open-{command}", int(got[0][1]))
        self.record(f"key-{command}", *(int(g[1]) for g in got[1:]))

    def supports(self, command):
        usage = subprocess.run([self.binary, "--help"], stderr=subprocess.PIPE, text=True).stderr
        return f"xfjmp {command}" in usage or command == "jump"

    def time_client(self):
        t0 = time.perf_counter_ns()
        subprocess.check_call([self.binary, "jump"], env=self.env)
        self.record("client", time.perf_counter_ns() - t0)


def pin(pid, core):
    """Keeps the X server and the daemon off the driver's cores."""
    cores = sorted(os.sched_getaffinity(0))
    if len(cores) >= 4:
        os.sched_setaffinity(pid, {cores[core]})


def keep_awake(core):
    """Spins on a core at idle priority, so it doesn't clock down between
    iterations; that swamps everything else. Real work preempts it."""
    p = subprocess.Popen([sys.executable, "-c", "while True: pass"])
    os.sched_setscheduler(p.pid, os.SCHED_IDLE, os.sched_param(0))
    pin(p.pid, core)
    return p


def keys(*names):
    subprocess.check_call(["xdotool", "key", "--delay", "4", *names])


def popup_open():
    return bool(subprocess.run(["xdotool", "search", "--onlyvisible", "--class", "^xfjmp$"],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout)


def measure(args, spawn):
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

    # The client, with Jump Mode already open so the daemon does nothing.
    for d in daemons:
        d.request("jump")
        wait_for("popup", popup_open)
        for _ in range(args.iterations * 2):
            d.time_client()
        keys("Escape")
        time.sleep(0.05)
        with open(f"/proc/{d.proc.pid}/status") as f:
            d.record("rss-kib", next(int(l.split()[1]) for l in f if l.startswith("VmRSS")))
    for side, d in enumerate(daemons):
        d.stop()
        for name, v in d.results.items():
            v.sort()
            print(json.dumps({"name": name, "side": side, "median": int(statistics.median(v)),
                              "p95": v[len(v) * 95 // 100], "n": len(v)}))


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("binaries", nargs="+", metavar="binary")
    ap.add_argument("--iterations", type=int, default=100)
    ap.add_argument("--inner", action="store_true", help=argparse.SUPPRESS)
    a = ap.parse_args()
    inner(a) if a.inner else outer(a)
