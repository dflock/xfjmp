#!/usr/bin/python3
"""End-to-end timings of an xfjmp binary, in a private Xvfb session.

usage: perf/e2e.py path/to/xfjmp [--iterations N]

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
                f.write(f"[Desktop Entry]\nType=Application\nName={'Firefox' if i % 30 == 0 else 'Editor'} {i}\n"
                        f"GenericName=Text Tool {i}\nKeywords=text;edit;web;browser;notes;\nExec=/bin/true\n"
                        + "".join(f"Comment[l{n}]=A translated comment of ordinary length\n" for n in range(40)))
        # The D-Bus services (xfconfd) still come from the system directories.
        env["XDG_DATA_DIRS"] = os.path.join(root, "none")
        env.update(XDG_CURRENT_DESKTOP="XFCE", NO_AT_BRIDGE="1", GIO_USE_VFS="local")
        r, w = os.pipe()
        xvfb = subprocess.Popen(["Xvfb", "-displayfd", str(w), "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
                                pass_fds=[w], stderr=subprocess.DEVNULL, env=env)
        os.close(w)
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
        code = subprocess.call(["dbus-run-session", f"--config-file={conf}", "--", sys.executable,
                                os.path.abspath(__file__), os.path.abspath(args.binary),
                                "--iterations", str(args.iterations), "--inner"], env=env)
    finally:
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


def measure(args, spawn):
    sock_path = os.path.join(os.environ["XDG_RUNTIME_DIR"], "xfjmp.sock")
    trace = os.path.join(os.environ["XDG_RUNTIME_DIR"], "trace")
    results = {}

    def lines():
        try:
            with open(trace) as f:
                return f.read().splitlines()
        except FileNotFoundError:
            return []

    def request(command):
        try:
            with socket.socket(socket.AF_UNIX) as s:
                s.connect(sock_path)
                s.sendall(command.encode() + b"\n")
            return True
        except OSError:
            return False

    def popup_open():
        return bool(subprocess.run(["xdotool", "search", "--onlyvisible", "--class", "^xfjmp$"],
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout)

    def keys(*names):
        subprocess.check_call(["xdotool", "key", "--delay", "1", *names])

    def start():
        if os.path.exists(trace):
            os.unlink(trace)
        t0 = time.perf_counter_ns()
        p = spawn(args.binary, "daemon", env={**os.environ, "XFJMP_TRACE": trace})
        wait_for("daemon", lambda: request("jump"))
        wait_for("first frame", lines)
        results.setdefault("startup-to-first-frame", []).append(time.perf_counter_ns() - t0)
        return p

    def stop(p):
        p.send_signal(signal.SIGTERM)
        p.wait()

    for _ in range(10):
        stop(start())
    daemon = start()
    keys("Escape")
    wait_for("popup to close on Escape", lambda: not popup_open())

    for command in ("jump", "windows", "workspaces"):
        for _ in range(args.iterations):
            before = len(lines())
            wait_for("request", lambda: request(command))
            wait_for(f"{command} to open", lambda: len(lines()) > before)
            keys(*QUERY)
            want = before + 1 + len(QUERY)
            wait_for(f"{command} key frames", lambda: len(lines()) >= want)
            keys("Escape")
            time.sleep(0.01)
            got = [l.split() for l in lines()[before:]]
            if len(got) != 1 + len(QUERY) or got[0][0] != command or any(g[0] != "key" for g in got[1:]):
                sys.exit(f"e2e: unexpected trace: {got}")
            results.setdefault(f"open-{command}", []).append(int(got[0][1]))
            results.setdefault(f"key-{command}", []).extend(int(g[1]) for g in got[1:])

    # The client, against an already open Mode so the daemon does nothing.
    request("jump")
    for _ in range(args.iterations * 2):
        t0 = time.perf_counter_ns()
        subprocess.check_call([args.binary, "jump"])
        results.setdefault("client", []).append(time.perf_counter_ns() - t0)
    with open(f"/proc/{daemon.pid}/status") as f:
        rss = next(int(l.split()[1]) for l in f if l.startswith("VmRSS"))
    stop(daemon)

    for name, v in results.items():
        v.sort()
        print(json.dumps({"name": name, "median": int(statistics.median(v)), "p95": v[len(v) * 95 // 100], "n": len(v)}))
    print(json.dumps({"name": "rss-kib", "median": rss, "p95": rss, "n": 1}))


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("--iterations", type=int, default=100)
    ap.add_argument("--inner", action="store_true", help=argparse.SUPPRESS)
    a = ap.parse_args()
    inner(a) if a.inner else outer(a)
