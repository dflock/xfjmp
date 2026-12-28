//! Reading and changing Workspace and Window state through EWMH on the root
//! window.

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Event = @import("../event.zig").Event;
const NewWorkspace = @import("new_workspace.zig").NewWorkspace;
const Window = core.Window;

const WindowId = core.WindowId;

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

/// Xlib's own handler exits. A Window can close at any moment, so requests
/// about one may fail; whatever asked sees no reply.
fn ignoreError(_: ?*c.Display, ev: [*c]c.XErrorEvent) callconv(.c) c_int {
    if (ev.*.error_code != c.BadWindow) {
        std.log.err("X error {d} from request {d}", .{ ev.*.error_code, ev.*.request_code });
    }
    return 0;
}

pub const Desktop = struct {
    gpa: Allocator,
    dpy: *c.Display,
    screen: c_int,
    root: c.Window,
    atoms: Atoms,
    /// xfjmp's own window, which isn't one to switch to.
    popup: c.Window = c.None,
    /// When the user did what is now being handled. Window managers use it to
    /// tell which of two requests is newer.
    event_time: c.Time = c.CurrentTime,
    /// The Workspace last created, until it has surely settled.
    new_workspace: ?NewWorkspace = null,

    /// The locale must be set first, for typing in it to work.
    pub fn open(gpa: Allocator) !Desktop {
        if (c.XSupportsLocale() != 0) _ = c.XSetLocaleModifiers("");
        const dpy = c.XOpenDisplay(null) orelse return error.CannotOpenDisplay;
        _ = c.XSetErrorHandler(ignoreError);
        const screen = c.XDefaultScreen(dpy);
        const root = c.XRootWindow(dpy, screen);
        _ = c.XSelectInput(dpy, root, c.PropertyChangeMask);
        return .{ .gpa = gpa, .dpy = dpy, .screen = screen, .root = root, .atoms = .init(dpy) };
    }

    pub fn close(self: *Desktop) void {
        if (self.new_workspace) |*new| new.deinit(self.gpa);
        _ = c.XCloseDisplay(self.dpy);
    }

    /// Readable when there may be events.
    pub fn fd(self: *Desktop) c_int {
        return c.XConnectionNumber(self.dpy);
    }

    /// What a change to a property of the root window means, if anything.
    pub fn propertyChanged(self: *Desktop, atom: c.Atom) ?Event {
        const a = self.atoms;
        if (atom == a._NET_CURRENT_DESKTOP) return .workspace_switched;
        if (atom == a._NET_DESKTOP_NAMES or atom == a._NET_NUMBER_OF_DESKTOPS) {
            self.settleNewWorkspace(atom == a._NET_DESKTOP_NAMES);
            return .workspaces_changed;
        }
        if (atom == a._NET_ACTIVE_WINDOW) {
            const id = self.activeWindow();
            return if (id != 0) .{ .window_focused = id } else null;
        }
        if (atom == a._NET_CLIENT_LIST) return .windows_changed;
        return null;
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

    fn getProp(self: *Desktop, win: c.Window, prop: c.Atom, req_type: c.Atom) ?Prop {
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

    fn getCardinal(self: *Desktop, win: c.Window, prop: c.Atom) ?u32 {
        const p = self.getProp(win, prop, c.XA_CARDINAL) orelse return null;
        defer p.deinit();
        const l = p.longs();
        if (l.len == 0) return null;
        return @truncate(l[0]);
    }

    pub fn currentWorkspace(self: *Desktop) u32 {
        return self.getCardinal(self.root, self.atoms._NET_CURRENT_DESKTOP) orelse 0;
    }

    pub fn workspaceCount(self: *Desktop) u32 {
        // Any X client can set this, so don't allocate for whatever it says.
        return @min(self.getCardinal(self.root, self.atoms._NET_NUMBER_OF_DESKTOPS) orelse 1, max_workspaces);
    }

    /// The Window with the focus, or 0 if none has it.
    pub fn activeWindow(self: *Desktop) WindowId {
        const p = self.getProp(self.root, self.atoms._NET_ACTIVE_WINDOW, c.XA_WINDOW) orelse return 0;
        defer p.deinit();
        const l = p.longs();
        return if (l.len > 0 and l[0] != self.popup) @truncate(l[0]) else 0;
    }

    /// Workspace names, one per Workspace. Missing names become
    /// "Workspace N" (1-based), matching xfwm4. Caller frees with `freeNames`.
    pub fn workspaceNames(self: *Desktop, gpa: Allocator) ![][]const u8 {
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

    pub fn clientList(self: *Desktop, gpa: Allocator) ![]WindowId {
        const p = self.getProp(self.root, self.atoms._NET_CLIENT_LIST, c.XA_WINDOW) orelse return gpa.alloc(WindowId, 0);
        defer p.deinit();
        const ids = try gpa.alloc(WindowId, p.longs().len);
        for (p.longs(), ids) |long, *id| id.* = @truncate(long);
        return ids;
    }

    /// Windows a user can switch to, in client-list order.
    pub fn windows(self: *Desktop, arena: Allocator) ![]Window {
        var list: std.ArrayList(Window) = .empty;
        for (try self.clientList(arena)) |id| {
            if (id == self.popup or !self.isSwitchable(id)) continue;
            try list.append(arena, .{
                .id = id,
                .title = try self.windowTitle(arena, id),
                .app = try self.windowApp(arena, id),
                .workspace = self.getCardinal(id, self.atoms._NET_WM_DESKTOP) orelse Window.sticky,
            });
        }
        return list.items;
    }

    fn isSwitchable(self: *Desktop, id: WindowId) bool {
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

    fn windowTitle(self: *Desktop, arena: Allocator, id: WindowId) ![]const u8 {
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

    fn windowApp(self: *Desktop, arena: Allocator, id: WindowId) ![]const u8 {
        const p = self.getProp(id, c.XA_WM_CLASS, c.XA_STRING) orelse return "";
        defer p.deinit();
        // WM_CLASS is "instance\0Class\0"; use the instance, which is lower-case.
        var it = std.mem.splitScalar(u8, p.bytes(), 0);
        return arena.dupe(u8, it.next() orelse "");
    }

    pub fn windowExists(self: *Desktop, id: WindowId) bool {
        const ids = self.clientList(self.gpa) catch return true;
        defer self.gpa.free(ids);
        return std.mem.indexOfScalar(WindowId, ids, id) != null;
    }

    // ---- acting --------------------------------------------------------

    fn sendRootMessage(self: *Desktop, win: c.Window, msg_type: c.Atom, data: [5]c_long) void {
        var ev: c.XEvent = std.mem.zeroes(c.XEvent);
        ev.xclient.type = c.ClientMessage;
        ev.xclient.window = win;
        ev.xclient.message_type = msg_type;
        ev.xclient.format = 32;
        ev.xclient.data.l = data;
        _ = c.XSendEvent(self.dpy, self.root, c.False, c.SubstructureRedirectMask | c.SubstructureNotifyMask, &ev);
    }

    pub fn switchWorkspace(self: *Desktop, index: u32) void {
        self.sendRootMessage(self.root, self.atoms._NET_CURRENT_DESKTOP, .{ index, @intCast(self.event_time), 0, 0, 0 });
        _ = c.XFlush(self.dpy);
    }

    /// Activates a Window (raising, focusing and un-minimizing it). The
    /// source indication 2 tells the window manager this is a pager-like
    /// request from the user, so focus-stealing prevention doesn't block it.
    pub fn activateWindow(self: *Desktop, id: WindowId) void {
        self.sendRootMessage(id, self.atoms._NET_ACTIVE_WINDOW, .{ 2, @intCast(self.event_time), 0, 0, 0 });
        _ = c.XFlush(self.dpy);
    }

    /// Whether xfwm4 is the window manager. Asked each time, as it can change.
    pub fn isXfwm4(self: *Desktop) bool {
        const check = self.getProp(self.root, self.atoms._NET_SUPPORTING_WM_CHECK, c.XA_WINDOW) orelse return false;
        defer check.deinit();
        const ids = check.longs();
        if (ids.len == 0) return false;
        const name = self.getProp(ids[0], self.atoms._NET_WM_NAME, self.atoms.UTF8_STRING) orelse return false;
        defer name.deinit();
        return std.mem.eql(u8, name.bytes(), "Xfwm4");
    }

    /// Asks for one more Workspace, and switches to it once it exists. The
    /// window manager may take a while, or ignore this.
    pub fn createWorkspace(self: *Desktop, name: []const u8) !void {
        if (self.new_workspace) |*old| old.deinit(self.gpa);
        self.new_workspace = null;
        self.new_workspace = try NewWorkspace.request(self, name);
    }

    fn settleNewWorkspace(self: *Desktop, names_changed: bool) void {
        const new = if (self.new_workspace) |*n| n else return;
        if (new.settle(self, names_changed)) return;
        new.deinit(self.gpa);
        self.new_workspace = null;
    }

    pub fn requestWorkspaceCount(self: *Desktop, count: u32) void {
        self.sendRootMessage(self.root, self.atoms._NET_NUMBER_OF_DESKTOPS, .{ count, 0, 0, 0, 0 });
        _ = c.XFlush(self.dpy);
    }

    /// Sets the Workspaces' names, given with a zero byte after each.
    pub fn setWorkspaceNames(self: *Desktop, names: []const u8) void {
        _ = c.XChangeProperty(self.dpy, self.root, self.atoms._NET_DESKTOP_NAMES, self.atoms.UTF8_STRING, 8, c.PropModeReplace, names.ptr, @intCast(names.len));
        _ = c.XFlush(self.dpy);
    }
};

pub fn freeNames(gpa: Allocator, names: []const []const u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}
