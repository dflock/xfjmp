//! Window History: Windows ordered by when they last had focus, most
//! recent first. Held in memory only.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// An X window id.
pub const WindowId = u32;

pub const WindowHistory = struct {
    gpa: Allocator,
    ids: std.ArrayList(WindowId) = .empty,

    pub fn init(gpa: Allocator) WindowHistory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *WindowHistory) void {
        self.ids.deinit(self.gpa);
    }

    /// Records that `id` gained focus, moving it to the front.
    pub fn focus(self: *WindowHistory, id: WindowId) Allocator.Error!void {
        if (std.mem.indexOfScalar(WindowId, self.ids.items, id)) |pos| {
            _ = self.ids.orderedRemove(pos);
            self.ids.insertAssumeCapacity(0, id);
        } else {
            try self.ids.insert(self.gpa, 0, id);
        }
    }

    /// Drops ids that are not in `live`, the current client list.
    pub fn retain(self: *WindowHistory, live: []const WindowId) void {
        var write: usize = 0;
        for (self.ids.items) |id| {
            if (std.mem.indexOfScalar(WindowId, live, id) != null) {
                self.ids.items[write] = id;
                write += 1;
            }
        }
        self.ids.shrinkRetainingCapacity(write);
    }

    /// Orders `windows` in place: Windows in history come first, most
    /// recently focused first; the rest keep their relative order after them.
    pub fn sort(self: *const WindowHistory, windows: []WindowId) void {
        std.sort.insertion(WindowId, windows, self, struct {
            fn lessThan(h: *const WindowHistory, a: WindowId, b: WindowId) bool {
                return h.rankOf(a) < h.rankOf(b);
            }
        }.lessThan);
    }

    pub fn rankOf(self: *const WindowHistory, id: WindowId) usize {
        return std.mem.indexOfScalar(WindowId, self.ids.items, id) orelse self.ids.items.len;
    }
};

const testing = std.testing;

test "focus moves a Window to the front" {
    var h: WindowHistory = .init(testing.allocator);
    defer h.deinit();
    try h.focus(10);
    try h.focus(20);
    try h.focus(30);
    try h.focus(20);
    try testing.expectEqualSlices(WindowId, &.{ 20, 30, 10 }, h.ids.items);
}

test "retain drops closed Windows" {
    var h: WindowHistory = .init(testing.allocator);
    defer h.deinit();
    try h.focus(10);
    try h.focus(20);
    try h.focus(30);
    h.retain(&.{ 10, 30, 99 });
    try testing.expectEqualSlices(WindowId, &.{ 30, 10 }, h.ids.items);
}

test "sort puts focused Windows first, others keep stacking order" {
    var h: WindowHistory = .init(testing.allocator);
    defer h.deinit();
    try h.focus(3);
    try h.focus(1);
    var windows = [_]WindowId{ 1, 2, 3, 4, 5 };
    h.sort(&windows);
    try testing.expectEqualSlices(WindowId, &.{ 1, 3, 2, 4, 5 }, &windows);
}
