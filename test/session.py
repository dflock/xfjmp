"""A private X session for testing xfjmp in: Xvfb, D-Bus, xfwm4 and xterms.

It has its own HOME, xfconf, state and runtime directories, so it can't touch
the real desktop's settings or histories. Applications go in the session's
`$XDG_DATA_HOME/applications`.
"""
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

# How much longer to wait for things; set when the daemon runs under Valgrind.
slow = 1


def run(body, workspaces, windows, steady=False):
    """Calls `body(spawn)` in a new session, by running this program again
    inside it with `--inner` added. `steady` is for timing: it pins processes
    to cores and keeps those awake."""
    if "--inner" in sys.argv:
        inner(body, workspaces, windows)
    else:
        outer(steady)


def wait_for(what, check, timeout=None):
    end = time.monotonic() + (timeout or 20 * slow)
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        time.sleep(0.002)
    raise TimeoutError(f"timed out waiting for {what}")


def out(*cmd):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout


def outer(steady):
    """Starts the private session, then re-runs this script inside it."""
    root = tempfile.mkdtemp(prefix="xfjmp-session-")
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
        os.mkdir(os.path.join(root, "data", "applications"))
        # The D-Bus services (xfconfd) still come from the system directories.
        env["XDG_DATA_DIRS"] = os.path.join(root, "none")
        env.update(XDG_CURRENT_DESKTOP="XFCE", NO_AT_BRIDGE="1", GIO_USE_VFS="local")
        r, w = os.pipe()
        xvfb = subprocess.Popen(["Xvfb", "-displayfd", str(w), "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
                                pass_fds=[w], stderr=subprocess.DEVNULL, env=env)
        os.close(w)
        if steady:
            pin(xvfb.pid, 1)
        display = os.read(r, 16).decode().strip()
        if not display:
            sys.exit("Xvfb did not start")
        env["DISPLAY"] = ":" + display
        conf = os.path.join(root, "bus.conf")
        with open(conf, "w") as f:
            f.write('<busconfig><type>session</type><listen>unix:tmpdir=' + root + '</listen>'
                    '<servicedir>/usr/share/dbus-1/services</servicedir>'
                    '<policy context="default"><allow send_destination="*" eavesdrop="true"/>'
                    '<allow eavesdrop="true"/><allow own="*"/></policy></busconfig>')
        if steady:
            spinners = [keep_awake(core) for core in (1, 2)]
        session = subprocess.Popen(["dbus-run-session", f"--config-file={conf}", "--", sys.executable,
                                    os.path.abspath(sys.argv[0]), *sys.argv[1:], "--inner"], env=env, start_new_session=True)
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


def inner(body, workspaces, windows):
    procs = []

    def spawn(*cmd, **kw):
        p = subprocess.Popen(cmd, **{"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL, **kw})
        procs.append(p)
        return p

    try:
        subprocess.check_call(["xfconf-query", "-c", "xfwm4", "-p", "/general/workspace_count", "-n", "-t", "int",
                               "-s", str(workspaces)])
        spawn("xfwm4", "--compositor=off")
        wait_for("xfwm4", lambda: len(out("wmctrl", "-d").splitlines()) == workspaces)
        for i in range(windows):
            spawn("xterm", "-T", f"{'Firefox' if i % 8 == 0 else 'Notes'} window {i:02}", "-e", "sleep", "100000")
        wait_for("xterms", lambda: len(out("wmctrl", "-l").splitlines()) == windows)
        for i, line in enumerate(sorted(out("wmctrl", "-l").splitlines())):
            subprocess.check_call(["wmctrl", "-i", "-r", line.split()[0], "-t", str(i % workspaces)])
        time.sleep(0.5)
        body(spawn)
    finally:
        for p in procs:
            p.terminate()
        for p in procs:
            p.wait()


class Daemon:
    """A daemon with its own runtime and state directories. `wrapper` is a
    command to run it under."""

    def __init__(self, binary, name, spawn, wrapper=(), steady=False):
        self.binary, self.spawn, self.wrapper, self.steady = binary, spawn, wrapper, steady
        self.dir = os.path.join(os.environ["XDG_RUNTIME_DIR"], str(name))
        os.mkdir(self.dir, 0o700)
        self.sock = os.path.join(self.dir, "xfjmp.sock")
        self.trace = os.path.join(self.dir, "trace")
        self.env = {**os.environ, "XDG_RUNTIME_DIR": self.dir, "XDG_STATE_HOME": self.dir, "XFJMP_TRACE": self.trace}
        self.stderr = os.path.join(self.dir, "stderr")

    def lines(self):
        try:
            with open(self.trace) as f:
                return f.read().splitlines()
        except FileNotFoundError:
            return []

    def memory(self):
        """Resident memory in KiB: the daemon's own, and in total. The total
        is mostly libraries and fonts, whose pages other programs share."""
        with open(f"/proc/{self.proc.pid}/status") as f:
            fields = dict(l.split(":", 1) for l in f)
        return tuple(int(fields[k].split()[0]) for k in ("RssAnon", "VmRSS"))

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
        with open(self.stderr, "a") as err:
            self.proc = self.spawn(*self.wrapper, self.binary, "daemon", env=self.env, stderr=err)
        if self.steady:
            pin(self.proc.pid, 2)
        wait_for("daemon", lambda: self.request("jump"))
        wait_for("first frame", self.lines)
        return time.perf_counter_ns() - t0

    def stop(self):
        self.proc.send_signal(signal.SIGTERM)
        try:
            self.proc.wait(2 * slow)
        except subprocess.TimeoutExpired:  # builds before the stop pipe can miss the signal
            self.proc.kill()
            self.proc.wait()
            os.unlink(self.sock)


def pin(pid, core):
    """Keeps the X server and the daemon off the driver's cores."""
    cores = sorted(os.sched_getaffinity(0))
    if len(cores) >= 4:
        os.sched_setaffinity(pid, {cores[core]})


def keep_awake(core):
    """Spins on a core at idle priority, so it doesn't clock down between
    iterations; that swamps everything else. It yields all the time, as newer
    kernels can otherwise make real work wait for the next tick, up to 1 ms."""
    p = subprocess.Popen([sys.executable, "-c", "import os\nwhile True: os.sched_yield()"])
    os.sched_setscheduler(p.pid, os.SCHED_IDLE, os.sched_param(0))
    pin(p.pid, core)
    return p


def keys(*names):
    subprocess.check_call(["xdotool", "key", "--delay", "4", *names])


def popup_open():
    return bool(subprocess.run(["xdotool", "search", "--onlyvisible", "--class", "^xfjmp$"],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout)
