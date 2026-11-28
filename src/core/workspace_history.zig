//! Workspace History: the Workspaces the user has visited, most recent first.
//!
//! Each entry remembers both the Workspace's position and its name, so the
//! history can follow Workspace Swaps and Workspace Renames, and can be
//! reconciled with the live Workspaces after being loaded from disk.
//!
//! One rule resolves an entry against a list of Workspace names:
//!   1. If its name still exists, take the nearest position with that name.
//!   2. Otherwise, if its position still exists, keep it (a Rename).
//!   3. Otherwise, drop it.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    index: u32,
    /// Owned by the history's allocator.
    name: []u8,
};

pub const WorkspaceHistory = struct {
    gpa: Allocator,
    /// Most recent first. No two entries share an index.
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(gpa: Allocator) WorkspaceHistory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *WorkspaceHistory) void {
        for (self.entries.items) |e| self.gpa.free(e.name);
        self.entries.deinit(self.gpa);
    }

    /// Records a visit to the Workspace at `index`, moving it to the front.
    pub fn visit(self: *WorkspaceHistory, index: u32, names: []const []const u8) Allocator.Error!void {
        const name: []const u8 = if (index < names.len) names[index] else "";
        if (self.find(index)) |pos| {
            var e = self.entries.orderedRemove(pos);
            if (!std.mem.eql(u8, e.name, name)) {
                const new_name = try self.gpa.dupe(u8, name);
                self.gpa.free(e.name);
                e.name = new_name;
            }
            self.entries.insertAssumeCapacity(0, e);
        } else {
            const owned = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(owned);
            try self.entries.insert(self.gpa, 0, .{ .index = index, .name = owned });
        }
    }

    /// The Workspace visited immediately before the current one, if any.
    pub fn previous(self: *const WorkspaceHistory) ?u32 {
        if (self.entries.items.len < 2) return null;
        return self.entries.items[1].index;
    }

    /// Indices in most-recent-first order.
    pub fn indices(self: *const WorkspaceHistory, out: []u32) []u32 {
        const n = @min(out.len, self.entries.items.len);
        for (self.entries.items[0..n], out[0..n]) |e, *o| o.* = e.index;
        return out[0..n];
    }

    /// Re-resolves every entry against a new list of Workspace names, after
    /// a Swap, Rename, addition or removal. Entries that can't be resolved
    /// are dropped; if two resolve to the same position, the more recent wins.
    pub fn namesChanged(self: *WorkspaceHistory, names: []const []const u8) Allocator.Error!void {
        var write: usize = 0;
        for (self.entries.items) |e| {
            const resolved = resolve(e, names) orelse {
                self.gpa.free(e.name);
                continue;
            };
            var taken = false;
            for (self.entries.items[0..write]) |kept| {
                if (kept.index == resolved) taken = true;
            }
            if (taken) {
                self.gpa.free(e.name);
                continue;
            }
            var updated = e;
            updated.index = resolved;
            if (!std.mem.eql(u8, e.name, names[resolved])) {
                const new_name = self.gpa.dupe(u8, names[resolved]) catch |err| {
                    // Keep the stale name; it is still a valid entry.
                    self.entries.items[write] = updated;
                    write += 1;
                    return err;
                };
                self.gpa.free(e.name);
                updated.name = new_name;
            }
            self.entries.items[write] = updated;
            write += 1;
        }
        self.entries.shrinkRetainingCapacity(write);
    }

    /// Writes the history as one `index<TAB>name` line per entry, most
    /// recent first. Indices are 0-based, as in EWMH.
    pub fn serialize(self: *const WorkspaceHistory, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.entries.items) |e| {
            try w.print("{d}\t{s}\n", .{ e.index, e.name });
        }
    }

    /// Replaces the history with entries parsed from `bytes`, reconciled
    /// against the live Workspace names. Malformed lines are skipped.
    pub fn load(self: *WorkspaceHistory, bytes: []const u8, names: []const []const u8) Allocator.Error!void {
        for (self.entries.items) |e| self.gpa.free(e.name);
        self.entries.clearRetainingCapacity();

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            const index = std.fmt.parseInt(u32, line[0..tab], 10) catch continue;
            const name = line[tab + 1 ..];
            const owned = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(owned);
            try self.entries.append(self.gpa, .{ .index = index, .name = owned });
        }
        try self.namesChanged(names);
    }

    fn find(self: *const WorkspaceHistory, index: u32) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (e.index == index) return i;
        }
        return null;
    }
};

fn resolve(e: Entry, names: []const []const u8) ?u32 {
    var best: ?u32 = null;
    var best_dist: u32 = std.math.maxInt(u32);
    for (names, 0..) |name, i| {
        if (!std.mem.eql(u8, name, e.name)) continue;
        const idx: u32 = @intCast(i);
        const dist = if (idx > e.index) idx - e.index else e.index - idx;
        if (dist < best_dist) {
            best = idx;
            best_dist = dist;
        }
    }
    if (best) |b| return b;
    if (e.index < names.len) return e.index;
    return null;
}

const testing = std.testing;

fn expectIndices(h: *const WorkspaceHistory, expected: []const u32) !void {
    var buf: [32]u32 = undefined;
    try testing.expectEqualSlices(u32, expected, h.indices(&buf));
}

const names_abcd = [_][]const u8{ "Email", "Books", "Music", "Code" };

test "visit moves a Workspace to the front" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    try h.visit(0, &names_abcd);
    try h.visit(2, &names_abcd);
    try h.visit(1, &names_abcd);
    try h.visit(2, &names_abcd);
    try expectIndices(&h, &.{ 2, 1, 0 });
}

test "previous is the second entry" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    try testing.expectEqual(@as(?u32, null), h.previous());
    try h.visit(3, &names_abcd);
    try testing.expectEqual(@as(?u32, null), h.previous());
    try h.visit(1, &names_abcd);
    try testing.expectEqual(@as(?u32, 3), h.previous());
}

test "a Workspace Swap moves history entries with their Workspaces" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    try h.visit(0, &names_abcd);
    try h.visit(1, &names_abcd); // Books, current
    // Swap Books (1) and Music (2).
    try h.namesChanged(&.{ "Email", "Music", "Books", "Code" });
    try expectIndices(&h, &.{ 2, 0 });
    try testing.expectEqual(@as(?u32, 0), h.previous());
}

test "a Workspace Rename keeps the position" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    try h.visit(0, &names_abcd);
    try h.visit(2, &names_abcd);
    try h.namesChanged(&.{ "Email", "Books", "Albums", "Code" });
    try expectIndices(&h, &.{ 2, 0 });
    try testing.expectEqualStrings("Albums", h.entries.items[0].name);
}

test "a removed Workspace is dropped, so previous falls through" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    try h.visit(1, &names_abcd);
    try h.visit(3, &names_abcd);
    try h.visit(0, &names_abcd);
    try h.namesChanged(&.{ "Email", "Books", "Music" }); // Code removed
    try expectIndices(&h, &.{ 0, 1 });
    try testing.expectEqual(@as(?u32, 1), h.previous());
}

test "an added Workspace leaves history alone" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    try h.visit(1, &names_abcd);
    try h.visit(2, &names_abcd);
    try h.namesChanged(&.{ "Email", "Books", "Music", "Code", "New" });
    try expectIndices(&h, &.{ 2, 1 });
}

test "duplicate names resolve to the nearest position" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    const names = [_][]const u8{ "Scratch", "Email", "Scratch", "Books", "Scratch" };
    try h.visit(4, &names);
    try h.visit(0, &names);
    try h.namesChanged(&names);
    try expectIndices(&h, &.{ 0, 4 });
}

test "two entries resolving to one position keep the more recent" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    try h.visit(0, &names_abcd);
    try h.visit(1, &names_abcd);
    // (1, Books) resolves by name to 0; (0, Email) has no name match and
    // falls back to its position, 0, which is already taken.
    try h.namesChanged(&.{ "Books", "Music", "Code" });
    try expectIndices(&h, &.{0});
    try testing.expectEqualStrings("Books", h.entries.items[0].name);
}

test "serialize then load round-trips" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    try h.visit(0, &names_abcd);
    try h.visit(3, &names_abcd);
    try h.visit(1, &names_abcd);

    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.serialize(&w);
    try testing.expectEqualStrings("1\tBooks\n3\tCode\n0\tEmail\n", w.buffered());

    var h2: WorkspaceHistory = .init(testing.allocator);
    defer h2.deinit();
    try h2.load(w.buffered(), &names_abcd);
    try expectIndices(&h2, &.{ 1, 3, 0 });
}

test "load reconciles by name, then index, then drops" {
    var h: WorkspaceHistory = .init(testing.allocator);
    defer h.deinit();
    const saved = "1\tBooks\n2\tPendown\n9\tGone\nnot a line\n3\tCode\n";
    // Books moved to 3, Pendown renamed to Writing at 2, Code moved to 1.
    const live = [_][]const u8{ "Email", "Code", "Writing", "Books" };
    try h.load(saved, &live);
    try expectIndices(&h, &.{ 3, 2, 1 });
}
