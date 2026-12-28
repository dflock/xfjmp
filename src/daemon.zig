//! The resident daemon: watches the desktop to keep Workspace History
//! and Window History, serves client requests, and runs the Modes.

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Event = @import("event.zig").Event;
const KeyPress = @import("event.zig").KeyPress;
const desktop_mod = @import("x11/desktop.zig");
const Desktop = desktop_mod.Desktop;
const events = @import("x11/events.zig");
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
    desktop: *Desktop,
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

        var desktop: Desktop = try .open(gpa);
        defer desktop.close();

        var self: Daemon = .{
            .gpa = gpa,
            .desktop = &desktop,
            .ui = try .init(&desktop),
            .listen_fd = listen_fd,
            .ws_state_file = try StateFile.init(gpa, "workspace-history"),
            .names = try desktop.workspaceNames(gpa),
            .current = desktop.currentWorkspace(),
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
        const active = self.desktop.activeWindow();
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
        desktop_mod.freeNames(self.gpa, self.names);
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
        while (true) {
            while (events.next(self.desktop, &self.ui.popup)) |event| {
                self.handleEvent(event) catch |err| log.err("handling {t}: {t}", .{ event, err });
            }
            var fds = [_]c.struct_pollfd{
                .{ .fd = self.desktop.fd(), .events = c.POLLIN, .revents = 0 },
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
            if (fds[0].revents & (c.POLLHUP | c.POLLERR) != 0) return error.DisplayConnectionLost;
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
                    if (prev < self.names.len) self.desktop.switchWorkspace(prev);
                }
            },
            .jump => try self.openMode(.jump),
            .windows => try self.openMode(.windows),
            .workspaces => try self.openMode(.workspaces),
            .launch => try self.openMode(.launch),
        }
    }

    fn handleEvent(self: *Daemon, event: Event) !void {
        switch (event) {
            .workspace_switched => {
                self.current = self.desktop.currentWorkspace();
                try self.ws_history.visit(self.current, self.names);
                self.saveWorkspaceHistory();
            },
            .workspaces_changed => {
                const names = try self.desktop.workspaceNames(self.gpa);
                desktop_mod.freeNames(self.gpa, self.names);
                self.names = names;
                try self.ws_history.namesChanged(self.names);
                self.saveWorkspaceHistory();
            },
            .window_focused => |id| try self.win_history.focus(id),
            .windows_changed => {
                const ids = try self.desktop.clientList(self.gpa);
                defer self.gpa.free(ids);
                self.win_history.retain(ids);
            },
            .key => |press| if (self.mode != null) {
                trace.begin("key");
                try self.keyPressed(press);
                if (self.mode != null) self.drawn();
            },
            .redraw => {
                self.ui.invalidate();
                self.render();
            },
            .dismissed => self.closeMode(),
        }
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
            return self.drawn();
        }

        self.mode = .init(self.gpa, kind);
        errdefer self.closeMode();
        try self.fillMode(&self.mode.?);

        if (!self.ui.show(self.desktop.activeWindow(), self.mode.?.rows.items.len)) {
            log.err("could not grab the keyboard", .{});
            self.closeMode();
            return;
        }
        self.render();
        self.drawn();
    }

    fn fillMode(self: *Daemon, m: *Mode) !void {
        try m.fill(.{
            .names = self.names,
            .ws_history = &self.ws_history,
            // Launch Mode needs nothing from the desktop.
            .windows = if (m.kind == .launch) &.{} else try self.desktop.windows(m.arena.allocator()),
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

    /// Ends the timing of what `trace` began, if it did.
    fn drawn(self: *Daemon) void {
        if (!trace.pending()) return;
        self.ui.popup.finishDrawing();
        trace.end();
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

    fn keyPressed(self: *Daemon, press: KeyPress) !void {
        const m = &(self.mode orelse return);
        switch (ui_mod.interpret(press, &m.query, self.gpa)) {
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
            .accept => self.acceptSelection(),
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
        if (m.kind == .windows or m.kind == .launch) return self.acceptSelection();
        const name = std.mem.trim(u8, m.query.items, " ");
        if (name.len == 0) return;
        // The query goes when the Mode closes.
        const owned = self.gpa.dupe(u8, name) catch return;
        defer self.gpa.free(owned);
        self.closeMode();
        self.desktop.createWorkspace(owned) catch |err| log.err("creating Workspace: {t}", .{err});
    }

    fn acceptSelection(self: *Daemon) void {
        const m = &(self.mode orelse return);
        const target = m.selected() orelse return;
        self.closeMode();
        switch (target) {
            .heading => {},
            .workspace => |idx| {
                if (idx != self.current and idx < self.names.len) self.desktop.switchWorkspace(idx);
            },
            .window => |w| {
                if (!self.desktop.windowExists(w.id)) return;
                if (w.workspace != core.Window.sticky and w.workspace != self.current) {
                    self.desktop.switchWorkspace(w.workspace);
                }
                self.desktop.activateWindow(w.id);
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
