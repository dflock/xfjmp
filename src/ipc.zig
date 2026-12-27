//! The Unix socket between the client and the daemon. A client sends one
//! line, `<command>\n`, then closes the connection.

const std = @import("std");
const c = @import("c");
const sys = @import("sys.zig");

pub const Command = enum { jump, windows, workspaces, launch, toggle };

fn parse(line: []const u8) ?Command {
    return std.meta.stringToEnum(Command, std.mem.trimEnd(u8, line, "\r\n"));
}

pub const Path = struct {
    buf: [108]u8 = undefined,
    len: usize = 0,

    pub fn slice(p: *const Path) [:0]const u8 {
        return p.buf[0..p.len :0];
    }
};

/// `$XDG_RUNTIME_DIR/xfjmp.sock`, or `/tmp/xfjmp-<uid>.sock` without it.
pub fn socketPath() !Path {
    var p: Path = .{};
    const s = if (sys.env("XDG_RUNTIME_DIR")) |dir|
        std.fmt.bufPrintSentinel(&p.buf, "{s}/xfjmp.sock", .{dir}, 0)
    else
        std.fmt.bufPrintSentinel(&p.buf, "/tmp/xfjmp-{d}.sock", .{c.getuid()}, 0);
    p.len = (s catch return error.SocketPathTooLong).len;
    return p;
}

fn address(path: [:0]const u8) c.struct_sockaddr_un {
    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..path.len], path);
    return addr;
}

fn newSocket() !c_int {
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    return fd;
}

pub fn connect(path: [:0]const u8) !c_int {
    const fd = try newSocket();
    var addr = address(path);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) {
        _ = c.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

pub const ListenResult = union(enum) {
    listening: c_int,
    /// Another daemon is already serving this socket.
    already_running,
};

/// Binds the daemon socket, replacing a stale one left by a dead daemon.
pub fn listen(path: [:0]const u8) !ListenResult {
    const fd = try newSocket();
    errdefer _ = c.close(fd);
    var addr = address(path);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) {
        if (c.__errno_location().* != c.EADDRINUSE) return error.BindFailed;
        if (connect(path)) |other| {
            _ = c.close(other);
            _ = c.close(fd);
            return .already_running;
        } else |_| {}
        _ = c.unlink(path);
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) return error.BindFailed;
    }
    if (c.listen(fd, 8) != 0) return error.ListenFailed;
    return .{ .listening = fd };
}

pub fn send(fd: c_int, command: Command) !void {
    var buf: [32]u8 = undefined;
    try sys.writeAll(fd, try std.fmt.bufPrint(&buf, "{t}\n", .{command}));
}

/// Reads one request line from an accepted connection into `buf`.
pub fn receive(fd: c_int, buf: []u8) ?Command {
    var len: usize = 0;
    while (len < buf.len) {
        var pfd = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(&pfd, 1, 200) <= 0) break;
        const n = c.read(fd, buf[len..].ptr, buf.len - len);
        if (n <= 0) break;
        len += @intCast(n);
        if (std.mem.indexOfScalar(u8, buf[0..len], '\n') != null) break;
    }
    return parse(buf[0..len]);
}

test "parse requests" {
    try std.testing.expectEqual(Command.windows, parse("windows\n").?);
    try std.testing.expectEqual(Command.toggle, parse("toggle").?);
    try std.testing.expect(parse("bogus\n") == null);
}
