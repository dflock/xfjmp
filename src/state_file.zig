//! Saving Workspace History to `$XDG_STATE_HOME/xfjmp/workspace-history`.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;

pub const StateFile = struct {
    dir: [:0]u8,
    path: [:0]u8,
    tmp_path: [:0]u8,

    pub fn init(gpa: Allocator) !StateFile {
        const dir = if (c.getenv("XDG_STATE_HOME")) |s| blk: {
            const base = std.mem.span(s);
            if (base.len > 0) break :blk try std.fmt.allocPrintSentinel(gpa, "{s}/xfjmp", .{base}, 0);
            break :blk try homeStateDir(gpa);
        } else try homeStateDir(gpa);
        errdefer gpa.free(dir);
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/workspace-history", .{dir}, 0);
        errdefer gpa.free(path);
        const tmp_path = try std.fmt.allocPrintSentinel(gpa, "{s}/workspace-history.tmp", .{dir}, 0);
        return .{ .dir = dir, .path = path, .tmp_path = tmp_path };
    }

    fn homeStateDir(gpa: Allocator) ![:0]u8 {
        const home = std.mem.span(c.getenv("HOME") orelse return error.NoHome);
        return std.fmt.allocPrintSentinel(gpa, "{s}/.local/state/xfjmp", .{home}, 0);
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

    /// Replaces the file atomically: write a temp file, then rename it over.
    pub fn write(self: *const StateFile, bytes: []const u8) !void {
        try mkdirP(self.dir);
        const fd = c.open(self.tmp_path, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o644));
        if (fd < 0) return error.OpenFailed;
        var off: usize = 0;
        while (off < bytes.len) {
            const n = c.write(fd, bytes[off..].ptr, bytes.len - off);
            if (n <= 0) {
                _ = c.close(fd);
                return error.WriteFailed;
            }
            off += @intCast(n);
        }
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
