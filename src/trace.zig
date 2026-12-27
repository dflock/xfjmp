//! Timing for the perf suite. Does nothing unless `XFJMP_TRACE` names a
//! file, which then gets one `<label> <nanoseconds>` line per drawn frame.

const std = @import("std");
const c = @import("c");

var fd: c_int = -1;
var label: []const u8 = "";
var started: u64 = 0;

pub fn init() void {
    const path = c.getenv("XFJMP_TRACE") orelse return;
    fd = c.open(path, c.O_WRONLY | c.O_CREAT | c.O_APPEND | c.O_CLOEXEC, @as(c_uint, 0o644));
}

/// Marks the arrival of a request or key press.
pub fn begin(what: []const u8) void {
    if (fd < 0) return;
    label = what;
    started = now();
}

/// Says more exactly what was begun, once that's known.
pub fn relabel(what: []const u8) void {
    if (fd >= 0) label = what;
}

/// Records the time since `begin`, once the X server has finished drawing.
pub fn drawn(dpy: *c.Display) void {
    if (fd < 0 or label.len == 0) return;
    _ = c.XSync(dpy, c.False);
    const elapsed = now() - started;
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s} {d}\n", .{ label, elapsed }) catch return;
    label = "";
    _ = c.write(fd, line.ptr, line.len);
}

fn now() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.tv_nsec));
}
