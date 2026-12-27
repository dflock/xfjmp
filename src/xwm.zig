//! Reading and changing Workspace and Window state through EWMH on the root
//! window. Creating a Workspace goes through xfconf if xfwm4 is running.

const std = @import("std");
const c = @import("c");
const core = @import("core");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;

const WindowId = core.WindowId;

/// Marks a Window that is on every Workspace (`_NET_WM_DESKTOP`).
pub const sticky: u32 = 0xFFFF_FFFF;

/// Far more than anyone has; a count beyond this is bogus.
const max_workspaces = 1024;

/// Each field has the name of the atom it holds.
pub const Atoms = struct {
    UTF8_STRING: c.Atom,
    _NET_CURRENT_DESKTOP: c.Atom,
    _NET_NUMBER_OF_DESKTOPS: c.Atom,
    _NET_DESKTOP_NAMES: c.Atom,
    _NET_ACTIVE_WINDOW: c.Atom,
    _NET_CLIENT_LIST: c.Atom,
    _NET_SUPPORTING_WM_CHECK: c.Atom,
    _NET_WM_NAME: c.Atom,
    _NET_WM_DESKTOP: c.Atom,
    _NET_WM_STATE: c.Atom,
    _NET_WM_STATE_SKIP_TASKBAR: c.Atom,
    _NET_WM_WINDOW_TYPE: c.Atom,
    _NET_WM_WINDOW_TYPE_DOCK: c.Atom,
    _NET_WM_WINDOW_TYPE_DESKTOP: c.Atom,

    fn init(dpy: *c.Display) Atoms {
        var atoms: Atoms = undefined;
        inline for (comptime std.meta.fieldNames(Atoms)) |name| {
            @field(atoms, name) = c.XInternAtom(dpy, name ++ "", c.False);
        }
        return atoms;
    }
};

pub const Window = struct {
    id: WindowId,
    title: []const u8,
    /// The app, from the instance part of WM_CLASS.
    app: []const u8,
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
        return self.getCardinal(self.root, self.atoms._NET_CURRENT_DESKTOP) orelse 0;
    }

    pub fn workspaceCount(self: *Wm) u32 {
        // Any X client can set this, so don't allocate for whatever it says.
        return @min(self.getCardinal(self.root, self.atoms._NET_NUMBER_OF_DESKTOPS) orelse 1, max_workspaces);
    }

    pub fn activeWindow(self: *Wm) WindowId {
        const p = self.getProp(self.root, self.atoms._NET_ACTIVE_WINDOW, c.XA_WINDOW) orelse return 0;
        defer p.deinit();
        const l = p.longs();
        return if (l.len > 0) @truncate(l[0]) else 0;
    }

    /// Workspace names, one per Workspace. Missing names become
    /// "Workspace N" (1-based), matching xfwm4. Caller frees with `freeNames`.
    pub fn workspaceNames(self: *Wm, gpa: Allocator) ![][]const u8 {
        const count = self.workspaceCount();
        const names = try gpa.alloc([]const u8, count);
        var filled: usize = 0;
        errdefer {
            for (names[0..filled]) |n| gpa.free(n);
            gpa.free(names);
        }
        if (self.getProp(self.root, self.atoms._NET_DESKTOP_NAMES, self.atoms.UTF8_STRING)) |p| {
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
        const p = self.getProp(self.root, self.atoms._NET_CLIENT_LIST, c.XA_WINDOW) orelse return gpa.alloc(WindowId, 0);
        defer p.deinit();
        const ids = try gpa.alloc(WindowId, p.longs().len);
        for (p.longs(), ids) |long, *id| id.* = @truncate(long);
        return ids;
    }

    /// Windows a user can switch to, in client-list order.
    pub fn windows(self: *Wm, arena: Allocator, exclude: c.Window) ![]Window {
        var list: std.ArrayList(Window) = .empty;
        for (try self.clientList(arena)) |id| {
            if (id == exclude or !self.isSwitchable(id)) continue;
            try list.append(arena, .{
                .id = id,
                .title = try self.windowTitle(arena, id),
                .app = try self.windowApp(arena, id),
                .workspace = self.getCardinal(id, self.atoms._NET_WM_DESKTOP) orelse sticky,
            });
        }
        return list.items;
    }

    fn isSwitchable(self: *Wm, id: WindowId) bool {
        if (self.getProp(id, self.atoms._NET_WM_WINDOW_TYPE, c.XA_ATOM)) |p| {
            defer p.deinit();
            for (p.longs()) |t| {
                if (t == self.atoms._NET_WM_WINDOW_TYPE_DOCK or t == self.atoms._NET_WM_WINDOW_TYPE_DESKTOP) return false;
            }
        }
        if (self.getProp(id, self.atoms._NET_WM_STATE, c.XA_ATOM)) |p| {
            defer p.deinit();
            for (p.longs()) |s| {
                if (s == self.atoms._NET_WM_STATE_SKIP_TASKBAR) return false;
            }
        }
        return true;
    }

    fn windowTitle(self: *Wm, arena: Allocator, id: WindowId) ![]const u8 {
        if (self.getProp(id, self.atoms._NET_WM_NAME, self.atoms.UTF8_STRING)) |p| {
            defer p.deinit();
            if (p.bytes().len > 0) return arena.dupe(u8, p.bytes());
        }
        if (self.getProp(id, c.XA_WM_NAME, c.AnyPropertyType)) |p| {
            defer p.deinit();
            return arena.dupe(u8, p.bytes());
        }
        return "";
    }

    fn windowApp(self: *Wm, arena: Allocator, id: WindowId) ![]const u8 {
        const p = self.getProp(id, c.XA_WM_CLASS, c.XA_STRING) orelse return "";
        defer p.deinit();
        // WM_CLASS is "instance\0Class\0"; use the instance, which is lower-case.
        var it = std.mem.splitScalar(u8, p.bytes(), 0);
        return arena.dupe(u8, it.next() orelse "");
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
        self.sendRootMessage(self.root, self.atoms._NET_CURRENT_DESKTOP, .{ index, @intCast(time), 0, 0, 0 });
        _ = c.XFlush(self.dpy);
    }

    /// Activates a Window (raising, focusing and un-minimizing it). The
    /// source indication 2 tells the window manager this is a pager-like
    /// request from the user, so focus-stealing prevention doesn't block it.
    pub fn activateWindow(self: *Wm, id: WindowId, time: c.Time) void {
        self.sendRootMessage(id, self.atoms._NET_ACTIVE_WINDOW, .{ 2, @intCast(time), 0, 0, 0 });
        _ = c.XFlush(self.dpy);
    }

    /// Whether xfwm4 is the window manager. Asked each time, as it can change.
    fn isXfwm4(self: *Wm) bool {
        const check = self.getProp(self.root, self.atoms._NET_SUPPORTING_WM_CHECK, c.XA_WINDOW) orelse return false;
        defer check.deinit();
        const ids = check.longs();
        if (ids.len == 0) return false;
        const name = self.getProp(ids[0], self.atoms._NET_WM_NAME, self.atoms.UTF8_STRING) orelse return false;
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
            try sys.run(gpa, &.{ "xfconf-query", "-c", "xfwm4", "-p", "/general/workspace_count", "-s", arg });
            return .xfconf;
        }
        self.sendRootMessage(self.root, self.atoms._NET_NUMBER_OF_DESKTOPS, .{ count, 0, 0, 0, 0 });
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
                try sys.run(gpa, argv.items);
            },
            .ewmh => {
                var value: std.ArrayList(u8) = .empty;
                defer value.deinit(gpa);
                for (0..count) |i| {
                    try value.appendSlice(gpa, if (i == index) name else names[i]);
                    try value.append(gpa, 0);
                }
                _ = c.XChangeProperty(self.dpy, self.root, self.atoms._NET_DESKTOP_NAMES, self.atoms.UTF8_STRING, 8, c.PropModeReplace, value.items.ptr, @intCast(value.items.len));
                _ = c.XFlush(self.dpy);
            },
        }
    }
};

pub fn freeNames(gpa: Allocator, names: []const []const u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}
