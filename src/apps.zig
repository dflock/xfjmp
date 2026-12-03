//! The installed Applications, read from `.desktop` files.

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Watcher = @import("watch.zig").Watcher;
const Allocator = std.mem.Allocator;
const desktop_entry = core.desktop_entry;

pub const App = struct {
    /// Desktop file ID: the path under `applications/`, with '/' as '-'.
    id: []const u8,
    path: [:0]const u8,
    name: []const u8,
    generic_name: []const u8,
    keywords: []const u8,
};

pub const Apps = struct {
    arena: std.heap.ArenaAllocator,
    /// In name order.
    list: []const App,

    pub fn empty(gpa: Allocator) Apps {
        return .{ .arena = .init(gpa), .list = &.{} };
    }

    /// Reads every Application the environment makes available, and has
    /// `watcher` watch the folders they come from.
    pub fn scan(gpa: Allocator, watcher: ?Watcher) !Apps {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        return scanDirs(gpa, try dataDirs(scratch.allocator()), .{
            .desktops = env("XDG_CURRENT_DESKTOP") orelse "",
            .locale = .parse(env("LC_ALL") orelse env("LC_MESSAGES") orelse env("LANG") orelse ""),
        }, env("PATH") orelse "", watcher);
    }

    /// Reads `<dir>/applications` for each of `dirs`; where two hold the
    /// same desktop file ID, the earlier one hides the later.
    pub fn scanDirs(gpa: Allocator, dirs: []const []const u8, context: desktop_entry.Context, path_env: []const u8, watcher: ?Watcher) !Apps {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var apps: Apps = .empty(gpa);
        errdefer apps.deinit();
        var s: Scanner = .{
            .arena = apps.arena.allocator(),
            .scratch = scratch.allocator(),
            .context = context,
            .path_env = path_env,
            .watcher = watcher,
        };
        for (dirs) |d| {
            const root = try std.fmt.allocPrintSentinel(s.scratch, "{s}/applications", .{d}, 0);
            try s.scanDir(root, "", 0);
        }
        std.mem.sort(App, s.found.items, {}, lessThan);
        apps.list = s.found.items;
        return apps;
    }

    pub fn deinit(self: *Apps) void {
        self.arena.deinit();
    }

    fn lessThan(_: void, a: App, b: App) bool {
        return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, a.id, b.id),
        };
    }
};

/// Starts an Application, detached from the daemon.
pub fn launch(path: [:0]const u8) !void {
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid > 0) {
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
        return;
    }
    // Child: fork again so the Application isn't the daemon's to reap.
    _ = c.setsid();
    if (c.fork() != 0) c._exit(0);
    // An ignored signal would stay ignored in the Application.
    _ = c.signal(c.SIGPIPE, null);
    const devnull = c.open("/dev/null", c.O_RDONLY);
    if (devnull > 0) {
        _ = c.dup2(devnull, 0);
        _ = c.close(devnull);
    }
    if (c.getenv("HOME")) |home| _ = c.chdir(home);
    // `gio` handles Exec quoting and field codes, Terminal, Path and D-Bus.
    const argv = [_:null]?[*:0]const u8{ "gio", "launch", path };
    _ = c.execvp("gio", @ptrCast(&argv));
    c.perror("xfjmp: running gio");
    c._exit(127);
}

/// Real files are a few KiB; anything past this isn't worth reading.
const max_file_size = 1 << 20;
/// Stops symlink loops.
const max_depth = 8;

const Scanner = struct {
    arena: Allocator,
    scratch: Allocator,
    context: desktop_entry.Context,
    path_env: []const u8,
    watcher: ?Watcher,
    found: std.ArrayList(App) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    buf: std.ArrayList(u8) = .empty,

    fn scanDir(s: *Scanner, dir_path: [:0]const u8, id_prefix: []const u8, depth: usize) Allocator.Error!void {
        if (depth > max_depth) return;
        // Watch first, so nothing can change unseen after being read.
        if (s.watcher) |w| w.add(dir_path);
        const dir = c.opendir(dir_path) orelse return;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |ent| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
            if (name[0] == '.') continue;
            const is_desktop = std.mem.endsWith(u8, name, ".desktop");
            const kind = ent.*.d_type;
            if (kind != c.DT_DIR and kind != c.DT_LNK and kind != c.DT_UNKNOWN and !is_desktop) continue;

            const path = try std.fmt.allocPrintSentinel(s.scratch, "{s}/{s}", .{ dir_path, name }, 0);
            var is_dir = kind == c.DT_DIR;
            if (kind == c.DT_LNK or kind == c.DT_UNKNOWN) {
                var st: c.struct_stat = undefined;
                if (c.stat(path, &st) != 0) continue;
                is_dir = st.st_mode & c.S_IFMT == c.S_IFDIR;
            }
            if (is_dir) {
                try s.scanDir(path, try std.fmt.allocPrint(s.scratch, "{s}{s}-", .{ id_prefix, name }), depth + 1);
            } else if (is_desktop) {
                try s.addFile(path, try std.fmt.allocPrint(s.scratch, "{s}{s}", .{ id_prefix, name }));
            }
        }
    }

    fn addFile(s: *Scanner, path: [:0]const u8, id: []const u8) !void {
        if (s.seen.contains(id)) return;
        const bytes = try s.readFile(path) orelse return;
        // Even an entry that isn't listed hides later ones with its ID.
        try s.seen.put(s.scratch, id, {});
        const entry = try desktop_entry.parse(s.scratch, bytes, s.context) orelse return;
        if (entry.try_exec.len > 0 and !s.executable(entry.try_exec)) return;
        try s.found.append(s.arena, .{
            .id = try s.arena.dupe(u8, id),
            .path = try s.arena.dupeSentinel(u8, path, 0),
            .name = try s.arena.dupe(u8, entry.name),
            .generic_name = try s.arena.dupe(u8, entry.generic_name),
            .keywords = try s.arena.dupe(u8, entry.keywords),
        });
    }

    /// The file's contents, valid until the next call; null if unreadable.
    fn readFile(s: *Scanner, path: [:0]const u8) !?[]const u8 {
        // O_NONBLOCK so that a FIFO can't hang the daemon.
        const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK);
        if (fd < 0) return null;
        defer _ = c.close(fd);
        var st: c.struct_stat = undefined;
        if (c.fstat(fd, &st) != 0 or st.st_mode & c.S_IFMT != c.S_IFREG) return null;
        if (st.st_size > max_file_size) return null;
        try s.buf.resize(s.scratch, @intCast(st.st_size));
        var off: usize = 0;
        while (off < s.buf.items.len) {
            const n = c.read(fd, s.buf.items[off..].ptr, s.buf.items.len - off);
            if (n < 0) return null;
            if (n == 0) break;
            off += @intCast(n);
        }
        return s.buf.items[0..off];
    }

    fn executable(s: *Scanner, program: []const u8) bool {
        if (program[0] == '/') return isExecutable(s.scratch, &.{program});
        var it = std.mem.tokenizeScalar(u8, s.path_env, ':');
        while (it.next()) |dir| {
            if (isExecutable(s.scratch, &.{ dir, "/", program })) return true;
        }
        return false;
    }
};

fn isExecutable(scratch: Allocator, parts: []const []const u8) bool {
    const path = std.mem.concatWithSentinel(scratch, u8, parts, 0) catch return false;
    return c.access(path, c.X_OK) == 0;
}

/// `$XDG_DATA_HOME` then `$XDG_DATA_DIRS`, without repeats.
fn dataDirs(arena: Allocator) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (env("XDG_DATA_HOME")) |d| {
        try addDir(arena, &dirs, d);
    } else if (env("HOME")) |home| {
        try addDir(arena, &dirs, try std.fmt.allocPrint(arena, "{s}/.local/share", .{home}));
    }
    var it = std.mem.tokenizeScalar(u8, env("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (it.next()) |d| try addDir(arena, &dirs, d);
    return dirs.items;
}

fn addDir(arena: Allocator, dirs: *std.ArrayList([]const u8), dir: []const u8) !void {
    if (dir[0] != '/') return;
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    for (dirs.items) |d| {
        if (std.mem.eql(u8, d, trimmed)) return;
    }
    try dirs.append(arena, trimmed);
}

/// An environment variable, or null if it's unset or empty.
fn env(name: [:0]const u8) ?[]const u8 {
    const value = std.mem.span(c.getenv(name) orelse return null);
    return if (value.len > 0) value else null;
}

// ---- Tests -----------------------------------------------------------------

const testing = std.testing;

const TestTree = struct {
    arena: std.heap.ArenaAllocator,
    root: [:0]const u8,

    fn init() !TestTree {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const root = try arena.allocator().dupeSentinel(u8, "/tmp/xfjmp-test-XXXXXX", 0);
        if (c.mkdtemp(root.ptr) == null) return error.MkdtempFailed;
        return .{ .arena = arena, .root = root };
    }

    fn deinit(t: *TestTree) void {
        _ = c.nftw(t.root, removeEntry, 16, c.FTW_DEPTH | c.FTW_PHYS);
        t.arena.deinit();
    }

    fn removeEntry(path: [*c]const u8, _: [*c]const c.struct_stat, _: c_int, _: [*c]c.struct_FTW) callconv(.c) c_int {
        return c.remove(path);
    }

    fn at(t: *TestTree, rel: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(t.arena.allocator(), "{s}/{s}", .{ t.root, rel }, 0);
    }

    fn mkdir(t: *TestTree, rel: []const u8) !void {
        if (c.mkdir(try t.at(rel), 0o755) != 0) return error.MkdirFailed;
    }

    fn file(t: *TestTree, rel: []const u8, name: []const u8, extra: []const u8) !void {
        const f = c.fopen(try t.at(rel), "w") orelse return error.OpenFailed;
        defer _ = c.fclose(f);
        const text = try std.fmt.allocPrintSentinel(t.arena.allocator(), "[Desktop Entry]\nType=Application\nName={s}\nExec=x\n{s}", .{ name, extra }, 0);
        _ = c.fputs(text, f);
    }

    fn expect(t: *TestTree, expected: []const []const u8) !void {
        var apps = try Apps.scanDirs(testing.allocator, &.{ try t.at("a"), try t.at("b"), try t.at("missing") }, .{ .desktops = "XFCE" }, "/nonexistent:/bin", null);
        defer apps.deinit();
        try testing.expectEqual(expected.len, apps.list.len);
        for (expected, apps.list) |e, app| {
            const got = try std.fmt.allocPrint(t.arena.allocator(), "{s} {s}", .{ app.id, app.name });
            try testing.expectEqualStrings(e, got);
        }
    }
};

test "scan: precedence, subdirectories, symlinks and unreadable files" {
    var t = try TestTree.init();
    defer t.deinit();
    for ([_][]const u8{ "a", "a/applications", "a/applications/sub", "b", "b/applications" }) |d| try t.mkdir(d);
    try t.file("a/applications/one.desktop", "first One", "");
    try t.file("b/applications/one.desktop", "later One", "");
    // Hidden by the user, so the system's copy is hidden too.
    try t.file("a/applications/gone.desktop", "Gone", "Hidden=true\n");
    try t.file("b/applications/gone.desktop", "Gone", "");
    try t.file("a/applications/sub/two.desktop", "Two", "");
    try t.file("b/applications/sub-two.desktop", "shadowed Two", "");
    try t.file("b/applications/notes.txt", "Not an entry", "");
    try t.file("b/applications/sh.desktop", "Shell", "TryExec=sh\n");
    try t.file("b/applications/no.desktop", "Missing", "TryExec=xfjmp-no-such-program\n");
    try t.file("b/real", "Linked", "");
    _ = c.symlink(try t.at("b/real"), try t.at("b/applications/linked.desktop"));
    _ = c.symlink("/nonexistent", try t.at("b/applications/broken.desktop"));
    _ = c.mkfifo(try t.at("b/applications/fifo.desktop"), 0o600);
    try t.expect(&.{ "one.desktop first One", "linked.desktop Linked", "sh.desktop Shell", "sub-two.desktop Two" });
}

test "scan: a symlink loop ends" {
    var t = try TestTree.init();
    defer t.deinit();
    for ([_][]const u8{ "a", "a/applications" }) |d| try t.mkdir(d);
    try t.file("a/applications/x.desktop", "X", "");
    _ = c.symlink(try t.at("a/applications"), try t.at("a/applications/loop"));
    var apps = try Apps.scanDirs(testing.allocator, &.{try t.at("a")}, .{}, "", null);
    defer apps.deinit();
    try testing.expect(apps.list.len >= 1);
}

test "watching: changes to .desktop files and folders matter, others don't" {
    var t = try TestTree.init();
    defer t.deinit();
    for ([_][]const u8{ "a", "a/applications" }) |d| try t.mkdir(d);
    var w = Watcher.open();
    defer w.close();
    const scan = struct {
        fn f(tree: *TestTree, watcher: Watcher) !usize {
            var apps = try Apps.scanDirs(testing.allocator, &.{try tree.at("a")}, .{}, "", watcher);
            defer apps.deinit();
            return apps.list.len;
        }
    }.f;
    try testing.expectEqual(0, try scan(&t, w));
    try testing.expect(!w.drain());

    try t.file("a/applications/mimeinfo.cache", "X", "");
    try t.file("a/applications/.x.desktop", "X", "");
    try testing.expect(!w.drain());
    try t.file("a/applications/x.desktop", "X", "");
    try testing.expect(w.drain());
    try testing.expect(!w.drain());
    _ = c.rename(try t.at("a/applications/x.desktop"), try t.at("a/applications/y.desktop"));
    try testing.expect(w.drain());

    // A new folder's contents are watched once it has been scanned.
    try t.mkdir("a/applications/sub");
    try testing.expect(w.drain());
    try testing.expectEqual(1, try scan(&t, w));
    try t.file("a/applications/sub/z.desktop", "Z", "");
    try testing.expect(w.drain());
    try testing.expectEqual(2, try scan(&t, w));
    _ = c.unlink(try t.at("a/applications/sub/z.desktop"));
    try testing.expect(w.drain());
    _ = c.rmdir(try t.at("a/applications/sub"));
    try testing.expect(w.drain());
    try testing.expectEqual(1, try scan(&t, w));
}
