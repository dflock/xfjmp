//! A Workspace being created. X window managers only take a new number of
//! Workspaces and, separately, a new list of names. xfwm4 keeps both in
//! xfconf, so it is asked through that, and others through EWMH.
//!
//! The Workspace can take a while to appear, or never do so. Its name can
//! also be overwritten: xfsettingsd answers a new Workspace by naming it
//! "Workspace N", which may come after its real name.

const std = @import("std");
const sys = @import("../sys.zig");
const desktop_mod = @import("desktop.zig");
const Desktop = desktop_mod.Desktop;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.xfjmp);

/// How long to wait for it to appear and keep its name.
const window_ms = 2000;

pub const NewWorkspace = struct {
    index: u32,
    /// Owned.
    name: []u8,
    via: enum { xfconf, ewmh },
    until: i64,
    switched: bool = false,
    /// So as not to fight a window manager that insists on its own names.
    namings_left: u8 = 5,

    pub fn request(desktop: *Desktop, name: []const u8) !NewWorkspace {
        const gpa = desktop.gpa;
        const index = desktop.workspaceCount();
        var self: NewWorkspace = .{
            .index = index,
            .name = try gpa.dupe(u8, name),
            .via = if (desktop.isXfwm4()) .xfconf else .ewmh,
            .until = 0,
        };
        errdefer self.deinit(gpa);
        switch (self.via) {
            .xfconf => {
                var buf: [16]u8 = undefined;
                const count = try std.fmt.bufPrint(&buf, "{d}", .{index + 1});
                try sys.run(gpa, &.{ "xfconf-query", "-c", "xfwm4", "-p", "/general/workspace_count", "-s", count });
                self.giveName(desktop);
            },
            .ewmh => desktop.requestWorkspaceCount(index + 1),
        }
        // From now, as xfconf-query can be slow.
        self.until = sys.nowMs() + window_ms;
        return self;
    }

    pub fn deinit(self: *NewWorkspace, gpa: Allocator) void {
        gpa.free(self.name);
    }

    /// Call when the Workspaces changed. Switches to the new one once it
    /// exists, and names it. False once there is nothing more to wait for.
    pub fn settle(self: *NewWorkspace, desktop: *Desktop, names_changed: bool) bool {
        if (sys.nowMs() > self.until) {
            if (!self.switched) log.warn("the new Workspace \"{s}\" never appeared", .{self.name});
            return false;
        }
        if (self.index >= desktop.workspaceCount()) return true;
        if (!self.switched) {
            self.switched = true;
            desktop.switchWorkspace(self.index);
        }
        // xfconf was given the name already, which will change the names.
        if (self.via == .xfconf and !names_changed) return true;
        if (self.namings_left == 0 or self.hasName(desktop)) return true;
        self.namings_left -= 1;
        self.giveName(desktop);
        return true;
    }

    /// Also true if that can't be told.
    fn hasName(self: *const NewWorkspace, desktop: *Desktop) bool {
        const names = desktop.workspaceNames(desktop.gpa) catch return true;
        defer desktop_mod.freeNames(desktop.gpa, names);
        return self.index >= names.len or std.mem.eql(u8, names[self.index], self.name);
    }

    fn giveName(self: *const NewWorkspace, desktop: *Desktop) void {
        self.tryGiveName(desktop) catch |err| log.err("naming a new Workspace: {t}", .{err});
    }

    /// Every name has to be given, even to change one.
    fn tryGiveName(self: *const NewWorkspace, desktop: *Desktop) !void {
        var arena_state: std.heap.ArenaAllocator = .init(desktop.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const old = try desktop.workspaceNames(arena);
        const names = try arena.alloc([]const u8, @max(old.len, self.index + 1));
        for (names, 0..) |*name, i| name.* = if (i == self.index) self.name else old[i];
        switch (self.via) {
            .xfconf => {
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.appendSlice(arena, &.{ "xfconf-query", "-c", "xfwm4", "-p", "/general/workspace_names" });
                for (names) |name| try argv.appendSlice(arena, &.{ "-s", name });
                try sys.run(arena, argv.items);
            },
            .ewmh => {
                var value: std.ArrayList(u8) = .empty;
                for (names) |name| {
                    try value.appendSlice(arena, name);
                    try value.append(arena, 0);
                }
                desktop.setWorkspaceNames(value.items);
            },
        }
    }
};
