//! What several files need from libc: the environment, clocks, files and
//! starting other programs.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;

/// An environment variable, or null if it's unset or empty.
pub fn env(name: [:0]const u8) ?[:0]const u8 {
    const value = std.mem.span(c.getenv(name) orelse return null);
    return if (value.len > 0) value else null;
}

/// Time since some fixed point, which only ever goes forward.
pub fn nowNs() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.tv_nsec));
}

pub fn nowMs() i64 {
    return @intCast(nowNs() / std.time.ns_per_ms);
}

pub fn sleepMs(ms: c_long) void {
    var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = ms * std.time.ns_per_ms };
    _ = c.nanosleep(&ts, null);
}

pub fn writeAll(fd: c_int, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

/// Which side of a fork this is.
pub const Side = enum { parent, child };

/// Forks a process that outlives this one, and is never its to reap. The
/// child must end in an exec or `_exit`.
pub fn forkDetached() !Side {
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid > 0) {
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
        return .parent;
    }
    _ = c.setsid();
    // The process in between exits at once, which leaves the child to init.
    if (c.fork() != 0) c._exit(0);
    return .child;
}

/// Points file descriptors, such as stdin, at /dev/null.
pub fn detachFds(fds: []const c_int) void {
    const devnull = c.open("/dev/null", c.O_RDWR);
    if (devnull < 0) return;
    for (fds) |fd| _ = c.dup2(devnull, fd);
    if (devnull > 2) _ = c.close(devnull);
}

/// Runs a command and waits for it to succeed, without stdin or stdout.
pub fn run(gpa: Allocator, argv: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cargv = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, cargv) |a, *out| out.* = try arena.dupeSentinel(u8, a, 0);

    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        detachFds(&.{ 0, 1 });
        _ = c.execvp(cargv[0].?, @ptrCast(cargv.ptr));
        c._exit(127);
    }
    var status: c_int = 0;
    while (c.waitpid(pid, &status, 0) < 0) {
        if (c.__errno_location().* != c.EINTR) return error.WaitFailed;
    }
    if (status != 0) return error.CommandFailed;
}

test "run reports whether the command succeeded" {
    try run(std.testing.allocator, &.{"true"});
    try std.testing.expectError(error.CommandFailed, run(std.testing.allocator, &.{"false"}));
    try std.testing.expectError(error.CommandFailed, run(std.testing.allocator, &.{"/nonexistent"}));
}
