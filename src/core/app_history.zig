//! Application History: the desktop file IDs the user has Launched, most
//! recent first.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Older entries are forgotten.
const max_entries = 100;

pub const AppHistory = struct {
    gpa: Allocator,
    ids: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator) AppHistory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *AppHistory) void {
        for (self.ids.items) |id| self.gpa.free(id);
        self.ids.deinit(self.gpa);
    }

    /// Records that `id` was Launched, moving it to the front.
    pub fn launched(self: *AppHistory, id: []const u8) Allocator.Error!void {
        if (self.find(id)) |pos| {
            const existing = self.ids.orderedRemove(pos);
            self.ids.insertAssumeCapacity(0, existing);
            return;
        }
        const owned = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(owned);
        try self.ids.insert(self.gpa, 0, owned);
        if (self.ids.items.len > max_entries) self.gpa.free(self.ids.pop().?);
    }

    /// Indices into `ids`: Launched ones first, most recent first, then the
    /// rest in the order given. Uninstalled Applications stay in the
    /// history, in case they come back.
    pub fn order(self: *const AppHistory, gpa: Allocator, ids: []const []const u8) Allocator.Error![]usize {
        const out = try gpa.alloc(usize, ids.len);
        errdefer gpa.free(out);
        const taken = try gpa.alloc(bool, ids.len);
        defer gpa.free(taken);
        @memset(taken, false);
        var n: usize = 0;
        for (self.ids.items) |recent| {
            for (ids, 0..) |id, i| {
                if (!std.mem.eql(u8, id, recent)) continue;
                out[n] = i;
                n += 1;
                taken[i] = true;
                break;
            }
        }
        for (taken, 0..) |t, i| {
            if (t) continue;
            out[n] = i;
            n += 1;
        }
        return out;
    }

    /// One ID per line, most recent first.
    pub fn serialize(self: *const AppHistory, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.ids.items) |id| {
            // A name with a line break couldn't be read back.
            if (std.mem.indexOfScalar(u8, id, '\n') != null) continue;
            try w.print("{s}\n", .{id});
        }
    }

    /// Replaces the history with a serialized one.
    pub fn load(self: *AppHistory, bytes: []const u8) Allocator.Error!void {
        for (self.ids.items) |id| self.gpa.free(id);
        self.ids.clearRetainingCapacity();
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (self.ids.items.len == max_entries) break;
            if (self.find(line) != null) continue;
            const owned = try self.gpa.dupe(u8, line);
            errdefer self.gpa.free(owned);
            try self.ids.append(self.gpa, owned);
        }
    }

    fn find(self: *const AppHistory, id: []const u8) ?usize {
        for (self.ids.items, 0..) |x, i| {
            if (std.mem.eql(u8, x, id)) return i;
        }
        return null;
    }
};

const testing = std.testing;

fn expectOrder(h: *const AppHistory, ids: []const []const u8, expected: []const usize) !void {
    const got = try h.order(testing.allocator, ids);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(usize, expected, got);
}

test "Launched Applications come first, most recent first" {
    var h: AppHistory = .init(testing.allocator);
    defer h.deinit();
    const ids = [_][]const u8{ "a", "b", "c", "d" };
    try expectOrder(&h, &ids, &.{ 0, 1, 2, 3 });
    try h.launched("c");
    try h.launched("uninstalled");
    try h.launched("b");
    try expectOrder(&h, &ids, &.{ 1, 2, 0, 3 });
    try h.launched("c");
    try expectOrder(&h, &ids, &.{ 2, 1, 0, 3 });
    try expectOrder(&h, &.{}, &.{});
}

test "survives a save and load" {
    var h: AppHistory = .init(testing.allocator);
    defer h.deinit();
    for ([_][]const u8{ "a", "bad\nid", "b" }) |id| try h.launched(id);
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try h.serialize(&w.writer);
    try testing.expectEqualStrings("b\na\n", w.written());
    try h.load("b\na\nb\n\n");
    try testing.expectEqual(2, h.ids.items.len);
    try expectOrder(&h, &.{ "a", "b" }, &.{ 1, 0 });
}

test "old entries are forgotten" {
    var h: AppHistory = .init(testing.allocator);
    defer h.deinit();
    var buf: [16]u8 = undefined;
    for (0..max_entries + 5) |i| try h.launched(try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try testing.expectEqual(max_entries, h.ids.items.len);
    try testing.expectEqualStrings("104", h.ids.items[0]);
    try testing.expectEqualStrings("5", h.ids.items[max_entries - 1]);
}

test "running out of memory leaves a history that can be used and freed" {
    const S = struct {
        fn exercise(gpa: Allocator) !void {
            var h: AppHistory = .init(gpa);
            defer h.deinit();
            try h.load("a\nb\nc\n");
            try h.launched("d");
            try h.launched("a");
            gpa.free(try h.order(gpa, &.{ "c", "x", "a" }));
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.exercise, .{});
}

test "fuzz: any saved file loads, and order is a permutation" {
    const S = struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var h: AppHistory = .init(testing.allocator);
            defer h.deinit();
            try h.load(bytes);
            try testing.expect(h.ids.items.len <= max_entries);
            const ids = [_][]const u8{ "a", "b", "", "a", "c" };
            const got = try h.order(testing.allocator, &ids);
            defer testing.allocator.free(got);
            var seen: [ids.len]bool = @splat(false);
            for (got) |i| {
                try testing.expect(!seen[i]);
                seen[i] = true;
            }
        }
    };
    // The file, after its length.
    try testing.fuzz({}, S.one, .{ .corpus = &.{"\x07\x00\x00\x00" ++
        "a\nc\n\na\n"} });
}
