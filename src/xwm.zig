//! Reading and changing Workspace and Window state through EWMH on the root
//! window. Creating a Workspace goes through xfconf if xfwm4 is running.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;

pub const WindowId = c.Window;

/// Marks a Window that is on every Workspace (`_NET_WM_DESKTOP`).
pub const sticky: u32 = 0xFFFF_FFFF;

/// Far more than anyone has; a count beyond this is bogus.
const max_workspaces = 1024;

pub const Atoms = struct {
    utf8_string: c.Atom,
    net_current_desktop: c.Atom,
    net_number_of_desktops: c.Atom,
    net_desktop_names: c.Atom,
    net_active_window: c.Atom,
    net_client_list: c.Atom,
    net_client_list_stacking: c.Atom,
    net_supporting_wm_check: c.Atom,
    net_wm_name: c.Atom,
    net_wm_desktop: c.Atom,
    net_wm_state: c.Atom,
    net_wm_state_skip_taskbar: c.Atom,
    net_wm_window_type: c.Atom,
    net_wm_window_type_dock: c.Atom,
    net_wm_window_type_desktop: c.Atom,

    fn init(dpy: *c.Display) Atoms {
        const intern = struct {
            fn f(d: *c.Display, name: [:0]const u8) c.Atom {
                return c.XInternAtom(d, name, c.False);
            }
        }.f;
        return .{
            .utf8_string = intern(dpy, "UTF8_STRING"),
            .net_current_desktop = intern(dpy, "_NET_CURRENT_DESKTOP"),
            .net_number_of_desktops = intern(dpy, "_NET_NUMBER_OF_DESKTOPS"),
            .net_desktop_names = intern(dpy, "_NET_DESKTOP_NAMES"),
            .net_active_window = intern(dpy, "_NET_ACTIVE_WINDOW"),
            .net_client_list = intern(dpy, "_NET_CLIENT_LIST"),
            .net_client_list_stacking = intern(dpy, "_NET_CLIENT_LIST_STACKING"),
            .net_supporting_wm_check = intern(dpy, "_NET_SUPPORTING_WM_CHECK"),
            .net_wm_name = intern(dpy, "_NET_WM_NAME"),
            .net_wm_desktop = intern(dpy, "_NET_WM_DESKTOP"),
            .net_wm_state = intern(dpy, "_NET_WM_STATE"),
            .net_wm_state_skip_taskbar = intern(dpy, "_NET_WM_STATE_SKIP_TASKBAR"),
            .net_wm_window_type = intern(dpy, "_NET_WM_WINDOW_TYPE"),
            .net_wm_window_type_dock = intern(dpy, "_NET_WM_WINDOW_TYPE_DOCK"),
            .net_wm_window_type_desktop = intern(dpy, "_NET_WM_WINDOW_TYPE_DESKTOP"),
        };
    }
};

pub const Window = struct {
    id: WindowId,
    /// Owned.
    title: []u8,
    /// The app, from the class part of WM_CLASS. Owned.
    app: []u8,
    /// 0-based Workspace index, or `sticky`.
    workspace: u32,
};

/// Xlib's own handler exits. A Window can close at any moment, so requests
/// about one may fail; whatever asked sees no reply.
fn ignoreError(_: ?*c.Display, ev: [*c]c.XErrorEvent) callconv(.c) c_int {
    if (ev.*.error_code != c.BadWindow) {
        std.log.err("X error {d} from request {d}", .{ ev.*.error_code, ev.*.request_code });
    }
    return 0;
}

pub const Wm = struct {
    dpy: *c.Display,
    screen: c_int,
    root: c.Window,
    atoms: Atoms,

    pub fn open() !Wm {
        const dpy = c.XOpenDisplay(null) orelse return error.CannotOpenDisplay;
        _ = c.XSetErrorHandler(ignoreError);
        const screen = c.XDefaultScreen(dpy);
        return .{
            .dpy = dpy,
            .screen = screen,
            .root = c.XRootWindow(dpy, screen),
            .atoms = .init(dpy),
        };
    }

    pub fn close(self: *Wm) void {
        _ = c.XCloseDisplay(self.dpy);
    }

    pub fn watchRoot(self: *Wm) void {
        _ = c.XSelectInput(self.dpy, self.root, c.PropertyChangeMask);
    }

    // ---- reading -------------------------------------------------------

    const Prop = struct {
        data: [*c]u8,
        format: c_int,
        nitems: c_ulong,

        fn deinit(p: Prop) void {
            if (p.data != null) _ = c.XFree(p.data);
        }

        /// Format-32 properties are delivered as arrays of C longs.
        fn longs(p: Prop) []const c_ulong {
            if (p.format != 32 or p.data == null) return &.{};
            const ptr: [*]const c_ulong = @ptrCast(@alignCast(p.data));
            return ptr[0..p.nitems];
        }

        fn bytes(p: Prop) []const u8 {
            if (p.format != 8 or p.data == null) return &.{};
            return p.data[0..p.nitems];
        }
    };

    fn getProp(self: *Wm, win: c.Window, prop: c.Atom, req_type: c.Atom) ?Prop {
        var actual_type: c.Atom = 0;
        var format: c_int = 0;
        var nitems: c_ulong = 0;
        var after: c_ulong = 0;
        var data: [*c]u8 = null;
        const rc = c.XGetWindowProperty(self.dpy, win, prop, 0, 1 << 20, c.False, req_type, &actual_type, &format, &nitems, &after, &data);
        if (rc != c.Success or actual_type == c.None) {
            if (data != null) _ = c.XFree(data);
            return null;
        }
        return .{ .data = data, .format = format, .nitems = nitems };
    }

    fn getCardinal(self: *Wm, win: c.Window, prop: c.Atom) ?u32 {
        const p = self.getProp(win, prop, c.XA_CARDINAL) orelse return null;
        defer p.deinit();
        const l = p.longs();
        if (l.len == 0) return null;
        return @truncate(l[0]);
    }

    pub fn currentWorkspace(self: *Wm) u32 {
        return self.getCardinal(self.root, self.atoms.net_current_desktop) orelse 0;
    }

    pub fn workspaceCount(self: *Wm) u32 {
        // Any X client can set this, so don't allocate for whatever it says.
        return @min(self.getCardinal(self.root, self.atoms.net_number_of_desktops) orelse 1, max_workspaces);
    }

    pub fn activeWindow(self: *Wm) WindowId {
        const p = self.getProp(self.root, self.atoms.net_active_window, c.XA_WINDOW) orelse return 0;
        defer p.deinit();
        const l = p.longs();
        return if (l.len > 0) l[0] else 0;
    }

    /// Workspace names, one per Workspace. Missing names become
    /// "Workspace N" (1-based), matching xfwm4. Caller frees with `freeNames`.
    pub fn workspaceNames(self: *Wm, gpa: Allocator) ![][]u8 {
        const count = self.workspaceCount();
        const names = try gpa.alloc([]u8, count);
        var filled: usize = 0;
        errdefer {
            for (names[0..filled]) |n| gpa.free(n);
            gpa.free(names);
        }
        if (self.getProp(self.root, self.atoms.net_desktop_names, self.atoms.utf8_string)) |p| {
            defer p.deinit();
            var it = std.mem.splitScalar(u8, p.bytes(), 0);
            while (filled < count) {
                const name = it.next() orelse break;
                names[filled] = try gpa.dupe(u8, name);
                filled += 1;
            }
        }
        while (filled < count) : (filled += 1) {
            names[filled] = try std.fmt.allocPrint(gpa, "Workspace {d}", .{filled + 1});
        }
        return names;
    }

    pub fn clientList(self: *Wm, gpa: Allocator) ![]WindowId {
        const p = self.getProp(self.root, self.atoms.net_client_list, c.XA_WINDOW) orelse return gpa.alloc(WindowId, 0);
        defer p.deinit();
        return gpa.dupe(WindowId, p.longs());
    }

    /// Windows a user can switch to, in client-list order. Caller frees
    /// with `freeWindows`.
    pub fn windows(self: *Wm, gpa: Allocator, exclude: WindowId) ![]Window {
        const ids = try self.clientList(gpa);
        defer gpa.free(ids);

        var list: std.ArrayList(Window) = .empty;
        defer list.deinit(gpa);
        errdefer for (list.items) |w| freeWindow(gpa, w);

        for (ids) |id| {
            if (id == exclude or !self.isSwitchable(id)) continue;
            const title = try self.windowTitle(gpa, id);
            errdefer gpa.free(title);
            const app = try self.windowApp(gpa, id);
            errdefer gpa.free(app);
            try list.append(gpa, .{
                .id = id,
                .title = title,
                .app = app,
                .workspace = self.getCardinal(id, self.atoms.net_wm_desktop) orelse sticky,
            });
        }
        return list.toOwnedSlice(gpa);
    }

    fn isSwitchable(self: *Wm, id: WindowId) bool {
        if (self.getProp(id, self.atoms.net_wm_window_type, c.XA_ATOM)) |p| {
            defer p.deinit();
            for (p.longs()) |t| {
                if (t == self.atoms.net_wm_window_type_dock or t == self.atoms.net_wm_window_type_desktop) return false;
            }
        }
        if (self.getProp(id, self.atoms.net_wm_state, c.XA_ATOM)) |p| {
            defer p.deinit();
            for (p.longs()) |s| {
                if (s == self.atoms.net_wm_state_skip_taskbar) return false;
            }
        }
        return true;
    }

    fn windowTitle(self: *Wm, gpa: Allocator, id: WindowId) ![]u8 {
        if (self.getProp(id, self.atoms.net_wm_name, self.atoms.utf8_string)) |p| {
            defer p.deinit();
            if (p.bytes().len > 0) return gpa.dupe(u8, p.bytes());
        }
        if (self.getProp(id, c.XA_WM_NAME, c.AnyPropertyType)) |p| {
            defer p.deinit();
            return gpa.dupe(u8, p.bytes());
        }
        return gpa.dupe(u8, "");
    }

    fn windowApp(self: *Wm, gpa: Allocator, id: WindowId) ![]u8 {
        const p = self.getProp(id, c.XA_WM_CLASS, c.XA_STRING) orelse return gpa.dupe(u8, "");
        defer p.deinit();
        // WM_CLASS is "instance\0Class\0"; use the instance, which is lower-case.
        var it = std.mem.splitScalar(u8, p.bytes(), 0);
        return gpa.dupe(u8, it.next() orelse "");
    }

    pub fn windowExists(self: *Wm, gpa: Allocator, id: WindowId) bool {
        const ids = self.clientList(gpa) catch return true;
        defer gpa.free(ids);
        return std.mem.indexOfScalar(WindowId, ids, id) != null;
    }

    // ---- acting --------------------------------------------------------

    fn sendRootMessage(self: *Wm, win: c.Window, msg_type: c.Atom, data: [5]c_long) void {
        var ev: c.XEvent = std.mem.zeroes(c.XEvent);
        ev.xclient.type = c.ClientMessage;
        ev.xclient.window = win;
        ev.xclient.message_type = msg_type;
        ev.xclient.format = 32;
        ev.xclient.data.l = data;
        _ = c.XSendEvent(self.dpy, self.root, c.False, c.SubstructureRedirectMask | c.SubstructureNotifyMask, &ev);
    }

    pub fn switchWorkspace(self: *Wm, index: u32, time: c.Time) void {
        self.sendRootMessage(self.root, self.atoms.net_current_desktop, .{ index, @intCast(time), 0, 0, 0 });
        _ = c.XFlush(self.dpy);
    }

    /// Activates a Window (raising, focusing and un-minimizing it). The
    /// source indication 2 tells the window manager this is a pager-like
    /// request from the user, so focus-stealing prevention doesn't block it.
    pub fn activateWindow(self: *Wm, id: WindowId, time: c.Time) void {
        self.sendRootMessage(id, self.atoms.net_active_window, .{ 2, @intCast(time), 0, 0, 0 });
        _ = c.XFlush(self.dpy);
    }

    /// Whether xfwm4 is the window manager. Asked each time, as it can change.
    fn isXfwm4(self: *Wm) bool {
        const check = self.getProp(self.root, self.atoms.net_supporting_wm_check, c.XA_WINDOW) orelse return false;
        defer check.deinit();
        const ids = check.longs();
        if (ids.len == 0) return false;
        const name = self.getProp(ids[0], self.atoms.net_wm_name, self.atoms.utf8_string) orelse return false;
        defer name.deinit();
        return std.mem.eql(u8, name.bytes(), "Xfwm4");
    }

    pub const Via = enum { xfconf, ewmh };

    /// Asks for a Workspace to be added, and says how it asked. The window
    /// manager may take a while, or ignore it.
    pub fn addWorkspace(self: *Wm, gpa: Allocator) !Via {
        const count = self.workspaceCount() + 1;
        if (self.isXfwm4()) {
            // The store xfwm4 keeps Workspace count and names in.
            var buf: [16]u8 = undefined;
            const arg = try std.fmt.bufPrint(&buf, "{d}", .{count});
            try run(gpa, &.{ "xfconf-query", "-c", "xfwm4", "-p", "/general/workspace_count", "-s", arg });
            return .xfconf;
        }
        self.sendRootMessage(self.root, self.atoms.net_number_of_desktops, .{ count, 0, 0, 0, 0 });
        _ = c.XFlush(self.dpy);
        return .ewmh;
    }

    /// Sets the Workspaces' names to `names`, but with `name` at `index`,
    /// which may be one past the end.
    pub fn nameWorkspace(self: *Wm, gpa: Allocator, via: Via, names: []const []const u8, index: usize, name: []const u8) !void {
        const count = @max(names.len, index + 1);
        switch (via) {
            .xfconf => {
                var argv: std.ArrayList([]const u8) = .empty;
                defer argv.deinit(gpa);
                try argv.appendSlice(gpa, &.{ "xfconf-query", "-c", "xfwm4", "-p", "/general/workspace_names" });
                for (0..count) |i| {
                    try argv.appendSlice(gpa, &.{ "-s", if (i == index) name else names[i] });
                }
                try run(gpa, argv.items);
            },
            .ewmh => {
                var value: std.ArrayList(u8) = .empty;
                defer value.deinit(gpa);
                for (0..count) |i| {
                    try value.appendSlice(gpa, if (i == index) name else names[i]);
                    try value.append(gpa, 0);
                }
                _ = c.XChangeProperty(self.dpy, self.root, self.atoms.net_desktop_names, self.atoms.utf8_string, 8, c.PropModeReplace, value.items.ptr, @intCast(value.items.len));
                _ = c.XFlush(self.dpy);
            },
        }
    }
};

pub fn freeNames(gpa: Allocator, names: [][]u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

pub fn freeWindows(gpa: Allocator, list: []Window) void {
    for (list) |w| freeWindow(gpa, w);
    gpa.free(list);
}

fn freeWindow(gpa: Allocator, w: Window) void {
    gpa.free(w.title);
    gpa.free(w.app);
}

/// Runs a command and waits for it to succeed, with stdio detached.
fn run(gpa: Allocator, argv: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cargv = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |a, i| cargv[i] = try arena.dupeSentinel(u8, a, 0);

    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        const devnull = c.open("/dev/null", c.O_RDWR);
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
        }
        _ = c.execvp(cargv[0].?, @ptrCast(cargv.ptr));
        c._exit(127);
    }
    var status: c_int = 0;
    while (c.waitpid(pid, &status, 0) < 0) {
        if (c.__errno_location().* != c.EINTR) return error.WaitFailed;
    }
    if (status != 0) return error.CommandFailed;
}
