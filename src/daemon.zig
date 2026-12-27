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
const StateFile = @import("state_file.zig").StateFile;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.xfjmp);

/// Rotating goes through them in the order of `next`.
const ModeKind = enum {
    jump,
    workspaces,
    windows,
    launch,

    fn next(self: ModeKind) ModeKind {
        return switch (self) {
            .jump => .workspaces,
            .workspaces => .windows,
            .windows => .launch,
            .launch => .jump,
        };
    }

    fn previous(self: ModeKind) ModeKind {
        return switch (self) {
            .jump => .launch,
            .workspaces => .jump,
            .windows => .workspaces,
            .launch => .windows,
        };
    }
};

/// SIGTERM and SIGINT write to this pipe so the loop can exit and remove the
/// socket. A flag alone could be set just before poll() and go unseen.
var stop_pipe: [2]c_int = .{ -1, -1 };

fn requestStop(_: c_int) callconv(.c) void {
    const saved = c.__errno_location().*;
    _ = c.write(stop_pipe[1], "x", 1);
    c.__errno_location().* = saved;
}

/// What a row stands for.
const Target = union(enum) {
    heading,
    workspace: u32,
    window: xwm.Window,
    /// Its strings belong to the daemon's `apps`.
    app: apps_mod.App,
};

/// A run of rows ranked together, optionally under a heading row.
const Section = struct {
    heading: ?usize,
    start: usize,
    len: usize,
    /// With an empty query, show at most this many entries.
    empty_query_limit: ?usize = null,
    ranker: core.match.Narrowing = .{},
};

/// Changes to the Applications come in bursts, as packages are installed.
const rescan_delay_ms = 500;

/// Every Application's row, in Application History order. Kept ready made,
/// so that opening a Mode only has to copy it.
const AppRows = struct {
    arena: std.heap.ArenaAllocator,
    rows: []const ui_mod.Row = &.{},
    targets: []const Target = &.{},
    fields: []const []const []const u8 = &.{},

    fn build(gpa: Allocator, apps: []const apps_mod.App, history: *const core.AppHistory) !AppRows {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const ids = try arena.alloc([]const u8, apps.len);
        for (apps, ids) |app, *id| id.* = app.id;
        const order = try history.order(arena, ids);

        const rows = try arena.alloc(ui_mod.Row, apps.len);
        const targets = try arena.alloc(Target, apps.len);
        const fields = try arena.alloc([]const []const u8, apps.len);
        for (order, rows, targets, fields) |i, *row, *target, *f| {
            const app = apps[i];
            row.* = .{
                .primary = app.name,
                .secondary = if (app.generic_name.len > 0) app.generic_name else app.id,
            };
            target.* = .{ .app = app };
            f.* = try arena.dupe([]const u8, &.{ app.name, app.generic_name, app.keywords });
        }
        return .{ .arena = arena_state, .rows = rows, .targets = targets, .fields = fields };
    }

    fn deinit(self: *AppRows) void {
        self.arena.deinit();
    }
};

/// In Jump Mode with an empty query, only this many recent Workspaces are
/// listed, so the Windows section stays in view; typing searches them all.
const jump_recent_workspaces = 5;

/// A Mode while it is open. Everything shown is a snapshot taken when the
/// Mode opened, owned by `arena`. `rows`, `targets` and `fields` are
/// parallel; `shown` holds indices into them, in display order.
const Mode = struct {
    kind: ModeKind,
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(ui_mod.Row) = .empty,
    targets: std.ArrayList(Target) = .empty,
    fields: std.ArrayList([]const []const u8) = .empty,
    sections: std.ArrayList(Section) = .empty,
    shown_buf: []usize = &.{},
    rank_buf: []usize = &.{},
    shown: []usize = &.{},
    selection: usize = 0,
    query: std.ArrayList(u8) = .empty,
};

pub const Daemon = struct {
    gpa: Allocator,
    wm: xwm.Wm,
    ui: ui_mod.Ui,
    listen_fd: c_int,
    state_file: StateFile,
    names: [][]u8,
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
            .state_file = try StateFile.init(gpa, "workspace-history"),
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

        const saved = try self.state_file.read(gpa);
        defer gpa.free(saved);
        try self.ws_history.load(saved, self.namesConst());
        try self.ws_history.visit(self.current, self.namesConst());
        self.save();
        const active = self.wm.activeWindow();
        if (active != 0) try self.win_history.focus(@truncate(active));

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
        self.state_file.deinit(self.gpa);
    }

    fn namesConst(self: *const Daemon) []const []const u8 {
        return @ptrCast(self.names);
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
            if (fds[3].revents & c.POLLIN != 0 and self.app_watcher.drain()) self.rescan_at = nowMs() + rescan_delay_ms;
            // Requests and key presses come first.
            if (self.untilRescan() == 0 and fds[0].revents == 0) self.rescan();
        }
    }

    /// For poll(): how long until a rescan is due. Never, while a Mode is open.
    fn untilRescan(self: *const Daemon) c_int {
        const at = self.rescan_at orelse return -1;
        if (self.mode != null) return -1;
        return @intCast(std.math.clamp(at - nowMs(), 0, rescan_delay_ms));
    }

    fn nowMs() i64 {
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
    }

    fn accept(self: *Daemon) void {
        const fd = c.accept(self.listen_fd, null, null);
        if (fd < 0) return;
        defer _ = c.close(fd);
        var buf: [256]u8 = undefined;
        const req = ipc.receive(fd, &buf) orelse return;
        trace.begin(@tagName(req.command));
        self.handleRequest(req) catch |err| log.err("handling {t}: {t}", .{ req.command, err });
    }

    fn handleRequest(self: *Daemon, req: ipc.Request) !void {
        switch (req.command) {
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
        if (atom == a.net_current_desktop) {
            self.current = self.wm.currentWorkspace();
            try self.ws_history.visit(self.current, self.namesConst());
            self.save();
        } else if (atom == a.net_desktop_names or atom == a.net_number_of_desktops) {
            const names = try self.wm.workspaceNames(self.gpa);
            xwm.freeNames(self.gpa, self.names);
            self.names = names;
            try self.ws_history.namesChanged(self.namesConst());
            self.save();
            self.settleCreated(atom == a.net_desktop_names);
        } else if (atom == a.net_active_window) {
            const id = self.wm.activeWindow();
            if (id != 0 and id != self.ui.win) try self.win_history.focus(@truncate(id));
        } else if (atom == a.net_client_list) {
            const ids = try self.wm.clientList(self.gpa);
            defer self.gpa.free(ids);
            const live = try self.gpa.alloc(core.WindowId, ids.len);
            defer self.gpa.free(live);
            for (ids, live) |id, *l| l.* = @truncate(id);
            self.win_history.retain(live);
        }
    }

    /// Switches to the Workspace being created once it exists, and names it.
    fn settleCreated(self: *Daemon, names_changed: bool) void {
        const made = if (self.created) |*m| m else return;
        if (nowMs() > made.until) {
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
        self.wm.nameWorkspace(self.gpa, made.via, self.namesConst(), made.index, made.name) catch |err| {
            log.err("naming a new Workspace: {t}", .{err});
        };
    }

    fn forgetCreated(self: *Daemon) void {
        if (self.created) |made| self.gpa.free(made.name);
        self.created = null;
    }

    fn save(self: *Daemon) void {
        var w: std.Io.Writer.Allocating = .init(self.gpa);
        defer w.deinit();
        self.ws_history.serialize(&w.writer) catch return;
        self.state_file.write(w.written()) catch |err| log.err("saving Workspace History: {t}", .{err});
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

    fn saveAppHistory(self: *Daemon) void {
        var w: std.Io.Writer.Allocating = .init(self.gpa);
        defer w.deinit();
        self.app_history.serialize(&w.writer) catch return;
        self.app_state_file.write(w.written()) catch |err| log.err("saving Application History: {t}", .{err});
    }

    // ---- Modes ---------------------------------------------------------

    fn openMode(self: *Daemon, kind: ModeKind) !void {
        if (self.mode) |*m| {
            if (m.kind == kind) return;
            // Closing the popup first would queue a FocusOut, which would
            // then close the new Mode.
            m.query.clearRetainingCapacity();
            try self.replaceMode(kind);
            return trace.drawn(self.wm.dpy);
        }

        var mode: Mode = .{ .kind = kind, .arena = .init(self.gpa) };
        errdefer mode.arena.deinit();
        try self.snapshot(&mode);
        self.mode = mode;
        self.refilter() catch |err| {
            self.closeMode();
            return err;
        };

        const monitor = ui_mod.chooseMonitor(self.wm.dpy, self.wm.root, self.wm.activeWindow());
        if (!self.ui.show(monitor, c.CurrentTime, self.mode.?.rows.items.len)) {
            log.err("could not grab the keyboard", .{});
            self.closeMode();
            return;
        }
        self.render();
        trace.drawn(self.wm.dpy);
    }

    /// Builds the Mode's sections and rows from the current Workspaces and
    /// Windows. Jump Mode gets a headed section for each kind.
    fn snapshot(self: *Daemon, m: *Mode) !void {
        const arena = m.arena.allocator();
        // Launch Mode needs nothing from the X server.
        const windows = if (m.kind == .launch) &.{} else try self.wm.windows(arena, self.ui.win);
        const headed = m.kind == .jump;
        if (m.kind == .workspaces or m.kind == .jump) {
            try self.addWorkspaceSection(m, windows, if (headed) "Workspaces" else null);
            if (headed) m.sections.items[m.sections.items.len - 1].empty_query_limit = jump_recent_workspaces;
        }
        if (m.kind == .windows or m.kind == .jump) {
            try self.addWindowSection(m, windows, if (headed) "Windows" else null);
        }
        if (m.kind == .launch or m.kind == .jump) {
            try self.addAppSection(m, if (headed) "Applications" else null);
        }
        m.shown_buf = try arena.alloc(usize, m.rows.items.len);
        m.rank_buf = try arena.alloc(usize, m.rows.items.len);
    }

    fn addRow(m: *Mode, row: ui_mod.Row, target: Target, fields: []const []const u8) !void {
        const arena = m.arena.allocator();
        try m.rows.append(arena, row);
        try m.targets.append(arena, target);
        try m.fields.append(arena, fields);
    }

    fn beginSection(m: *Mode, heading: ?[]const u8) !Section {
        var section: Section = .{ .heading = null, .start = 0, .len = 0 };
        if (heading) |h| {
            section.heading = m.rows.items.len;
            try addRow(m, .{ .primary = h, .secondary = "", .heading = true }, .heading, &.{});
        }
        section.start = m.rows.items.len;
        return section;
    }

    fn endSection(m: *Mode, section: *Section) !void {
        section.len = m.rows.items.len - section.start;
        try m.sections.append(m.arena.allocator(), section.*);
    }

    /// Workspaces in Workspace History order, then any never visited.
    fn addWorkspaceSection(self: *Daemon, m: *Mode, windows: []const xwm.Window, heading: ?[]const u8) !void {
        const arena = m.arena.allocator();
        const count: u32 = @intCast(self.names.len);
        const order = try arena.alloc(u32, count);
        var n: usize = 0;
        for (self.ws_history.entries.items) |e| {
            if (e.index < count) {
                order[n] = e.index;
                n += 1;
            }
        }
        for (0..count) |i| {
            const idx: u32 = @intCast(i);
            if (std.mem.indexOfScalar(u32, order[0..n], idx) == null) {
                order[n] = idx;
                n += 1;
            }
        }

        var section = try beginSection(m, heading);
        for (order) |idx| {
            // Apps on this Workspace, for the dim column.
            var apps: std.ArrayList([]const u8) = .empty;
            for (windows) |w| {
                if (w.workspace != idx or w.app.len == 0) continue;
                var seen = false;
                for (apps.items) |a| {
                    if (std.mem.eql(u8, a, w.app)) seen = true;
                }
                if (!seen) try apps.append(arena, w.app);
            }
            const name = try arena.dupe(u8, self.names[idx]);
            const app_list = try std.mem.join(arena, ", ", apps.items);
            const secondary = if (app_list.len > 0)
                try std.fmt.allocPrint(arena, "{d} · {s}", .{ idx + 1, app_list })
            else
                try std.fmt.allocPrint(arena, "{d}", .{idx + 1});
            const fields = try arena.alloc([]const u8, 1);
            fields[0] = name;
            try addRow(m, .{ .primary = name, .secondary = secondary }, .{ .workspace = idx }, fields);
        }
        try endSection(m, &section);
    }

    /// Windows in Window History order, then the rest in client-list order.
    fn addWindowSection(self: *Daemon, m: *Mode, windows_in: []const xwm.Window, heading: ?[]const u8) !void {
        const arena = m.arena.allocator();
        const windows = try arena.dupe(xwm.Window, windows_in);
        std.sort.insertion(xwm.Window, windows, &self.win_history, struct {
            fn lessThan(h: *const core.WindowHistory, a: xwm.Window, b: xwm.Window) bool {
                return h.rankOf(@truncate(a.id)) < h.rankOf(@truncate(b.id));
            }
        }.lessThan);

        var section = try beginSection(m, heading);
        for (windows) |w| {
            const ws_name: []const u8 = if (w.workspace == xwm.sticky)
                "all Workspaces"
            else if (w.workspace < self.names.len)
                try arena.dupe(u8, self.names[w.workspace])
            else
                "";
            const fields = try arena.alloc([]const u8, 3);
            fields[0] = w.title;
            fields[1] = w.app;
            fields[2] = ws_name;
            try addRow(m, .{
                .primary = if (w.title.len > 0) w.title else w.app,
                .secondary = try std.fmt.allocPrint(arena, "{s} · {s}", .{ w.app, ws_name }),
            }, .{ .window = w }, fields);
        }
        try endSection(m, &section);
    }

    /// Applications in Application History order, then the rest by name.
    fn addAppSection(self: *Daemon, m: *Mode, heading: ?[]const u8) !void {
        const arena = m.arena.allocator();
        var section = try beginSection(m, heading);
        try m.rows.appendSlice(arena, self.app_rows.rows);
        try m.targets.appendSlice(arena, self.app_rows.targets);
        try m.fields.appendSlice(arena, self.app_rows.fields);
        section.ranker.how = .name_first;
        // Jump Mode only says they're there until you type.
        if (heading != null) section.empty_query_limit = 0;
        try endSection(m, &section);
    }

    fn closeMode(self: *Daemon) void {
        self.ui.hide();
        if (self.mode) |*m| {
            m.query.deinit(self.gpa);
            m.arena.deinit();
            self.mode = null;
        }
    }

    fn render(self: *Daemon) void {
        const m = &(self.mode orelse return);
        const prompt = switch (m.kind) {
            .jump => "Jump",
            .windows => "Window",
            .workspaces => "Workspace",
            .launch => "Launch",
        };
        self.ui.render(prompt, m.query.items, m.rows.items, m.shown, m.selection);
    }

    fn isHeading(m: *const Mode, pos: usize) bool {
        return m.targets.items[m.shown[pos]] == .heading;
    }

    /// Moves the Selection by `delta` selectable rows, skipping headings.
    /// It stops at the first and last entries rather than wrapping.
    fn move(self: *Daemon, delta: isize) void {
        const m = &(self.mode orelse return);
        if (m.shown.len == 0) return;
        var pos = m.selection;
        var steps = @abs(delta);
        var candidate = pos;
        while (steps > 0) {
            if (delta > 0) {
                if (candidate + 1 >= m.shown.len) break;
                candidate += 1;
            } else {
                if (candidate == 0) break;
                candidate -= 1;
            }
            if (!isHeading(m, candidate)) {
                pos = candidate;
                steps -= 1;
            }
        }
        m.selection = pos;
        self.render();
    }

    /// Re-ranks every section against the query. Each section is ranked
    /// on its own; a heading is shown only above a non-empty section, or
    /// with a note that typing will fill it.
    fn refilter(self: *Daemon) !void {
        const m = &(self.mode orelse return);
        var n: usize = 0;
        for (m.sections.items) |*s| {
            const limit = if (m.query.items.len == 0) s.empty_query_limit else null;
            var note: []const u8 = "";
            var ranked: []const usize = &.{};
            if (limit == 0) {
                if (s.len > 0) note = "type to search";
            } else {
                ranked = try s.ranker.rank(m.arena.allocator(), m.query.items, m.fields.items[s.start..][0..s.len], m.rank_buf);
                if (limit) |l| {
                    if (ranked.len > l) {
                        note = try std.fmt.allocPrint(m.arena.allocator(), "{d} of {d} · type to search all", .{ l, ranked.len });
                        ranked = ranked[0..l];
                    }
                }
            }
            if (s.heading) |h| m.rows.items[h].secondary = note;
            if (ranked.len == 0 and note.len == 0) continue;
            if (s.heading) |h| {
                m.shown_buf[n] = h;
                n += 1;
            }
            for (ranked) |r| {
                m.shown_buf[n] = s.start + r;
                n += 1;
            }
        }
        m.shown = m.shown_buf[0..n];
        m.selection = defaultSelection(m);
        self.render();
    }

    /// With a query: the first match. Without one: the 2nd entry of the
    /// last section that lists any — the Previous Window in Jump and Window Mode, the
    /// Previous Workspace in Workspace Mode — else the first entry. Launch
    /// Mode has no "current" entry to skip, so it starts at the first.
    fn defaultSelection(m: *const Mode) usize {
        var first: ?usize = null;
        for (0..m.shown.len) |pos| {
            if (!isHeading(m, pos)) {
                first = pos;
                break;
            }
        }
        if (m.query.items.len == 0 and m.kind != .launch and m.sections.items.len > 0) {
            var i = m.sections.items.len - 1;
            while (i > 0 and (m.sections.items[i].len == 0 or m.sections.items[i].empty_query_limit == 0)) i -= 1;
            const last = m.sections.items[i];
            var seen: usize = 0;
            for (m.shown, 0..) |row, pos| {
                if (row < last.start or row >= last.start + last.len) continue;
                seen += 1;
                if (seen == 2) return pos;
            }
        }
        return first orelse 0;
    }

    fn keyPressed(self: *Daemon, ev: *c.XKeyEvent) !void {
        const m = &(self.mode orelse return);
        switch (self.ui.key(ev, &m.query, self.gpa)) {
            .none => {},
            .edited => try self.refilter(),
            .reload => try self.reload(),
            .next_mode => try self.rotate(m.kind.next()),
            .previous_mode => try self.rotate(m.kind.previous()),
            .jump_mode => if (m.kind != .jump) try self.rotate(.jump),
            .down => self.move(1),
            .up => self.move(-1),
            // A page keeps one row of overlap, so you can see where you were.
            .page_down => self.move(@intCast(@max(1, self.ui.page_rows - 1))),
            .page_up => self.move(-@as(isize, @intCast(@max(1, self.ui.page_rows - 1)))),
            .cancel => self.closeMode(),
            .accept => self.acceptSelection(ev.time),
            .accept_create => self.createFromQuery(),
        }
    }

    /// Ctrl+R: reads the Applications again and refreshes the open Mode,
    /// keeping the query.
    fn reload(self: *Daemon) !void {
        const kind = (self.mode orelse return).kind;
        self.rescan();
        try self.replaceMode(kind);
    }

    /// Changes the open Mode to another, keeping the query.
    fn rotate(self: *Daemon, kind: ModeKind) !void {
        trace.relabel("rotate");
        try self.replaceMode(kind);
    }

    /// Puts a fresh Mode in place of the open one, keeping the query. The
    /// popup stays up, with its grabs. The old Mode is freed first, as the
    /// heap wouldn't shrink again after holding both.
    fn replaceMode(self: *Daemon, kind: ModeKind) !void {
        const m = &(self.mode orelse return);
        errdefer self.closeMode();
        const query = m.query;
        m.arena.deinit();
        m.* = .{ .kind = kind, .arena = .init(self.gpa), .query = query };
        try self.snapshot(m);
        self.ui.resize(m.rows.items.len);
        try self.refilter();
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
        self.created.?.until = nowMs() + Created.window_ms;
    }

    fn acceptSelection(self: *Daemon, time: c.Time) void {
        const m = &(self.mode orelse return);
        if (m.shown.len == 0) return;
        const target = m.targets.items[m.shown[m.selection]];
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
