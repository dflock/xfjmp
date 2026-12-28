//! xfjmp: a fast Workspace and Window switcher for Xfce and other X11 desktops.
//!
//!   xfjmp daemon       run the resident daemon
//!   xfjmp [jump]       open Jump Mode (the default)
//!   xfjmp windows      open Window Mode
//!   xfjmp workspaces   open Workspace Mode
//!   xfjmp launch       open Launch Mode
//!   xfjmp toggle       switch to the Previous Workspace

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const ipc = @import("ipc.zig");
const sys = @import("sys.zig");
const Daemon = @import("daemon.zig").Daemon;

const usage =
    \\usage: xfjmp daemon
    \\       xfjmp [jump]
    \\       xfjmp windows
    \\       xfjmp workspaces
    \\       xfjmp launch
    \\       xfjmp toggle
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return sendToDaemon(.jump);

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "daemon")) {
        // Release builds would otherwise get Zig's checking allocator, which
        // is slower to open Modes with.
        return Daemon.run(if (builtin.mode == .debug) init.gpa else std.heap.c_allocator);
    }
    if (std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }

    const command = std.meta.stringToEnum(ipc.Command, cmd) orelse return fail(usage);
    if (args.len > 2) return fail(usage);
    try sendToDaemon(command);
}

fn fail(msg: []const u8) error{InvalidArguments} {
    std.debug.print("{s}", .{msg});
    return error.InvalidArguments;
}

/// Sends a request, starting the daemon first if it isn't running.
fn sendToDaemon(command: ipc.Command) !void {
    const path = try ipc.socketPath();
    const fd = ipc.connect(path.slice()) catch blk: {
        try spawnDaemon();
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (ipc.connect(path.slice())) |fd| break :blk fd else |_| {}
            sys.sleepMs(10);
        }
        return error.DaemonDidNotStart;
    };
    defer _ = c.close(fd);
    try ipc.send(fd, command);
}

fn spawnDaemon() !void {
    // The daemon must outlive the client.
    if (try sys.forkDetached() == .parent) return;
    sys.detachFds(&.{ 0, 1 });
    // Exec the resolved path, not /proc/self/exe, so the process is named xfjmp.
    var exe_buf: [4096:0]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
    const exe: [*:0]const u8 = if (n > 0) blk: {
        exe_buf[@intCast(n)] = 0;
        break :blk &exe_buf;
    } else "/proc/self/exe";
    const argv = [_:null]?[*:0]const u8{ "xfjmp", "daemon" };
    _ = c.execv(exe, @ptrCast(&argv));
    c._exit(127);
}

test {
    _ = @import("apps.zig");
    _ = @import("ipc.zig");
    _ = @import("mode.zig");
    _ = @import("state_file.zig");
    _ = @import("sys.zig");
    _ = @import("ui.zig");
}
