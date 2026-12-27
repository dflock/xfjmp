//! The resident daemon: watches the root window to keep Workspace History
//! and Window History, serves client requests, and runs the Modes.

const std = @import("std");
const c = @import("c");
const core = @import("core");
const xwm = @import("xwm.zig");
const ipc = @import("ipc.zig");
const ui_mod = @import("ui.zig");
const Watcher = @import("watch.zig").Watcher;
const trace = @import("trace.zig");
const apps_mod = @import("apps.zig");
const Apps = apps_mod.Apps;
const mode_mod = @import("mode.zig");
const AppRows = mode_mod.AppRows;
const Mode = mode_mod.Mode;
const sys = @import("sys.zig");
const StateFile = @import("state_file.zig").StateFile;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.xfjmp);

/// SIGTERM and SIGINT write to this pipe so the loop can exit and remove the
/// socket. A flag alone could be set just before poll() and go unseen.
var stop_pipe: [2]c_int = .{ -1, -1 };

fn requestStop(_: c_int) callconv(.c) void {
    const saved = c.__errno_location().*;
    _ = c.write(stop_pipe[1], "x", 1);
    c.__errno_location().* = saved;
}

/// Changes to the Applications come in bursts, as packages are installed.
const rescan_delay_ms = 500;

pub const Daemon = struct {
    gpa: Allocator,
    wm: xwm.Wm,
    ui: ui_mod.Ui,
    listen_fd: c_int,
    ws_state_file: StateFile,
    names: []const []const u8,
    current: u32,
    ws_history: core.WorkspaceHistory,
    win_history: core.WindowHistory,
    apps: Apps,
    app_watcher: Watcher,
    /// When to read the Applications again, if they've changed.
    rescan_at: ?i64 = null,
    app_history: core.AppHistory,
    app_rows: AppRows,
    app_state_file: StateFile,
    mode: ?Mode = null,
    /// The Workspace last created, until it has surely settled.
    created: ?Created = null,

    /// A new Workspace can take a while to appear, or never do so. Its name
    /// can also be overwritten: xfsettingsd answers a new Workspace by naming
    /// it "Workspace N", which may come after its real name.
    const Created = struct {
        index: u32,
        /// Owned.
        name: []u8,
        via: xwm.Wm.Via,
        until: i64,
        switched: bool = false,
        /// So as not to fight a window manager that insists on its own names.
        namings_left: u8 = 5,

        const window_ms = 2000;
    };

    pub fn run(gpa: Allocator) !void {
        trace.init();
        const path = try ipc.socketPath();
        const listen_fd = switch (try ipc.listen(path.slice())) {
            .listening => |fd| fd,
            .already_running => {
                log.info("already running", .{});
                return;
            },
        };
        defer {
            _ = c.close(listen_fd);
            _ = c.unlink(path.slice());
        }
        _ = c.signal(c.SIGPIPE, c.SIG_IGN);
        if (c.pipe(&stop_pipe) != 0) return error.PipeFailed;
        for (stop_pipe) |fd| {
            _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
            _ = c.fcntl(fd, c.F_SETFL, c.O_NONBLOCK);
        }
        _ = c.signal(c.SIGTERM, requestStop);
        _ = c.signal(c.SIGINT, requestStop);
        _ = c.setlocale(c.LC_ALL, "");
        if (c.XSupportsLocale() != 0) _ = c.XSetLocaleModifiers("");

        var wm = try xwm.Wm.open();
        defer wm.close();
        wm.watchRoot();

        var self: Daemon = .{
            .gpa = gpa,
            .wm = wm,
            .ui = try ui_mod.Ui.init(wm.dpy, wm.screen),
            .listen_fd = listen_fd,
            .ws_state_file = try StateFile.init(gpa, "workspace-history"),
            .names = try wm.workspaceNames(gpa),
            .current = wm.currentWorkspace(),
            .ws_history = .init(gpa),
            .win_history = .init(gpa),
            .apps = .empty(gpa),
            .app_watcher = .open(),
            .app_history = .init(gpa),
            .app_rows = .{ .arena = .init(gpa) },
            .app_state_file = try StateFile.init(gpa, "application-history"),
        };
        defer self.deinit();

        const saved = try self.ws_state_file.read(gpa);
        defer gpa.free(saved);
        try self.ws_history.load(saved, self.names);
        try self.ws_history.visit(self.current, self.names);
        self.saveWorkspaceHistory();
        const active = self.wm.activeWindow();
        if (active != 0) try self.win_history.focus(active);

        const saved_apps = try self.app_state_file.read(gpa);
        defer gpa.free(saved_apps);
        try self.app_history.load(saved_apps);
        self.rescan();

        try self.loop();
    }

    fn deinit(self: *Daemon) void {
        self.closeMode();
        self.ui.deinit();
        self.forgetCreated();
        xwm.freeNames(self.gpa, self.names);
        self.ws_history.deinit();
        self.win_history.deinit();
        self.apps.deinit();
        self.app_watcher.close();
        self.app_history.deinit();
        self.app_rows.deinit();
        self.app_state_file.deinit(self.gpa);
        self.ws_state_file.deinit(self.gpa);
    }

    fn loop(self: *Daemon) !void {
        const xfd = c.XConnectionNumber(self.wm.dpy);
        while (true) {
            while (c.XPending(self.wm.dpy) > 0) {
                var ev: c.XEvent = undefined;
                _ = c.XNextEvent(self.wm.dpy, &ev);
                if (c.XFilterEvent(&ev, c.None) != 0) continue;
                self.handleX(&ev) catch |err| log.err("handling X event: {t}", .{err});
            }
            var fds = [_]c.struct_pollfd{
                .{ .fd = xfd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.listen_fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = stop_pipe[0], .events = c.POLLIN, .revents = 0 },
                // poll() ignores it if it's -1.
                .{ .fd = self.app_watcher.fd, .events = c.POLLIN, .revents = 0 },
            };
            if (c.poll(&fds, fds.len, self.untilRescan()) < 0) {
                if (c.__errno_location().* == c.EINTR) continue;
                return error.PollFailed;
            }
            if (fds[2].revents != 0) return;
            if (fds[0].revents & (c.POLLHUP | c.POLLERR) != 0) return error.XConnectionLost;
            if (fds[1].revents & c.POLLIN != 0) self.accept();
            if (fds[3].revents & c.POLLIN != 0 and self.app_watcher.drain()) self.rescan_at = sys.nowMs() + rescan_delay_ms;
            // Requests and key presses come first.
            if (self.untilRescan() == 0 and fds[0].revents == 0) self.rescan();
        }
    }

    /// For poll(): how long until a rescan is due. Never, while a Mode is open.
    fn untilRescan(self: *const Daemon) c_int {
        const at = self.rescan_at orelse return -1;
        if (self.mode != null) return -1;
        return @intCast(std.math.clamp(at - sys.nowMs(), 0, rescan_delay_ms));
    }

    fn accept(self: *Daemon) void {
        const fd = c.accept(self.listen_fd, null, null);
        if (fd < 0) return;
        defer _ = c.close(fd);
        var buf: [256]u8 = undefined;
        const command = ipc.receive(fd, &buf) orelse return;
        trace.begin(@tagName(command));
        self.handleCommand(command) catch |err| log.err("handling {t}: {t}", .{ command, err });
    }

    fn handleCommand(self: *Daemon, command: ipc.Command) !void {
        switch (command) {
            .toggle => {
                self.closeMode();
                if (self.ws_history.previous()) |prev| {
                    if (prev < self.names.len) self.wm.switchWorkspace(prev, c.CurrentTime);
                }
            },
            .jump => try self.openMode(.jump),
            .windows => try self.openMode(.windows),
            .workspaces => try self.openMode(.workspaces),
            .launch => try self.openMode(.launch),
        }
    }

    // ---- X events ------------------------------------------------------

    fn handleX(self: *Daemon, ev: *c.XEvent) !void {
        switch (ev.type) {
            c.PropertyNotify => if (ev.xproperty.window == self.wm.root) try self.rootChanged(ev.xproperty.atom),
            c.KeyPress => if (self.mode != null) {
                trace.begin("key");
                try self.keyPressed(&ev.xkey);
                if (self.mode != null) trace.drawn(self.wm.dpy);
            },
            c.Expose => if (ev.xexpose.count == 0) {
                self.ui.invalidate();
                self.render();
            },
            c.ButtonPress => if (self.mode != null and self.ui.isOutside(&ev.xbutton)) self.closeMode(),
            c.FocusOut => if (self.mode != null and ev.xfocus.mode == c.NotifyNormal and ev.xfocus.detail != c.NotifyInferior) self.closeMode(),
            else => {},
        }
    }

    fn rootChanged(self: *Daemon, atom: c.Atom) !void {
        const a = self.wm.atoms;
        if (atom == a._NET_CURRENT_DESKTOP) {
            self.current = self.wm.currentWorkspace();
            try self.ws_history.visit(self.current, self.names);
            self.saveWorkspaceHistory();
        } else if (atom == a._NET_DESKTOP_NAMES or atom == a._NET_NUMBER_OF_DESKTOPS) {
            const names = try self.wm.workspaceNames(self.gpa);
            xwm.freeNames(self.gpa, self.names);
            self.names = names;
            try self.ws_history.namesChanged(self.names);
            self.saveWorkspaceHistory();
            self.settleCreated(atom == a._NET_DESKTOP_NAMES);
        } else if (atom == a._NET_ACTIVE_WINDOW) {
            const id = self.wm.activeWindow();
            if (id != 0 and id != self.ui.win) try self.win_history.focus(id);
        } else if (atom == a._NET_CLIENT_LIST) {
            const ids = try self.wm.clientList(self.gpa);
            defer self.gpa.free(ids);
            self.win_history.retain(ids);
        }
    }

    /// Switches to the Workspace being created once it exists, and names it.
    fn settleCreated(self: *Daemon, names_changed: bool) void {
        const made = if (self.created) |*m| m else return;
        if (sys.nowMs() > made.until) {
            if (!made.switched) log.warn("the new Workspace \"{s}\" never appeared", .{made.name});
            return self.forgetCreated();
        }
        if (made.index >= self.names.len) return;
        if (!made.switched) {
            made.switched = true;
            self.wm.switchWorkspace(made.index, c.CurrentTime);
        }
        // xfconf was given the name already, which will change the names.
        if (made.via == .xfconf and !names_changed) return;
        if (made.namings_left == 0 or std.mem.eql(u8, self.names[made.index], made.name)) return;
        made.namings_left -= 1;
        self.nameCreated();
    }

    fn nameCreated(self: *Daemon) void {
        const made = self.created orelse return;
        self.wm.nameWorkspace(self.gpa, made.via, self.names, made.index, made.name) catch |err| {
            log.err("naming a new Workspace: {t}", .{err});
        };
    }

    fn forgetCreated(self: *Daemon) void {
        if (self.created) |made| self.gpa.free(made.name);
        self.created = null;
    }

    fn saveWorkspaceHistory(self: *Daemon) void {
        self.ws_state_file.save(self.gpa, self.ws_history) catch |err| log.err("saving Workspace History: {t}", .{err});
    }

    fn saveAppHistory(self: *Daemon) void {
        self.app_state_file.save(self.gpa, self.app_history) catch |err| log.err("saving Application History: {t}", .{err});
    }

    /// Reads the Applications again, keeping the old ones if that fails. An
    /// open Mode's rows point at the old ones, so must be rebuilt after.
    fn rescan(self: *Daemon) void {
        self.rescan_at = null;
        // This scan sees every change so far.
        if (self.app_watcher.fd >= 0) _ = self.app_watcher.drain();
        var apps = Apps.scan(self.gpa, self.app_watcher) catch |err| {
            return log.err("scanning Applications: {t}", .{err});
        };
        const rows = AppRows.build(self.gpa, apps.list, &self.app_history) catch |err| {
            apps.deinit();
            return log.err("listing Applications: {t}", .{err});
        };
        self.app_rows.deinit();
        self.apps.deinit();
        self.apps = apps;
        self.app_rows = rows;
    }

    fn rebuildAppRows(self: *Daemon) void {
        const rows = AppRows.build(self.gpa, self.apps.list, &self.app_history) catch |err| {
            return log.err("listing Applications: {t}", .{err});
        };
        self.app_rows.deinit();
        self.app_rows = rows;
    }

    // ---- Modes ---------------------------------------------------------

    fn openMode(self: *Daemon, kind: mode_mod.Kind) !void {
        if (self.mode) |*m| {
            if (m.kind == kind) return;
            // Closing the popup first would queue a FocusOut, which would
            // then close the new Mode.
            m.query.clearRetainingCapacity();
            try self.replaceMode(kind);
            return trace.drawn(self.wm.dpy);
        }

        self.mode = .init(self.gpa, kind);
        errdefer self.closeMode();
        try self.fillMode(&self.mode.?);

        const monitor = ui_mod.chooseMonitor(self.wm.dpy, self.wm.root, self.wm.activeWindow());
        if (!self.ui.show(monitor, c.CurrentTime, self.mode.?.rows.items.len)) {
            log.err("could not grab the keyboard", .{});
            self.closeMode();
            return;
        }
        self.render();
        trace.drawn(self.wm.dpy);
    }

    fn fillMode(self: *Daemon, m: *Mode) !void {
        try m.fill(.{
            .names = self.names,
            .ws_history = &self.ws_history,
            // Launch Mode needs nothing from the X server.
            .windows = if (m.kind == .launch) &.{} else try self.wm.windows(m.arena.allocator(), self.ui.win),
            .win_history = &self.win_history,
            .apps = &self.app_rows,
        });
    }

    fn closeMode(self: *Daemon) void {
        self.ui.hide();
        if (self.mode) |*m| {
            m.deinit();
            self.mode = null;
        }
    }

    fn render(self: *Daemon) void {
        const m = &(self.mode orelse return);
        self.ui.render(m.kind.prompt(), m.query.items, m.rows.items, m.shown, m.selection);
    }

    fn move(self: *Daemon, delta: isize) void {
        const m = &(self.mode orelse return);
        m.move(delta);
        self.render();
    }

    fn keyPressed(self: *Daemon, ev: *c.XKeyEvent) !void {
        const m = &(self.mode orelse return);
        switch (self.ui.key(ev, &m.query, self.gpa)) {
            .none => {},
            .edited => {
                try m.filter();
                self.render();
            },
            .reload => try self.reload(),
            .next_mode => try self.rotate(m.kind.next()),
            .previous_mode => try self.rotate(m.kind.previous()),
            .jump_mode => if (m.kind != .jump) try self.rotate(.jump),
            .down => self.move(1),
            .up => self.move(-1),
            .page_down => self.move(self.page()),
            .page_up => self.move(-self.page()),
            .cancel => self.closeMode(),
            .accept => self.acceptSelection(ev.time),
            .accept_create => self.createFromQuery(),
        }
    }

    /// How far a page moves: one row less than it shows, so you can see
    /// where you were.
    fn page(self: *const Daemon) isize {
        return @intCast(@max(2, self.ui.page_rows) - 1);
    }

    /// Ctrl+R: reads the Applications again and refreshes the open Mode,
    /// keeping the query.
    fn reload(self: *Daemon) !void {
        const kind = (self.mode orelse return).kind;
        self.rescan();
        try self.replaceMode(kind);
    }

    /// Changes the open Mode to another, keeping the query.
    fn rotate(self: *Daemon, kind: mode_mod.Kind) !void {
        trace.relabel("rotate");
        try self.replaceMode(kind);
    }

    /// Puts a fresh Mode in place of the open one, keeping the query. The
    /// popup stays up, with its grabs.
    fn replaceMode(self: *Daemon, kind: mode_mod.Kind) !void {
        const m = &(self.mode orelse return);
        errdefer self.closeMode();
        m.restart(kind);
        try self.fillMode(m);
        self.ui.resize(m.rows.items.len);
        self.render();
    }

    /// Shift+Enter in Jump or Workspace Mode: a new Workspace named after the query.
    fn createFromQuery(self: *Daemon) void {
        const m = &(self.mode orelse return);
        if (m.kind == .windows or m.kind == .launch) return self.acceptSelection(c.CurrentTime);
        const name = std.mem.trim(u8, m.query.items, " ");
        if (name.len == 0) return;
        // The query goes when the Mode closes.
        const owned = self.gpa.dupe(u8, name) catch return;
        self.forgetCreated();
        const new_index: u32 = @intCast(self.names.len);
        self.closeMode();
        const via = self.wm.addWorkspace(self.gpa) catch |err| {
            log.err("creating Workspace: {t}", .{err});
            self.gpa.free(owned);
            return;
        };
        self.created = .{ .index = new_index, .name = owned, .via = via, .until = 0 };
        if (via == .xfconf) self.nameCreated();
        // From now, as xfconf-query can be slow.
        self.created.?.until = sys.nowMs() + Created.window_ms;
    }

    fn acceptSelection(self: *Daemon, time: c.Time) void {
        const m = &(self.mode orelse return);
        const target = m.selected() orelse return;
        self.closeMode();
        switch (target) {
            .heading => {},
            .workspace => |idx| {
                if (idx != self.current and idx < self.names.len) self.wm.switchWorkspace(idx, time);
            },
            .window => |w| {
                if (!self.wm.windowExists(self.gpa, w.id)) return;
                if (w.workspace != xwm.sticky and w.workspace != self.current) {
                    self.wm.switchWorkspace(w.workspace, time);
                }
                self.wm.activateWindow(w.id, time);
            },
            .app => |app| {
                apps_mod.launch(app.path) catch |err| return log.err("launching {s}: {t}", .{ app.id, err });
                self.app_history.launched(app.id) catch return;
                self.saveAppHistory();
                self.rebuildAppRows();
            },
        }
    }
};
