//! Saving histories under `$XDG_STATE_HOME/xfjmp/`.

const std = @import("std");
const c = @import("c");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;

pub const StateFile = struct {
    dir: [:0]u8,
    path: [:0]u8,
    tmp_path: [:0]u8,

    pub fn init(gpa: Allocator, name: []const u8) !StateFile {
        const dir = if (sys.env("XDG_STATE_HOME")) |base|
            try std.fmt.allocPrintSentinel(gpa, "{s}/xfjmp", .{base}, 0)
        else
            try std.fmt.allocPrintSentinel(gpa, "{s}/.local/state/xfjmp", .{sys.env("HOME") orelse return error.NoHome}, 0);
        errdefer gpa.free(dir);
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, name }, 0);
        errdefer gpa.free(path);
        const tmp_path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}.tmp", .{ dir, name }, 0);
        return .{ .dir = dir, .path = path, .tmp_path = tmp_path };
    }

    pub fn deinit(self: *StateFile, gpa: Allocator) void {
        gpa.free(self.dir);
        gpa.free(self.path);
        gpa.free(self.tmp_path);
    }

    /// Reads the whole file, or returns an empty slice if it doesn't exist.
    pub fn read(self: *const StateFile, gpa: Allocator) ![]u8 {
        const fd = c.open(self.path, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return gpa.alloc(u8, 0);
        defer _ = c.close(fd);
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(gpa);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = c.read(fd, &buf, buf.len);
            if (n <= 0) break;
            try list.appendSlice(gpa, buf[0..@intCast(n)]);
        }
        return list.toOwnedSlice(gpa);
    }

    /// Saves a history, which must have a `serialize`.
    pub fn save(self: *const StateFile, gpa: Allocator, history: anytype) !void {
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try history.serialize(&w.writer);
        try self.write(w.written());
    }

    /// Replaces the file atomically: write a temp file, then rename it over.
    fn write(self: *const StateFile, bytes: []const u8) !void {
        try mkdirP(self.dir);
        const fd = c.open(self.tmp_path, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o644));
        if (fd < 0) return error.OpenFailed;
        sys.writeAll(fd, bytes) catch |err| {
            _ = c.close(fd);
            return err;
        };
        if (c.close(fd) != 0) return error.WriteFailed;
        if (c.rename(self.tmp_path, self.path) != 0) return error.RenameFailed;
    }
};

fn mkdirP(path: [:0]const u8) !void {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return error.PathTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or buf[i] == '/') {
            const saved = buf[i];
            buf[i] = 0;
            if (c.mkdir(@ptrCast(&buf), 0o755) != 0 and c.__errno_location().* != c.EEXIST) return error.MkdirFailed;
            buf[i] = saved;
        }
    }
}
