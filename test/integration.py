#!/usr/bin/python3
"""Drives a real xfjmp daemon in a private X session.

usage: test/integration.py path/to/xfjmp [--valgrind] [--only NAME]

With --valgrind, each daemon runs under Valgrind, and any memory error or new
leak is a failure. That needs a binary built with -Dstrip=false, and not in
Debug, whose allocator hides what Valgrind looks for.
"""
import argparse
import contextlib
import ctypes
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import time
import traceback

import session
from session import keys, out, popup_open, wait_for

WORKSPACES, WINDOWS = 9, 12
HERE = os.path.dirname(os.path.abspath(__file__))
# Longer than the daemon waits for changed Applications to settle.
SETTLE = 0.9


class Failed(Exception):
    pass


def check(what, ok):
    if not ok:
        raise Failed(what)


def pause(seconds):
    time.sleep(seconds * session.slow)


class Daemon(session.Daemon):
    valgrind = False
    count = 0

    def __init__(self, binary, spawn):
        Daemon.count += 1
        wrapper = ()
        if Daemon.valgrind:
            wrapper = ("valgrind", "-v", "--leak-check=full", "--show-leak-kinds=definite",
                       "--errors-for-leak-kinds=definite", "--track-origins=yes", "--num-callers=25",
                       "--child-silent-after-fork=yes", "--error-exitcode=99",
                       f"--suppressions={HERE}/valgrind.supp")
        super().__init__(binary, Daemon.count, spawn, wrapper)
        self.apps = os.path.join(os.environ["XDG_DATA_HOME"], "applications")

    def start(self):
        super().start()
        self.escape()

    def restart(self):
        self.stop()
        self.start()

    def alive(self):
        return self.proc.poll() is None

    def output(self):
        with open(self.stderr, errors="replace") as f:
            return f.read()

    def finish(self):
        """Stops the daemon, and checks that it was in good health."""
        if self.alive():
            self.stop()
        log = self.output()
        bad = self.proc.returncode != 0 or re.search(r"panic|leak(ed|:)|X error|X Error", log) and not Daemon.valgrind
        # The known leaks are suppressed, but only as the one-offs they are.
        many = [l for l in re.findall(r"used_suppression:.*", log) if "one-off" in l and " in 1 blocks" not in l]
        if bad or many:
            raise Failed(f"daemon exited {self.proc.returncode} {many}; it printed:\n{log[-6000:]}")

    # ---- The popup -------------------------------------------------------

    def open(self, command="jump"):
        before = len(self.lines())
        check(f"{command} request accepted", self.request(command))
        wait_for(f"{command} to open", lambda: len(self.lines()) > before)

    def type(self, *names):
        """Presses keys that leave the popup open, and waits until they're drawn."""
        want = len(self.lines()) + sum(len(n.split("+")) for n in names)
        keys(*names)
        wait_for(f"{names} to be handled", lambda: len(self.lines()) >= want)

    def closed(self):
        wait_for("the popup to close", lambda: not popup_open())

    def escape(self):
        keys("Escape")
        self.closed()

    def accept(self, key="Return"):
        keys(key)
        self.closed()

    # ---- Applications ----------------------------------------------------

    def install(self, name, folder="", exec=None, **extra):
        os.makedirs(os.path.join(self.apps, folder), exist_ok=True)
        with open(os.path.join(self.apps, folder, name + ".desktop"), "w") as f:
            f.write(f"[Desktop Entry]\nType=Application\nName={name}\nExec={exec or 'touch ' + ran_file(name)}\n"
                    + "".join(f"{k}={v}\n" for k, v in extra.items()))

    def remove(self, name):
        os.unlink(os.path.join(self.apps, name + ".desktop"))

    def launches(self, name):
        """Whether searching for an Application in Launch Mode finds it."""
        self.open("launch")
        self.type(*name)
        keys("Return")
        found = ran(name)
        if popup_open():  # no matches
            self.escape()
        return found


def ran_file(name):
    return os.path.join(os.environ["HOME"], "ran-" + name)


def ran(name):
    """Whether an Application started, forgetting that it did."""
    try:
        wait_for(name, lambda: os.path.exists(ran_file(name)), 1.5 * session.slow)
    except TimeoutError:
        return False
    os.unlink(ran_file(name))
    return True


def active_window():
    return out("xdotool", "getactivewindow").strip()


def workspaces():
    """The Workspaces' names, and which is current."""
    rows = out("wmctrl", "-d").splitlines()
    return [r.split("  ")[-1].strip() for r in rows], next(i for i, r in enumerate(rows) if r.split()[1] == "*")


def current():
    return workspaces()[1]


def switch_to(d, index):
    """Switches Workspace as another program would; the daemon must see it."""
    subprocess.check_call(["wmctrl", "-s", str(index)])
    wait_for("the Workspace to switch", lambda: current() == index)
    name = os.path.join(d.dir, "xfjmp", "workspace-history")
    wait_for("the daemon to notice", lambda: open(name).read().startswith(f"{index}\t"))


def window_ids():
    return [l.split()[0] for l in out("wmctrl", "-l").splitlines()]


def popup_geometry():
    text = out("xdotool", "search", "--onlyvisible", "--class", "^xfjmp$", "getwindowgeometry", "--shell")
    return {k: int(v) for k, v in (l.split("=") for l in text.split())}


class Picture:
    """The popup, as it is on screen."""

    def __init__(self):
        g = popup_geometry()
        self.w, self.h = g["WIDTH"], g["HEIGHT"]
        self.data = subprocess.run(["import", "-window", "root", "-crop", f"{self.w}x{self.h}+{g['X']}+{g['Y']}",
                                    "+repage", "rgb:-"], stdout=subprocess.PIPE).stdout
        self.depth = len(self.data) // (self.w * self.h)

    def pixel(self, x, y):
        at = (y * self.w + x) * self.depth
        return self.data[at:at + self.depth]

    def line(self, y):
        return self.data[y * self.w * self.depth:(y + 1) * self.w * self.depth]

    def gaps(self, top, bottom):
        """The blank stretches of 14 or more columns between those lines, from
        where text starts."""
        blank = self.pixel(9, top)
        found, start = [], None
        for x in range(13, self.w - 13):
            if all(self.pixel(x, y) == blank for y in range(top, bottom)):
                start = x if start is None else start
            elif start is not None:
                if x - start >= 14:
                    found.append((start, x))
                start = None
        return found

    def changed(self, other):
        """The first and last lines that differ."""
        lines = [y for y in range(self.h) if self.line(y) != other.line(y)]
        return (lines[0], lines[-1]) if lines else None


class Root:
    """Root window properties, as any X program can change them."""

    def __init__(self):
        x = self.x = ctypes.CDLL("libX11.so.6")
        P, L, I = ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int
        x.XOpenDisplay.restype, x.XOpenDisplay.argtypes = P, [ctypes.c_char_p]
        x.XDefaultRootWindow.restype, x.XDefaultRootWindow.argtypes = L, [P]
        x.XInternAtom.restype, x.XInternAtom.argtypes = L, [P, ctypes.c_char_p, I]
        x.XChangeProperty.argtypes = [P, L, L, L, I, I, P, I]
        x.XSync.argtypes = x.XCloseDisplay.argtypes = [P, I]
        x.XCloseDisplay.argtypes = [P]
        self.dpy = x.XOpenDisplay(None)
        self.root = x.XDefaultRootWindow(self.dpy)

    def set(self, name, type, value):
        atom = self.x.XInternAtom(self.dpy, name.encode(), 0)
        kind = self.x.XInternAtom(self.dpy, type.encode(), 0)
        self.x.XChangeProperty(self.dpy, self.root, atom, kind, 32, 0, (ctypes.c_ulong * 1)(value), 1)
        self.x.XSync(self.dpy, 0)

    def close(self):
        self.x.XCloseDisplay(self.dpy)


# ---- Tests ---------------------------------------------------------------


def test_previous_window(d):
    ids = window_ids()
    for i in ids[:2]:
        subprocess.check_call(["wmctrl", "-i", "-R", i])
        wait_for("the Window to activate", lambda: active_window() == str(int(i, 16)))
    first = active_window()
    d.open()
    d.accept()
    wait_for("Enter to switch to the Previous Window", lambda: active_window() not in ("", first))
    d.open()
    d.accept()
    wait_for("Enter to switch back", lambda: active_window() == first)


def test_toggle(d):
    switch_to(d, 2)
    switch_to(d, 5)
    d.request("toggle")
    wait_for("the Previous Workspace", lambda: current() == 2)
    d.request("toggle")
    wait_for("the one before again", lambda: current() == 5)


def test_switch_workspace(d):
    switch_to(d, 0)
    d.open("workspaces")
    d.type("8")
    d.accept()
    wait_for("Workspace 8", lambda: current() == 7)


def test_create_workspace(d):
    count = len(workspaces()[0])
    # As xfsettingsd calls unnamed ones.
    before = [f"Workspace {i + 1}" for i in range(count)]
    # In Xfce, xfsettingsd is what tells everyone the names in xfconf.
    settings = d.spawn("xfsettingsd", "--disable-wm-check")
    wait_for("the names", lambda: workspaces()[0] == before)
    d.open("workspaces")
    d.type(*"brand", "space", *"new")
    d.accept("shift+Return")
    wait_for("the new Workspace", lambda: workspaces() == (before + ["brand new"], len(before)))
    d.open()
    d.type(*"more")
    d.accept("shift+Return")
    wait_for("another", lambda: workspaces() == (before + ["brand new", "more"], len(before) + 1))
    pause(0.5)
    check(f"the names stay: {workspaces()[0]}", workspaces()[0] == before + ["brand new", "more"])
    # The other tests do without.
    settings.terminate()
    settings.wait()


class OtherWm:
    """Makes xfwm4 look like some other window manager, which still does what
    EWMH asks."""

    def __enter__(self):
        self.root = Root()
        self.was = int(re.search(r"0x\w+", out("xprop", "-root", "_NET_SUPPORTING_WM_CHECK"))[0], 16)
        self.root.set("_NET_SUPPORTING_WM_CHECK", "WINDOW", 0xDEADBE)

    def __exit__(self, *_):
        self.root.set("_NET_SUPPORTING_WM_CHECK", "WINDOW", self.was)
        self.root.close()


def test_create_workspace_ewmh(d):
    """Without xfconf, for other window managers."""
    before = workspaces()[0]
    # Fails if it's used.
    break_xfconf(d)
    with OtherWm():
        d.open("workspaces")
        d.type(*"caf", "space", *"two")
        d.accept("shift+Return")
        wait_for("the new Workspace", lambda: workspaces()[1] == len(before) and workspaces()[0][-1] == "caf two")
        check("the others keep their place", len(workspaces()[0]) == len(before) + 1)
        d.open("jump")
        d.type(*"third")
        d.accept("shift+Return")
        wait_for("another", lambda: workspaces()[0][-2:] == ["caf two", "third"])
        wait_for("a switch to it", lambda: current() == len(before) + 1)


def break_xfconf(d):
    """Restarts the daemon with an `xfconf-query` that fails."""
    d.stop()
    folder = os.path.join(d.dir, "bin")
    os.mkdir(folder)
    os.symlink("/bin/false", os.path.join(folder, "xfconf-query"))
    d.env["PATH"] = folder + ":" + d.env["PATH"]
    d.start()


def test_create_workspace_fails(d):
    """A later Workspace mustn't be taken for one that wasn't made."""
    break_xfconf(d)
    switch_to(d, 0)
    count = len(workspaces()[0])
    d.open("workspaces")
    d.type(*"lost")
    d.accept("shift+Return")
    pause(0.3)
    check("nothing was made", len(workspaces()[0]) == count)
    subprocess.check_call(["wmctrl", "-n", str(count + 1)])
    wait_for("another program's Workspace", lambda: len(workspaces()[0]) == count + 1)
    pause(0.5)
    check("no switch to it", current() == 0)
    check("the failure was logged", "creating Workspace" in d.output())


def on_this_display(pid):
    try:
        with open(f"/proc/{pid}/environ", "rb") as f:
            return f"DISPLAY={os.environ['DISPLAY']}".encode() in f.read().split(b"\0")
    except OSError:
        return False  # another session's, starting or exiting


def test_create_workspace_ignored(d):
    """The same, if the window manager ignores the request."""
    switch_to(d, 0)
    count = len(workspaces()[0])
    xfwm = out("pgrep", "-x", "xfwm4", "-u", str(os.getuid())).split()
    mine = [p for p in xfwm if on_this_display(p)]
    with OtherWm():
        # With no window manager, nothing answers.
        os.kill(int(mine[0]), signal.SIGTERM)
        wait_for("xfwm4 to stop", lambda: not os.path.exists(f"/proc/{mine[0]}") or "State:\tZ" in open(f"/proc/{mine[0]}/status").read())
        # xfwm4 takes its properties with it.
        root = Root()
        root.set("_NET_NUMBER_OF_DESKTOPS", "CARDINAL", count)
        root.close()
        pause(0.3)
        d.open("workspaces")
        d.type(*"lost")
        d.accept("shift+Return")
        time.sleep(2.5)  # longer than the daemon waits
    d.spawn("xfwm4", "--compositor=off")
    wait_for("xfwm4", lambda: len(window_ids()) == WINDOWS and out("wmctrl", "-m").startswith("Name: Xfwm4"))
    # It has the number in xfconf, which may not be the one it had.
    subprocess.check_call(["wmctrl", "-n", str(count)])
    wait_for("the Workspaces", lambda: len(out("wmctrl", "-d").splitlines()) == count)
    subprocess.check_call(["wmctrl", "-s", "0"])
    wait_for("the first Workspace", lambda: current() == 0)
    subprocess.check_call(["wmctrl", "-n", str(count + 1)])
    wait_for("another program's Workspace", lambda: len(workspaces()[0]) == count + 1)
    pause(0.5)
    check("no switch to it", current() == 0)
    check("no name for it", "lost" not in workspaces()[0])


def test_mouse(d):
    d.open()
    g = popup_geometry()
    subprocess.check_call(["xdotool", "mousemove", str(g["X"] + 20), str(g["Y"] + 20), "click", "1"])
    pause(0.2)
    check("a click inside leaves the popup open", popup_open())
    subprocess.check_call(["xdotool", "mousemove", "3", "3", "click", "1"])
    d.closed()


def test_monitors(d):
    xrandr = lambda *a: subprocess.check_call(["xrandr", *a], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    ids = window_ids()
    xrandr("--setmonitor", "left", "640/169x800/211+0+0", "screen")
    xrandr("--setmonitor", "right", "640/169x800/211+640+0", "none")
    try:
        check("two monitors", "Monitors: 2" in out("xrandr", "--listmonitors"))
        for x in (700, 20, 700):
            subprocess.check_call(["wmctrl", "-i", "-R", ids[0]])
            subprocess.check_call(["wmctrl", "-i", "-r", ids[0], "-e", f"0,{x},60,300,200"])
            wait_for("the Window to activate", lambda: active_window() == str(int(ids[0], 16)))
            # Elsewhere, so that the Window must be what decides.
            subprocess.check_call(["xdotool", "mousemove", str(1300 - x if x > 640 else 900), "700"])
            pause(0.3)
            d.open()
            g = popup_geometry()
            start = 640 if x > 640 else 0
            check(f"popup within the active Window's monitor: {g}", start <= g["X"] and g["X"] + g["WIDTH"] <= start + 640)
            d.escape()
    finally:
        xrandr("--delmonitor", "right")
        xrandr("--delmonitor", "left")


def test_launch(d):
    history = os.path.join(d.dir, "xfjmp", "application-history")
    read = lambda: open(history).read().split() if os.path.exists(history) else []
    report = os.path.join(os.environ["HOME"], "report")
    script = os.path.join(os.environ["HOME"], "probe.sh")
    with open(script, "w") as f:
        f.write(f'#!/bin/sh\n{{ echo "args=$1|$2"; echo "cwd=$PWD"; grep SigIgn /proc/self/status; '
                f'echo "sid=$(ps -o sid= -p $$)"; ls -l /proc/$$/fd; }} > {report}.tmp; mv {report}.tmp {report}\n')
    os.chmod(script, 0o755)
    d.install("probe", exec=f'{script} one "two words" %U')
    d.install("alpha")
    d.install("broken", exec="/nonexistent")
    d.open("launch")
    d.type("ctrl+r", *"probe")
    d.accept()
    wait_for("the probe", lambda: os.path.exists(report))
    got = open(report).read()
    check(f"arguments and folder: {got}", "args=one|two words\n" in got and f"cwd={os.environ['HOME']}\n" in got)
    ignored = int(re.search(r"SigIgn:\s*(\w+)", got)[1], 16)
    # GLib sees to this too, so it only matters if `gio` stops being used.
    check("SIGPIPE isn't ignored", not ignored & 1 << signal.SIGPIPE - 1)
    check("its own session", int(re.search(r"sid=\s*(\d+)", got)[1]) != os.getsid(d.proc.pid))
    check(f"no daemon files left open: {got}", "xfjmp.sock" not in got and "trace" not in got and "inotify" not in got)
    check("alpha launches", d.launches("alpha"))
    wait_for("the history", lambda: read() == ["alpha.desktop", "probe.desktop"])
    d.open("launch")
    d.accept()
    check("Enter with no query launches the last one again", ran("alpha"))
    d.open("launch")
    d.type(*"alpha")
    count = len(workspaces()[0])
    d.accept("shift+Return")
    check("Shift+Enter launches too", ran("alpha"))
    check("and creates no Workspace", len(workspaces()[0]) == count)
    d.launches("broken")
    check("a failed launch does no harm", d.alive())
    children = out("ps", "--ppid", str(d.proc.pid), "-o", "pid,stat,comm", "--no-headers")
    check(f"no children left: {children}", not children)
    d.restart()
    d.open("launch")
    d.type(*"alpha")
    d.accept()
    check("Applications still launch after a restart", ran("alpha"))
    wait_for("the history to have been kept", lambda: read() == ["alpha.desktop", "broken.desktop", "probe.desktop"])


def test_jump_applications(d):
    d.install("zedapp")
    d.open()
    d.type("ctrl+r", *"zedapp")
    d.accept()
    check("Jump Mode finds Applications", ran("zedapp"))
    d.open()
    d.type(*"qqqqq")
    keys("Return")
    pause(0.2)
    check("Enter does nothing with no matches", popup_open() and d.alive())
    d.escape()


def test_watching(d):
    check("an unknown Application isn't found", not d.launches("qalpha"))
    d.install("qalpha")
    pause(SETTLE)
    check("an installed one is", d.launches("qalpha"))
    d.install("qbeta", "vendor")
    pause(SETTLE)
    check("in a new subfolder", d.launches("qbeta"))
    d.install("qgamma", "vendor")
    pause(SETTLE)
    check("later in that subfolder", d.launches("qgamma"))
    d.remove("qalpha")
    pause(SETTLE)
    check("a removed one isn't", not d.launches("qalpha"))

    d.open("launch")
    d.install("qdelta")
    pause(SETTLE)
    d.type(*"qdelta")
    keys("Return")
    check("nothing is added while a Mode is open", not ran("qdelta"))
    d.escape()
    pause(0.3)
    check("but it is afterwards", d.launches("qdelta"))


def test_watching_lost_folder(d):
    d.install("qalpha")
    shutil.rmtree(d.apps)
    pause(SETTLE)
    check("it's gone", not d.launches("qalpha"))
    os.mkdir(d.apps)
    d.install("qback")
    d.open("launch")
    d.type("ctrl+r")
    d.escape()
    check("Ctrl+R finds the new folder", d.launches("qback"))
    d.install("qagain")
    pause(SETTLE)
    check("which is watched again", d.launches("qagain"))


def test_reload(d):
    d.open()
    d.type(*"qeps")
    d.install("qeps")
    d.type("ctrl+r")
    d.accept()
    check("Ctrl+R keeps the query and finds a new Application", ran("qeps"))
    pause(SETTLE)
    d.open("launch")
    height = popup_geometry()["HEIGHT"]
    for i in range(20):
        d.install(f"bulk{i:02}")
    d.type("ctrl+r")
    check("the popup grows", popup_geometry()["HEIGHT"] > height)
    for i in range(20):
        d.remove(f"bulk{i:02}")
    d.type("ctrl+r")
    check("and shrinks", popup_geometry()["HEIGHT"] == height)
    d.escape()
    for command in ("jump", "launch", "windows", "workspaces"):
        d.open(command)
        d.type(*["f", "ctrl+r"] * 10, "Down", "Up", "ctrl+r", "BackSpace")
        check(f"{command} survives repeated Ctrl+R", popup_open())
        d.escape()


def test_idle(d):
    def cpu():
        fields = open(f"/proc/{d.proc.pid}/stat").read().rsplit(")", 1)[1].split()
        return int(fields[11]) + int(fields[12])  # in 10 ms ticks

    pause(0.5)
    before = cpu()
    pause(2)
    check("no CPU used when idle", cpu() - before <= 1)
    d.open("launch")
    d.install("qzz")
    pause(SETTLE)
    before = cpu()
    pause(1.5)
    check("no spinning while a rescan waits for the Mode to close", cpu() - before <= 1)
    d.escape()
    before = cpu()
    for i in range(300):
        d.install(f"burst{i:03}")
        time.sleep(0.003)
    pause(SETTLE)
    check(f"a burst of installs is cheap: {cpu() - before} ticks", session.slow > 1 or cpu() - before <= 15)
    check("and all are found", d.launches("burst299"))


def test_redraw(d):
    """What's on screen must match a full redraw, after any keys."""
    for i in range(30):
        d.install(f"Firefox Writer {i}")
    d.restart()

    def grab():
        return subprocess.run(["import", "-window", "root", "-crop", "720x470+280+160", "+repage", "rgb:-"],
                              stdout=subprocess.PIPE).stdout

    r = random.Random(3)
    names = [*"firewtoxn", "BackSpace", "Down", "Down", "Up", "Next", "Prior", "ctrl+u", "space", "ctrl+r",
             "Left", "Right", "super"]
    compared = 0
    for command in ("jump", "launch", "windows", "workspaces"):
        for _ in range(2 if Daemon.valgrind else 10):
            d.open(command)
            for _ in range(3):
                pressed = r.choices(names, k=r.randint(1, 7))
                d.type(*pressed)
                before = grab()
                subprocess.check_call(["xrefresh"])
                pause(0.06)
                check(f"{command}: same after a full redraw, having typed {pressed}", before == grab())
                check("the popup is in the picture", popup_open() and len(set(before)) > 3)
                compared += 1
            d.escape()
    check("something was compared", compared >= 24)


def test_memory(d):
    """Using the Modes must not make the daemon grow. This finds what
    Valgrind doesn't: memory that is still in use, but never stops adding up."""
    for i in range(30):
        d.install(f"Firefox Writer {i}")
    d.restart()
    ids = window_ids()
    titles = ["Fi \u2733 \u25d0 \u2713", "Fi \u65e5\u672c\u8a9e " * 20, f"Fi {without_font()}"]

    def use(times):
        for _ in range(times):
            for command in ("jump", "workspaces", "windows", "launch"):
                d.open(command)
                d.type("f", "i", "Right", "ctrl+r", "BackSpace")
                d.escape()

    with retitled(dict(zip(ids, titles))):
        use(5)
        before = d.memory()[0]
        use(40)
    grown = d.memory()[0] - before
    print(f"      memory grew by {grown} KiB from {before}", flush=True)
    check(f"memory settles, but it grew by {grown} KiB", grown <= 32)


def test_request_while_open(d):
    d.open("workspaces")
    d.type("8")
    d.open("jump")
    pause(0.3)
    check("another Mode opens in place of the first", popup_open())
    d.escape()


def title_of(window):
    return next(l for l in out("wmctrl", "-l").splitlines() if l.startswith(window)).split(maxsplit=3)[3]


@contextlib.contextmanager
def retitled(titles):
    """Gives Windows other titles for a while."""
    before = {w: title_of(w) for w in titles}

    def apply(to):
        for w, title in to.items():
            subprocess.check_call(["xdotool", "set_window", "--name", title, str(int(w, 16))])
            wait_for("the title", lambda: title_of(w) == " ".join(title.split()) or title_of(w) == title)

    apply(titles)
    try:
        yield
    finally:
        apply(before)


def has_font(char):
    return bool(out("fc-list", f":charset={ord(char):x}", "file"))


def without_font(skip=0):
    """A character that no installed font has, from those for private use."""
    return [c for c in map(chr, range(0x10FF00, 0x10FFFE)) if not has_font(c)][skip]


def test_fallback(d):
    """Characters that the main font lacks come from other fonts."""
    window = window_ids()[0]
    main = out("fc-match", "-f", "%{file}", "sans-serif:size=12")

    def needs_fallback(char):
        return has_font(char) and main not in out("fc-list", f":charset={ord(char):x}", "file")

    def shot(title, query="zq"):
        with retitled({window: title}):
            d.open("windows")
            if query:
                d.type(*query)
            pause(0.1)
            got = Picture()
            d.escape()
        return got

    lacking, other = without_font(), without_font(1)
    box = shot(f"zq {lacking} end")
    check("a character no font has shows as a box", box.data != shot("zq  end").data)
    check("the same box for all of them", box.data == shot(f"zq {other} end").data)

    tried = [c for c in "\u2733\u65e5\U0001f98a\u05d0\u0915" if needs_fallback(c)]
    for char in tried:
        got = shot(f"zq {char} end")
        check(f"U+{ord(char):x} isn't a box", got.data != box.data)
        check("nor nothing", got.data != shot("zq  end").data)
    if not tried:
        print("      no fallback font to test with", flush=True)
    # One that no font has would otherwise be a box.
    invisible = [c for c in "\ufe0f\u2064\U000e0041\U000e01ef" if not has_font(c)]
    for char in invisible[:1]:
        check("an invisible character doesn't show", shot(f"zq a{char} end").data == shot("zq a end").data)

    # The query line comes first. All the Windows fit below it.
    plain = shot("zq", "")
    row = (plain.h - 32) // (WINDOWS + 1)
    top = 19 + row

    for char in [c for c in "\ua9c5\u0f00\ufdfd\U00012031" if needs_fallback(c)]:
        first, last = shot(f"zq {char}{char}", "").changed(plain)
        check(f"U+{ord(char):x} stays in its row: lines {first} to {last}",
              (first - top) // row == (last - top) // row)

    # A long title is cut to two thirds of the row, 16 pixels before the rest.
    limit = 13 + (720 - 26) * 2 // 3
    for char in [c for c in "\u65e5\u2733\u05d0" if needs_fallback(c)]:
        gaps = shot(f"zq {char * 10}{' ' * 8}end").gaps(top + 1, top + row - 1)
        check(f"text after U+{ord(char):x} doesn't overlap it: gaps {gaps}", len(gaps) >= 2 and gaps[0][1] - gaps[0][0] >= 25)
        gaps = shot("zq " + f"mixed {char}{char} " * 40).gaps(top + 1, top + row - 1)
        check(f"U+{ord(char):x} in a long title: gaps {gaps}, limit {limit}",
              gaps and limit - 40 <= gaps[0][0] <= limit + 1 and gaps[0][1] <= limit + 20)


def test_fallback_limits(d):
    """One opening of the popup can meet more scripts, or characters that no
    font has, than the daemon allows for. The next must work as usual."""
    window = window_ids()[0]
    # One character for each font, as fontconfig would choose.
    scripts = {}
    for char in map(chr, (0x2733, 0x65E5, 0x0915, 0x0E01, 0x1200, 0x1780, 0x0B95, 0x0F40, 0x1000, 0x13A0, 0x1401,
                          0x1820, 0xA000, 0xA9C5, 0x1B05, 0x12031, 0x1F98A)):
        if has_font(char):
            scripts.setdefault(out("fc-match", "-f", "%{file}", f"sans-serif:size=12:charset={ord(char):x}"), char)
    scripts = list(scripts.values())
    if len(scripts) <= 9:
        print(f"      only {len(scripts)} fonts, too few to pass the limit", flush=True)
    unknown = [c for c in map(chr, range(0x10FE00, 0x10FEC0)) if not has_font(c)]

    def shot(text):
        with retitled({window: "zq " + text}):
            d.open("windows")
            pause(0.1)
            got = Picture().data
            d.escape()
        return got

    wanted = {c: shot(c) for c in scripts[-2:]}
    for overload in ("".join(scripts), "".join(unknown)):
        for char, want in wanted.items():
            d.restart()
            shot(overload)
            check(f"U+{ord(char):x} shows after {len(overload)} others", shot(char) == want)


def test_rotate(d):
    """Rotating to a Mode must look just like opening it and typing the query."""
    for name in ("fione", "fitwo"):
        d.install(name)
    d.restart()
    modes = ("jump", "workspaces", "launch", "windows")

    def direct(command, query):
        d.open(command)
        if query:
            d.type(*query)
        pause(0.1)
        got = Picture().data
        d.escape()
        return got

    want = {(m, q): direct(m, q) for m in modes for q in ("", "f", "fi")}
    check("the Modes and queries look different", len(set(want.values())) == len(want))

    def shows(what, mode, query):
        try:
            wait_for(what, lambda: Picture().data == want[mode, query], 3 * session.slow)
        except TimeoutError:
            raise Failed(f"{what}: expected {mode} with the query {query!r}")

    super_r = "134"  # by keycode, as xdotool presses Super_L too if given the name
    for query in ("", "fi"):
        for key, step in (("Right", 1), ("Left", -1), ("super", 1), (super_r, 1), ("shift+super", -1)):
            d.open()
            if query:
                d.type(*query)
            for i in range(1, 5):
                d.type(key)
                shows(f"{key} pressed {i} times", modes[i * step % 4], query)
            d.escape()

    d.open("windows")
    d.type("Left")
    shows("rotating from another Mode", "launch", "")
    d.type("Right", "f", "i")
    shows("typing after rotating", "windows", "fi")
    d.type("BackSpace", "BackSpace")
    shows("BackSpace that empties the query", "windows", "")
    d.type("BackSpace")
    shows("BackSpace with an empty query", "jump", "")
    d.type("BackSpace")
    shows("BackSpace in an empty Jump Mode", "jump", "")
    d.type("f", "super+i")
    shows("a letter typed before Super is up", "workspaces", "fi")
    d.escape()

    d.open()
    d.type("f", "i", "super+space")
    shows("the hotkey again", "workspaces", "fi")
    d.type("ctrl+r")
    shows("Ctrl+R after rotating", "workspaces", "fi")
    d.open("jump")
    shows("a request for Jump Mode after rotating", "jump", "")
    d.type(*"fione")
    d.type("Left", "Left")
    count = len(workspaces()[0])
    d.accept("shift+Return")
    check("Shift+Enter in Launch Mode Launches", ran("fione"))
    check("and creates no Workspace", len(workspaces()[0]) == count)


def test_stop(d):
    """SIGTERM at any moment stops the daemon and removes its socket."""
    d.stop()
    r = random.Random(1)
    for _ in range(3 if Daemon.valgrind else 100):
        session.Daemon.start(d)
        time.sleep(r.random() * 0.004)
        d.proc.send_signal(signal.SIGTERM)
        try:
            d.proc.wait(2 * session.slow)
        except subprocess.TimeoutExpired:
            raise Failed("the daemon missed SIGTERM") from None
        check("exits cleanly", d.proc.returncode == 0)
        check("removes its socket", not os.path.exists(d.sock))


def test_client_starts_daemon(d):
    d.stop()
    # Reading its output would hang if the daemon still had hold of that.
    subprocess.run([d.binary], env=d.env, stdout=subprocess.PIPE, timeout=10, check=True)
    wait_for("the popup", popup_open)
    pids = [int(p) for p in out("pgrep", "-x", "xfjmp", "-u", str(os.getuid())).split() if on_this_display(p)]
    check(f"one daemon, by the name of xfjmp: {pids}", len(pids) == 1)
    check("in a session of its own", os.getsid(pids[0]) != os.getsid(0))
    d.escape()
    os.kill(pids[0], signal.SIGTERM)
    wait_for("it to stop", lambda: not os.path.exists(d.sock))
    d.start()


def test_vanished_window(d):
    """A Window can close just as the daemon asks about it."""
    root = Root()
    try:
        for name in ("_NET_CLIENT_LIST", "_NET_ACTIVE_WINDOW"):
            root.set(name, "WINDOW", 0xDEADBE)
            pause(0.2)
            d.open()
            d.escape()
            check(f"survives a missing Window in {name}", d.alive())
    finally:
        # Make xfwm4 set both again.
        subprocess.check_call(["xdotool", "key", "Escape"])
        p = subprocess.Popen(["xterm", "-e", "sleep", "0.3"], stderr=subprocess.DEVNULL)
        p.wait()
        root.close()
    wait_for("the window list", lambda: len(window_ids()) == WINDOWS)


def test_window_churn(d):
    """Windows opening and closing while Modes open."""
    stop = time.monotonic() + 4 * session.slow
    procs = []
    try:
        while time.monotonic() < stop:
            procs = [p for p in procs if p.poll() is None]
            while len(procs) < 6:
                procs.append(subprocess.Popen(["xterm", "-e", "sleep", str(random.random() / 4)],
                                              stderr=subprocess.DEVNULL))
            d.request("jump")
            d.request("windows")
            keys("Escape")
            check("survives", d.alive())
    finally:
        for p in procs:
            p.wait()
    pause(0.3)
    keys("Escape")
    d.closed()
    d.open()


def test_bogus_workspace_count(d):
    count = len(workspaces()[0])
    root = Root()
    try:
        root.set("_NET_NUMBER_OF_DESKTOPS", "CARDINAL", 100_000_000)
        pause(0.5)
        status = open(f"/proc/{d.proc.pid}/status").read()
        rss = int(re.search(r"VmRSS:\s*(\d+)", status)[1])
        check(f"memory stays reasonable: {rss} KiB", rss < (600_000 if Daemon.valgrind else 60_000))
        d.open("workspaces")
        d.escape()
    finally:
        root.set("_NET_NUMBER_OF_DESKTOPS", "CARDINAL", count)
        root.close()
    d.open("workspaces")


def main(args, spawn):
    Daemon.valgrind = args.valgrind
    session.slow = 4 if args.valgrind else 1
    failures = 0
    tests = {n[5:]: f for n, f in globals().items() if n.startswith("test_") and (not args.only or n[5:] in args.only)}
    if not tests:
        sys.exit("no such test")
    for name, test in tests.items():
        if args.valgrind and name in ("idle", "memory"):
            print(f"skip  {name}: it would measure Valgrind itself", flush=True)
            continue
        t0 = time.monotonic()
        apps = os.path.join(os.environ["XDG_DATA_HOME"], "applications")
        shutil.rmtree(apps, ignore_errors=True)
        os.mkdir(apps)
        d = Daemon(args.binary, spawn)
        try:
            try:
                d.start()
                test(d)
            finally:
                d.finish()
            print(f"ok    {name} ({time.monotonic() - t0:.1f} s)", flush=True)
        except Exception as e:
            failures += 1
            detail = e if isinstance(e, (Failed, TimeoutError)) else traceback.format_exc()
            print(f"FAIL  {name}: {detail}", flush=True)
            if d.proc.poll() is None:
                d.proc.kill()
    if failures:
        sys.exit(f"{failures} of {len(tests)} failed")
    print("all passed")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("binary", type=os.path.abspath)
    ap.add_argument("--valgrind", action="store_true")
    ap.add_argument("--only", action="append", metavar="NAME")
    ap.add_argument("--inner", action="store_true", help=argparse.SUPPRESS)
    a = ap.parse_args()
    session.run(lambda spawn: main(a, spawn), WORKSPACES, WINDOWS)
