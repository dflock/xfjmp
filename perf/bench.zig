//! Micro-benchmarks of the X-free core: `zig build bench`.
//! Prints one JSON object per benchmark, in nanoseconds per keystroke.

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Apps = @import("apps").Apps;

const samples = 1000;
const warmup = 100;

const sequences = [_][]const u8{ "firefox", "terminal", "minecraft", "text edit", "zzzz" };

const words = [_][]const u8{
    "Text", "Terminal", "Image",   "Viewer",  "Firefox", "Web",   "Browser", "Settings", "Manager", "Disk",
    "Mail", "Music",    "Network", "Monitor", "Archive", "Video", "Player",  "Office",   "Writer",  "Calculator",
};

fn word(seed: usize) []const u8 {
    return words[(seed *% 7919 +% seed / 20 *% 31) % words.len];
}

fn now() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.tv_nsec));
}

fn report(name: []const u8, times: []u64) void {
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{{\"name\":\"{s}\",\"median\":{d},\"p95\":{d},\"n\":{d}}}\n", .{
        name, times[times.len / 2], times[times.len * 95 / 100], times.len,
    }) catch unreachable;
    _ = c.write(1, line.ptr, line.len);
}

fn benchRank(gpa: std.mem.Allocator, name: []const u8, candidates: []const []const []const u8) !void {
    const out = try gpa.alloc(usize, candidates.len);
    defer gpa.free(out);
    var times: [samples]u64 = undefined;
    for (0..warmup + samples) |i| {
        var keys: u64 = 0;
        const t0 = now();
        for (sequences) |seq| {
            for (1..seq.len + 1) |n| {
                const r = try core.match.rank(gpa, seq[0..n], candidates, out);
                std.mem.doNotOptimizeAway(r.len);
                keys += 1;
            }
        }
        if (i >= warmup) times[i - warmup] = (now() - t0) / keys;
    }
    report(name, &times);
}

/// Scanning a directory of 300 entries, each with 40 translated lines.
fn benchScan(gpa: std.mem.Allocator, a: std.mem.Allocator) !void {
    const root = try a.dupeSentinel(u8, "/tmp/xfjmp-bench-XXXXXX", 0);
    if (c.mkdtemp(root.ptr) == null) return error.MkdtempFailed;
    const dir = try std.fmt.allocPrintSentinel(a, "{s}/applications", .{root}, 0);
    _ = c.mkdir(dir, 0o755);
    const paths = try a.alloc([:0]const u8, 300);
    for (paths, 0..) |*path, i| {
        path.* = try std.fmt.allocPrintSentinel(a, "{s}/app{d}.desktop", .{ dir, i }, 0);
        const f = c.fopen(path.*, "w") orelse return error.OpenFailed;
        _ = c.fputs(try std.fmt.allocPrintSentinel(a, "[Desktop Entry]\nType=Application\nName={s} {d}\nGenericName={s}\nKeywords=a;b;c;\nExec=true\nTryExec=sh\n", .{ word(i), i, word(i + 3) }, 0), f);
        for (0..40) |l| _ = c.fputs(try std.fmt.allocPrintSentinel(a, "Comment[l{d}]=A translated comment of ordinary length\n", .{l}, 0), f);
        _ = c.fclose(f);
    }
    var times: [200]u64 = undefined;
    for (0..10 + times.len) |i| {
        const t0 = now();
        var apps = try Apps.scanDirs(gpa, &.{root}, .{ .desktops = "XFCE", .locale = .parse("en_GB.UTF-8") }, "/usr/local/bin:/usr/bin:/bin", null);
        const elapsed = now() - t0;
        if (apps.list.len != paths.len) return error.WrongCount;
        apps.deinit();
        if (i >= 10) times[i - 10] = elapsed;
    }
    for (paths) |p| _ = c.unlink(p);
    _ = c.rmdir(dir);
    _ = c.rmdir(root);
    report("scan-apps", &times);
}

/// As benchRank, but narrowing as each sequence is typed, as a Mode does.
fn benchNarrow(gpa: std.mem.Allocator, name: []const u8, how: core.match.Fields, candidates: []const []const []const u8) !void {
    const out = try gpa.alloc(usize, candidates.len);
    defer gpa.free(out);
    var times: [samples]u64 = undefined;
    for (0..warmup + samples) |i| {
        var keys: u64 = 0;
        const t0 = now();
        for (sequences) |seq| {
            var narrowing: core.match.Narrowing = .{ .how = how };
            defer narrowing.deinit(gpa);
            for (1..seq.len + 1) |n| {
                const r = try narrowing.rank(gpa, seq[0..n], candidates, out);
                std.mem.doNotOptimizeAway(r.len);
                keys += 1;
            }
        }
        if (i >= warmup) times[i - warmup] = (now() - t0) / keys;
    }
    report(name, &times);
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const workspaces = try a.alloc([]const []const u8, 13);
    for (workspaces, 0..) |*f, i| {
        f.* = try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "{s} {s}", .{ word(i), word(i + 50) })});
    }
    const windows = try a.alloc([]const []const u8, 40);
    for (windows, 0..) |*f, i| {
        f.* = try a.dupe([]const u8, &.{
            try std.fmt.allocPrint(a, "{s} {s} {s} {d} - {s}", .{ word(i), word(i + 11), word(i + 23), i, word(i + 37) }),
            word(i + 37),
            workspaces[i % 13][0],
        });
    }
    const apps = try a.alloc([]const []const u8, 300);
    for (apps, 0..) |*f, i| {
        f.* = try a.dupe([]const u8, &.{
            try std.fmt.allocPrint(a, "{s} {s} {d}", .{ word(i), word(i + 11), i }),
            try std.fmt.allocPrint(a, "{s} {s}", .{ word(i + 3), word(i + 5) }),
            try std.fmt.allocPrint(a, "{s};{s};{s};{s};{s};{s};", .{ word(i + 1), word(i + 2), word(i + 4), word(i + 6), word(i + 8), word(i + 9) }),
        });
    }
    try benchRank(gpa, "rank-workspaces", workspaces);
    try benchRank(gpa, "rank-windows", windows);
    try benchRank(gpa, "rank-apps", apps);
    try benchNarrow(gpa, "narrow-windows", .equal, windows);
    try benchNarrow(gpa, "narrow-apps", .name_first, apps);
    try benchScan(gpa, a);
}
