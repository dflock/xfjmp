//! xfjmp: a fast Workspace and Window switcher for Xfce.
//!
//!   xfjmp daemon                  run the resident daemon
//!   xfjmp [jump] [--key COMBO]    open Jump Mode (the default)
//!   xfjmp windows [--key COMBO]   open Window Mode
//!   xfjmp workspaces [--key COMBO] open Workspace Mode
//!   xfjmp toggle                  switch to the Previous Workspace
//!
//! COMBO is the hotkey bound to the command (e.g. Super+space); pressing it
//! again while the Mode is open moves the Selection down.

const std = @import("std");
const c = @import("c");
const ipc = @import("ipc.zig");
const Daemon = @import("daemon.zig").Daemon;

const usage =
    \\usage: xfjmp daemon
    \\       xfjmp [jump] [--key COMBO]
    \\       xfjmp windows [--key COMBO]
    \\       xfjmp workspaces [--key COMBO]
    \\       xfjmp toggle
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return sendToDaemon(.{ .command = .jump });

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "daemon")) return Daemon.run(init.gpa);
    if (std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }

    // A leading flag means the default command, Jump.
    const implicit = std.mem.startsWith(u8, cmd, "--");
    const command = if (implicit) .jump else std.meta.stringToEnum(ipc.Command, cmd) orelse return fail(usage);
    var key: []const u8 = "";
    var i: usize = if (implicit) 1 else 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--key") and i + 1 < args.len) {
            i += 1;
            key = args[i];
        } else return fail(usage);
    }
    try sendToDaemon(.{ .command = command, .key = key });
}

fn fail(msg: []const u8) error{InvalidArguments} {
    std.debug.print("{s}", .{msg});
    return error.InvalidArguments;
}

/// Sends a request, starting the daemon first if it isn't running.
fn sendToDaemon(req: ipc.Request) !void {
    const path = try ipc.socketPath();
    const fd = ipc.connect(path.slice()) catch blk: {
        try spawnDaemon();
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (ipc.connect(path.slice())) |fd| break :blk fd else |_| {}
            var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 10 * std.time.ns_per_ms };
            _ = c.nanosleep(&ts, null);
        }
        return error.DaemonDidNotStart;
    };
    defer _ = c.close(fd);
    try ipc.send(fd, req);
}

fn spawnDaemon() !void {
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid > 0) {
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
        return;
    }
    // Child: detach fully (double fork) so the daemon outlives the client.
    _ = c.setsid();
    if (c.fork() != 0) c._exit(0);
    const devnull = c.open("/dev/null", c.O_RDWR);
    if (devnull >= 0) {
        _ = c.dup2(devnull, 0);
        _ = c.dup2(devnull, 1);
    }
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
    _ = ipc;
}
