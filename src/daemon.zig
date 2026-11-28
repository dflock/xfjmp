//! The resident daemon: watches the root window to keep Workspace History
//! and Window History, serves client requests, and runs the Modes.

const std = @import("std");
const c = @import("c");
const core = @import("core");
const xwm = @import("xwm.zig");
const ipc = @import("ipc.zig");
const ui_mod = @import("ui.zig");
const StateFile = @import("state_file.zig").StateFile;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.xfjmp);

const ModeKind = enum { windows, workspaces };

/// Set by SIGTERM/SIGINT so the loop can exit and remove the socket.
var stop_requested = std.atomic.Value(bool).init(false);

fn requestStop(_: c_int) callconv(.c) void {
    stop_requested.store(true, .release);
}

/// A Mode while it is open. Everything shown is a snapshot taken when the
/// Mode opened, owned by `arena`.
const Mode = struct {
    kind: ModeKind,
    arena: std.heap.ArenaAllocator,
    advance: ui_mod.Combo,
    rows: []ui_mod.Row,
    fields: []const []const []const u8,
    /// For Window Mode: the Window behind each row.
    windows: []xwm.Window = &.{},
    /// For Workspace Mode: the Workspace index behind each row.
    workspaces: []u32 = &.{},
    shown_buf: []usize,
    shown: []usize,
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
    mode: ?Mode = null,
    /// Index of a Workspace being created, to switch to once it exists.
    pending_switch: ?u32 = null,

    pub fn run(gpa: Allocator) !void {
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
            .state_file = try StateFile.init(gpa),
            .names = try wm.workspaceNames(gpa),
            .current = wm.currentWorkspace(),
            .ws_history = .init(gpa),
            .win_history = .init(gpa),
        };
        defer self.deinit();

        const saved = try self.state_file.read(gpa);
        defer gpa.free(saved);
        try self.ws_history.load(saved, self.namesConst());
        try self.ws_history.visit(self.current, self.namesConst());
        self.save();
        const active = self.wm.activeWindow();
        if (active != 0) try self.win_history.focus(@truncate(active));

        try self.loop();
    }

    fn deinit(self: *Daemon) void {
        self.closeMode();
        xwm.freeNames(self.gpa, self.names);
        self.ws_history.deinit();
        self.win_history.deinit();
        self.state_file.deinit(self.gpa);
    }

    fn namesConst(self: *const Daemon) []const []const u8 {
        return @ptrCast(self.names);
    }

    fn loop(self: *Daemon) !void {
        const xfd = c.XConnectionNumber(self.wm.dpy);
        while (!stop_requested.load(.acquire)) {
            while (c.XPending(self.wm.dpy) > 0) {
                var ev: c.XEvent = undefined;
                _ = c.XNextEvent(self.wm.dpy, &ev);
                if (c.XFilterEvent(&ev, c.None) != 0) continue;
                self.handleX(&ev) catch |err| log.err("handling X event: {t}", .{err});
            }
            var fds = [_]c.struct_pollfd{
                .{ .fd = xfd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.listen_fd, .events = c.POLLIN, .revents = 0 },
            };
            if (c.poll(&fds, fds.len, -1) < 0) {
                if (c.__errno_location().* == c.EINTR) continue;
                return error.PollFailed;
            }
            if (fds[0].revents & (c.POLLHUP | c.POLLERR) != 0) return error.XConnectionLost;
            if (fds[1].revents & c.POLLIN != 0) self.accept();
        }
    }

    fn accept(self: *Daemon) void {
        const fd = c.accept(self.listen_fd, null, null);
        if (fd < 0) return;
        defer _ = c.close(fd);
        var buf: [256]u8 = undefined;
        const req = ipc.receive(fd, &buf) orelse return;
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
            .windows => try self.openMode(.windows, req.key),
            .workspaces => try self.openMode(.workspaces, req.key),
        }
    }

    // ---- X events ------------------------------------------------------

    fn handleX(self: *Daemon, ev: *c.XEvent) !void {
        switch (ev.type) {
            c.PropertyNotify => if (ev.xproperty.window == self.wm.root) try self.rootChanged(ev.xproperty.atom),
            c.KeyPress => if (self.mode != null) try self.keyPressed(&ev.xkey),
            c.Expose => if (ev.xexpose.count == 0) self.render(),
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
            if (self.pending_switch) |idx| {
                if (idx < self.names.len) {
                    self.pending_switch = null;
                    self.wm.switchWorkspace(idx, c.CurrentTime);
                }
            }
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

    fn save(self: *Daemon) void {
        var w: std.Io.Writer.Allocating = .init(self.gpa);
        defer w.deinit();
        self.ws_history.serialize(&w.writer) catch return;
        self.state_file.write(w.written()) catch |err| log.err("saving Workspace History: {t}", .{err});
    }

    // ---- Modes ---------------------------------------------------------

    fn openMode(self: *Daemon, kind: ModeKind, key: []const u8) !void {
        if (self.mode) |*m| {
            if (m.kind == kind) {
                self.move(1);
                return;
            }
            self.closeMode();
        }

        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer arena.deinit();
        var mode: Mode = switch (kind) {
            .windows => try self.snapshotWindows(arena.allocator()),
            .workspaces => try self.snapshotWorkspaces(arena.allocator()),
        };
        mode.arena = arena;
        mode.advance = ui_mod.Combo.parse(self.wm.dpy, key);
        mode.shown = mode.shown_buf[0..mode.rows.len];
        for (mode.shown, 0..) |*s, i| s.* = i;
        mode.selection = if (mode.rows.len > 1) 1 else 0;
        self.mode = mode;

        const monitor = ui_mod.chooseMonitor(self.wm.dpy, self.wm.root, self.wm.activeWindow());
        if (!self.ui.show(monitor, c.CurrentTime, mode.rows.len)) {
            log.err("could not grab the keyboard", .{});
            self.closeMode();
            return;
        }
        self.render();
    }

    fn snapshotWindows(self: *Daemon, arena: Allocator) !Mode {
        const windows = try self.wm.windows(arena, self.ui.win);
        std.sort.insertion(xwm.Window, windows, &self.win_history, struct {
            fn lessThan(h: *const core.WindowHistory, a: xwm.Window, b: xwm.Window) bool {
                return h.rankOf(@truncate(a.id)) < h.rankOf(@truncate(b.id));
            }
        }.lessThan);

        const rows = try arena.alloc(ui_mod.Row, windows.len);
        const fields = try arena.alloc([]const []const u8, windows.len);
        for (windows, rows, fields) |w, *row, *f| {
            const ws_name: []const u8 = if (w.workspace == xwm.sticky)
                "all Workspaces"
            else if (w.workspace < self.names.len)
                self.names[w.workspace]
            else
                "";
            const ws_owned = try arena.dupe(u8, ws_name);
            row.* = .{
                .primary = if (w.title.len > 0) w.title else w.app,
                .secondary = try std.fmt.allocPrint(arena, "{s} · {s}", .{ w.app, ws_owned }),
            };
            const fs = try arena.alloc([]const u8, 3);
            fs[0] = w.title;
            fs[1] = w.app;
            fs[2] = ws_owned;
            f.* = fs;
        }
        return .{
            .kind = .windows,
            .arena = undefined,
            .advance = .{},
            .rows = rows,
            .fields = fields,
            .windows = windows,
            .shown_buf = try arena.alloc(usize, rows.len),
            .shown = &.{},
        };
    }

    fn snapshotWorkspaces(self: *Daemon, arena: Allocator) !Mode {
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

        // Apps on each Workspace, for the dim column.
        const windows = try self.wm.windows(arena, self.ui.win);
        const rows = try arena.alloc(ui_mod.Row, count);
        const fields = try arena.alloc([]const []const u8, count);
        for (order, rows, fields) |idx, *row, *f| {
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
            row.* = .{
                .primary = name,
                .secondary = if (app_list.len > 0)
                    try std.fmt.allocPrint(arena, "{d} · {s}", .{ idx + 1, app_list })
                else
                    try std.fmt.allocPrint(arena, "{d}", .{idx + 1}),
            };
            const fs = try arena.alloc([]const u8, 1);
            fs[0] = name;
            f.* = fs;
        }
        return .{
            .kind = .workspaces,
            .arena = undefined,
            .advance = .{},
            .rows = rows,
            .fields = fields,
            .workspaces = order,
            .shown_buf = try arena.alloc(usize, rows.len),
            .shown = &.{},
        };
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
            .windows => "Window",
            .workspaces => "Workspace",
        };
        self.ui.render(prompt, m.query.items, m.rows, m.shown, m.selection);
    }

    fn move(self: *Daemon, delta: isize) void {
        const m = &(self.mode orelse return);
        if (m.shown.len == 0) return;
        const len: isize = @intCast(m.shown.len);
        const sel: isize = @intCast(m.selection);
        m.selection = @intCast(@mod(sel + delta, len));
        self.render();
    }

    fn refilter(self: *Daemon) !void {
        const m = &(self.mode orelse return);
        m.shown = try core.match.rank(self.gpa, m.query.items, m.fields, m.shown_buf);
        m.selection = if (m.query.items.len == 0 and m.shown.len > 1) 1 else 0;
        self.render();
    }

    fn keyPressed(self: *Daemon, ev: *c.XKeyEvent) !void {
        const m = &(self.mode orelse return);
        switch (self.ui.key(ev, &m.query, self.gpa, m.advance)) {
            .none => {},
            .edited => try self.refilter(),
            .down => self.move(1),
            .up => self.move(-1),
            .cancel => self.closeMode(),
            .accept => self.accept_selection(ev.time, false),
            .accept_create => self.accept_selection(ev.time, true),
        }
    }

    fn accept_selection(self: *Daemon, time: c.Time, create: bool) void {
        const m = &(self.mode orelse return);
        switch (m.kind) {
            .workspaces => {
                if (create) {
                    const name = std.mem.trim(u8, m.query.items, " ");
                    if (name.len == 0) return;
                    const owned = self.gpa.dupe(u8, name) catch return;
                    defer self.gpa.free(owned);
                    const new_index: u32 = @intCast(self.names.len);
                    self.closeMode();
                    self.wm.createWorkspace(self.gpa, owned) catch |err| {
                        log.err("creating Workspace: {t}", .{err});
                        return;
                    };
                    self.pending_switch = new_index;
                    return;
                }
                if (m.shown.len == 0) return;
                const idx = m.workspaces[m.shown[m.selection]];
                self.closeMode();
                if (idx != self.current and idx < self.names.len) self.wm.switchWorkspace(idx, time);
            },
            .windows => {
                if (m.shown.len == 0) return;
                const w = m.windows[m.shown[m.selection]];
                self.closeMode();
                if (!self.wm.windowExists(self.gpa, w.id)) return;
                if (w.workspace != xwm.sticky and w.workspace != self.current) {
                    self.wm.switchWorkspace(w.workspace, time);
                }
                self.wm.activateWindow(w.id, time);
            },
        }
    }
};
