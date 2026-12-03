//! Watches the folders that hold `.desktop` files, using inotify.

const std = @import("std");
const c = @import("c");

pub const Watcher = struct {
    /// Readable when something changed; -1 if inotify isn't available.
    fd: c_int,

    pub fn open() Watcher {
        return .{ .fd = c.inotify_init1(c.IN_NONBLOCK | c.IN_CLOEXEC) };
    }

    pub fn close(self: *Watcher) void {
        if (self.fd >= 0) _ = c.close(self.fd);
    }

    /// Watches one folder, not its subfolders. Adding it again is harmless,
    /// and the kernel forgets it when it's deleted.
    pub fn add(self: Watcher, dir: [:0]const u8) void {
        if (self.fd < 0) return;
        _ = c.inotify_add_watch(self.fd, dir, c.IN_CREATE | c.IN_DELETE | c.IN_MOVED_FROM | c.IN_MOVED_TO |
            c.IN_CLOSE_WRITE | c.IN_DELETE_SELF | c.IN_MOVE_SELF | c.IN_ONLYDIR);
    }

    /// Reads all pending events; true if any could change the Applications.
    pub fn drain(self: Watcher) bool {
        var relevant = false;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = c.read(self.fd, &buf, buf.len);
            if (n <= 0) return relevant;
            var rest: []const u8 = buf[0..@intCast(n)];
            // struct inotify_event: wd, mask, cookie, len, then the name.
            while (rest.len >= 16) {
                const mask = std.mem.readInt(u32, rest[4..8], .native);
                const len = std.mem.readInt(u32, rest[12..16], .native);
                const name = std.mem.sliceTo(rest[16..][0..len], 0);
                if (matters(mask, name)) relevant = true;
                rest = rest[16 + len ..];
            }
        }
    }

    /// Package managers also rewrite caches here; those don't matter.
    fn matters(mask: u32, name: []const u8) bool {
        if (mask & c.IN_IGNORED != 0) return false;
        if (mask & c.IN_Q_OVERFLOW != 0) return true;
        if (name.len == 0) return true; // the folder itself
        if (name[0] == '.') return false;
        return mask & c.IN_ISDIR != 0 or std.mem.endsWith(u8, name, ".desktop");
    }
};
