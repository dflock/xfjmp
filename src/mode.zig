//! The Modes: what each lists, how a query filters it, and the Selection.
//! Nothing here talks to the X server; the daemon does, and hands it Windows.

const std = @import("std");
const core = @import("core");
const xwm = @import("xwm.zig");
const App = @import("apps.zig").App;
const Row = @import("ui.zig").Row;
const Allocator = std.mem.Allocator;

/// In the order that rotating goes through them.
pub const Kind = enum {
    jump,
    workspaces,
    windows,
    launch,

    pub fn next(self: Kind) Kind {
        return self.step(1);
    }

    pub fn previous(self: Kind) Kind {
        return self.step(count - 1);
    }

    const count = std.enums.values(Kind).len;

    fn step(self: Kind, by: usize) Kind {
        return @fromBackingInt(@intCast((@as(usize, @backingInt(self)) + by) % count));
    }

    pub fn prompt(self: Kind) []const u8 {
        return switch (self) {
            .jump => "Jump",
            .workspaces => "Workspace",
            .windows => "Window",
            .launch => "Launch",
        };
    }
};

/// What a row stands for.
pub const Target = union(enum) {
    heading,
    workspace: u32,
    window: xwm.Window,
    /// Its strings belong to the daemon's `apps`.
    app: App,
};

/// Every Application's row, in Application History order. Kept ready made,
/// so that opening a Mode only has to copy it.
pub const AppRows = struct {
    arena: std.heap.ArenaAllocator,
    rows: []const Row = &.{},
    targets: []const Target = &.{},
    fields: []const []const []const u8 = &.{},

    pub fn build(gpa: Allocator, apps: []const App, history: *const core.AppHistory) !AppRows {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const ids = try arena.alloc([]const u8, apps.len);
        for (apps, ids) |app, *id| id.* = app.id;
        const order = try history.order(arena, ids);

        const rows = try arena.alloc(Row, apps.len);
        const targets = try arena.alloc(Target, apps.len);
        const fields = try arena.alloc([]const []const u8, apps.len);
        for (order, rows, targets, fields) |i, *row, *target, *f| {
            const app = apps[i];
            row.* = .{
                .primary = app.name,
                .secondary = if (app.generic_name.len > 0) app.generic_name else app.id,
            };
            target.* = .{ .app = app };
            f.* = try arena.dupe([]const u8, &.{ app.name, app.generic_name, app.keywords });
        }
        return .{ .arena = arena_state, .rows = rows, .targets = targets, .fields = fields };
    }

    pub fn deinit(self: *AppRows) void {
        self.arena.deinit();
    }
};

/// In Jump Mode with an empty query, only this many recent Workspaces are listed.
const jump_recent_workspaces = 5;

/// A run of rows ranked together, optionally under a heading row.
const Section = struct {
    heading: ?usize = null,
    start: usize,
    len: usize = 0,
    /// With an empty query, show at most this many entries.
    empty_query_limit: ?usize = null,
    ranker: core.match.Narrowing = .{},
};

/// What a Mode's rows are made from.
pub const Sources = struct {
    /// The Workspaces' names.
    names: []const []const u8,
    ws_history: *const core.WorkspaceHistory,
    /// Kept by the Mode, so they must come from its arena.
    windows: []const xwm.Window,
    win_history: *const core.WindowHistory,
    /// These rows are copied, but not their strings.
    apps: *const AppRows,
};

/// A Mode while it is open. Everything shown is a snapshot taken when the
/// Mode opened, owned by `arena`. `rows`, `targets` and `fields` are
/// parallel; `shown` holds indices into them, in display order.
pub const Mode = struct {
    kind: Kind,
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(Row) = .empty,
    targets: std.ArrayList(Target) = .empty,
    fields: std.ArrayList([]const []const u8) = .empty,
    sections: std.ArrayList(Section) = .empty,
    shown_buf: []usize = &.{},
    rank_buf: []usize = &.{},
    shown: []usize = &.{},
    selection: usize = 0,
    /// Not in the arena, as it outlives a rotation to another Mode.
    query: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator, kind: Kind) Mode {
        return .{ .kind = kind, .arena = .init(gpa) };
    }

    pub fn deinit(m: *Mode) void {
        const gpa = m.arena.child_allocator;
        m.query.deinit(gpa);
        m.arena.deinit();
    }

    /// Becomes a new Mode with the same query. Frees the old rows first, as
    /// the heap wouldn't shrink again after holding both.
    pub fn restart(m: *Mode, kind: Kind) void {
        const gpa = m.arena.child_allocator;
        const query = m.query;
        m.arena.deinit();
        m.* = .init(gpa, kind);
        m.query = query;
    }

    /// Lists what this Mode covers, and filters it by the query. Jump Mode
    /// gets a headed section for each kind.
    pub fn fill(m: *Mode, from: Sources) !void {
        const arena = m.arena.allocator();
        switch (m.kind) {
            .jump => {
                try m.addWorkspaceSection(from, "Workspaces");
                try m.addWindowSection(from, "Windows");
                try m.addAppSection(from, "Applications");
            },
            .workspaces => try m.addWorkspaceSection(from, null),
            .windows => try m.addWindowSection(from, null),
            .launch => try m.addAppSection(from, null),
        }
        m.shown_buf = try arena.alloc(usize, m.rows.items.len);
        m.rank_buf = try arena.alloc(usize, m.rows.items.len);
        try m.filter();
    }

    /// What `Enter` acts on, if anything is listed.
    pub fn selected(m: *const Mode) ?Target {
        if (m.shown.len == 0) return null;
        return m.targets.items[m.shown[m.selection]];
    }

    fn addRow(m: *Mode, row: Row, target: Target, fields: []const []const u8) !void {
        const arena = m.arena.allocator();
        try m.rows.append(arena, row);
        try m.targets.append(arena, target);
        try m.fields.append(arena, fields);
    }

    fn beginSection(m: *Mode, heading: ?[]const u8) !Section {
        var section: Section = .{ .start = 0 };
        if (heading) |h| {
            section.heading = m.rows.items.len;
            try m.addRow(.{ .primary = h, .secondary = "", .heading = true }, .heading, &.{});
        }
        section.start = m.rows.items.len;
        return section;
    }

    fn endSection(m: *Mode, section: *Section) !void {
        section.len = m.rows.items.len - section.start;
        try m.sections.append(m.arena.allocator(), section.*);
    }

    /// Workspaces in Workspace History order, then any never visited.
    fn addWorkspaceSection(m: *Mode, from: Sources, heading: ?[]const u8) !void {
        const arena = m.arena.allocator();
        var section = try m.beginSection(heading);
        // Jump Mode keeps the Windows section in view; typing searches them all.
        if (heading != null) section.empty_query_limit = jump_recent_workspaces;
        for (try from.ws_history.order(arena, from.names.len)) |idx| {
            // Apps on this Workspace, for the dim column.
            var apps: std.ArrayList([]const u8) = .empty;
            for (from.windows) |w| {
                if (w.workspace != idx or w.app.len == 0) continue;
                const seen = for (apps.items) |a| {
                    if (std.mem.eql(u8, a, w.app)) break true;
                } else false;
                if (!seen) try apps.append(arena, w.app);
            }
            const name = try arena.dupe(u8, from.names[idx]);
            const app_list = try std.mem.join(arena, ", ", apps.items);
            const secondary = if (app_list.len > 0)
                try std.fmt.allocPrint(arena, "{d} · {s}", .{ idx + 1, app_list })
            else
                try std.fmt.allocPrint(arena, "{d}", .{idx + 1});
            const fields = try arena.dupe([]const u8, &.{name});
            try m.addRow(.{ .primary = name, .secondary = secondary }, .{ .workspace = idx }, fields);
        }
        try m.endSection(&section);
    }

    /// Windows in Window History order, then the rest in client-list order.
    fn addWindowSection(m: *Mode, from: Sources, heading: ?[]const u8) !void {
        const arena = m.arena.allocator();
        const windows = try arena.dupe(xwm.Window, from.windows);
        std.sort.insertion(xwm.Window, windows, from.win_history, struct {
            fn lessThan(h: *const core.WindowHistory, a: xwm.Window, b: xwm.Window) bool {
                return h.rankOf(a.id) < h.rankOf(b.id);
            }
        }.lessThan);

        var section = try m.beginSection(heading);
        for (windows) |w| {
            const ws_name: []const u8 = if (w.workspace == xwm.sticky)
                "all Workspaces"
            else if (w.workspace < from.names.len)
                try arena.dupe(u8, from.names[w.workspace])
            else
                "";
            const fields = try arena.dupe([]const u8, &.{ w.title, w.app, ws_name });
            try m.addRow(.{
                .primary = if (w.title.len > 0) w.title else w.app,
                .secondary = try std.fmt.allocPrint(arena, "{s} · {s}", .{ w.app, ws_name }),
            }, .{ .window = w }, fields);
        }
        try m.endSection(&section);
    }

    /// Applications in Application History order, then the rest by name.
    fn addAppSection(m: *Mode, from: Sources, heading: ?[]const u8) !void {
        const arena = m.arena.allocator();
        var section = try m.beginSection(heading);
        try m.rows.appendSlice(arena, from.apps.rows);
        try m.targets.appendSlice(arena, from.apps.targets);
        try m.fields.appendSlice(arena, from.apps.fields);
        section.ranker.how = .name_first;
        // Jump Mode only says they're there until you type.
        if (heading != null) section.empty_query_limit = 0;
        try m.endSection(&section);
    }

    fn isHeading(m: *const Mode, pos: usize) bool {
        return m.targets.items[m.shown[pos]] == .heading;
    }

    /// Moves the Selection by `delta` selectable rows, skipping headings.
    /// It stops at the first and last entries rather than wrapping.
    pub fn move(m: *Mode, delta: isize) void {
        if (m.shown.len == 0) return;
        var pos = m.selection;
        var steps = @abs(delta);
        var candidate = pos;
        while (steps > 0) {
            if (delta > 0) {
                if (candidate + 1 >= m.shown.len) break;
                candidate += 1;
            } else {
                if (candidate == 0) break;
                candidate -= 1;
            }
            if (!m.isHeading(candidate)) {
                pos = candidate;
                steps -= 1;
            }
        }
        m.selection = pos;
    }

    /// Re-ranks every section against the query. Each section is ranked
    /// on its own; a heading is shown only above a non-empty section, or
    /// with a note that typing will fill it.
    pub fn filter(m: *Mode) !void {
        var n: usize = 0;
        for (m.sections.items) |*s| {
            const limit = if (m.query.items.len == 0) s.empty_query_limit else null;
            var note: []const u8 = "";
            var ranked: []const usize = &.{};
            if (limit == 0) {
                if (s.len > 0) note = "type to search";
            } else {
                ranked = try s.ranker.rank(m.arena.allocator(), m.query.items, m.fields.items[s.start..][0..s.len], m.rank_buf);
                if (limit) |l| {
                    if (ranked.len > l) {
                        note = try std.fmt.allocPrint(m.arena.allocator(), "{d} of {d} · type to search all", .{ l, ranked.len });
                        ranked = ranked[0..l];
                    }
                }
            }
            if (s.heading) |h| m.rows.items[h].secondary = note;
            if (ranked.len == 0 and note.len == 0) continue;
            if (s.heading) |h| {
                m.shown_buf[n] = h;
                n += 1;
            }
            for (ranked) |r| {
                m.shown_buf[n] = s.start + r;
                n += 1;
            }
        }
        m.shown = m.shown_buf[0..n];
        m.selection = m.defaultSelection();
    }

    /// With a query: the first match. Without one: the 2nd entry of the
    /// last section that lists any, else the first entry. That is the
    /// Previous Window in Jump and Window Mode, and the Previous Workspace in
    /// Workspace Mode. Launch Mode has no "current" entry to skip, so it
    /// starts at the first.
    fn defaultSelection(m: *const Mode) usize {
        var first: ?usize = null;
        for (0..m.shown.len) |pos| {
            if (!m.isHeading(pos)) {
                first = pos;
                break;
            }
        }
        if (m.query.items.len == 0 and m.kind != .launch and m.sections.items.len > 0) {
            var i = m.sections.items.len - 1;
            while (i > 0 and (m.sections.items[i].len == 0 or m.sections.items[i].empty_query_limit == 0)) i -= 1;
            const last = m.sections.items[i];
            var seen: usize = 0;
            for (m.shown, 0..) |row, pos| {
                if (row < last.start or row >= last.start + last.len) continue;
                seen += 1;
                if (seen == 2) return pos;
            }
        }
        return first orelse 0;
    }
};

// ---- Tests -----------------------------------------------------------------

const testing = std.testing;

/// Seven Workspaces and two Windows, with W2 current and W4 before it, and
/// three Applications, of which "Files" was Launched last.
const Fixture = struct {
    ws_history: core.WorkspaceHistory,
    win_history: core.WindowHistory,
    apps: AppRows,

    const names = [_][]const u8{ "W1", "W2", "W3", "W4", "W5", "W6", "W7" };
    const windows = [_]xwm.Window{
        .{ .id = 10, .title = "Notes", .app = "editor", .workspace = 1 },
        .{ .id = 20, .title = "", .app = "clock", .workspace = xwm.sticky },
    };

    fn init(gpa: Allocator) !Fixture {
        var app_history: core.AppHistory = .init(gpa);
        defer app_history.deinit();
        try app_history.launched("files.desktop");
        var ws_history: core.WorkspaceHistory = .init(gpa);
        errdefer ws_history.deinit();
        for ([_]u32{ 3, 1 }) |i| try ws_history.visit(i, &names);
        var win_history: core.WindowHistory = .init(gpa);
        errdefer win_history.deinit();
        for ([_]core.WindowId{ 10, 20 }) |id| try win_history.focus(id);
        const list = [_]App{
            .{ .id = "draw.desktop", .path = "", .name = "Draw", .generic_name = "Image Editor", .keywords = "" },
            .{ .id = "files.desktop", .path = "", .name = "Files", .generic_name = "", .keywords = "notes" },
            .{ .id = "web.desktop", .path = "", .name = "Web", .generic_name = "Browser", .keywords = "" },
        };
        return .{ .ws_history = ws_history, .win_history = win_history, .apps = try .build(gpa, &list, &app_history) };
    }

    fn deinit(f: *Fixture) void {
        f.ws_history.deinit();
        f.win_history.deinit();
        f.apps.deinit();
    }

    fn sources(f: *const Fixture) Sources {
        return .{ .names = &names, .ws_history = &f.ws_history, .windows = &windows, .win_history = &f.win_history, .apps = &f.apps };
    }

    fn open(f: *const Fixture, kind: Kind) !Mode {
        var m: Mode = .init(testing.allocator, kind);
        errdefer m.deinit();
        try m.fill(f.sources());
        return m;
    }
};

fn setQuery(m: *Mode, query: []const u8) !void {
    m.query.clearRetainingCapacity();
    try m.query.appendSlice(testing.allocator, query);
    try m.filter();
}

/// Checks what is listed, one row per line, with the Selection marked.
fn expectShown(m: *const Mode, expected: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    for (m.shown, 0..) |i, pos| {
        const row = m.rows.items[i];
        const mark = if (row.heading) "#" else if (pos == m.selection) ">" else " ";
        try w.writer.print("{s}{s}|{s}\n", .{ mark, row.primary, row.secondary });
    }
    try testing.expectEqualStrings(expected, w.written());
}

test "Jump Mode with an empty query, then a query" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    var m = try f.open(.jump);
    defer m.deinit();
    const empty =
        \\#Workspaces|5 of 7 · type to search all
        \\ W2|2 · editor
        \\ W4|4
        \\ W1|1
        \\ W3|3
        \\ W5|5
        \\#Windows|
        \\ clock|clock · all Workspaces
        \\>Notes|editor · W2
        \\#Applications|type to search
        \\
    ;
    try expectShown(&m, empty);
    try testing.expectEqual(10, m.selected().?.window.id);

    // Workspaces beyond the first five, and a section with no matches.
    try setQuery(&m, "w7");
    try expectShown(&m,
        \\#Workspaces|
        \\>W7|7
        \\
    );
    try setQuery(&m, "notes");
    try expectShown(&m,
        \\#Windows|
        \\>Notes|editor · W2
        \\#Applications|
        \\ Files|files.desktop
        \\
    );
    try setQuery(&m, "zzz");
    try expectShown(&m, "");
    try testing.expect(m.selected() == null);
    m.move(1);
    try setQuery(&m, "");
    try expectShown(&m, empty);
}

test "the other Modes have no headings, and start at the previous entry" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    var m = try f.open(.workspaces);
    defer m.deinit();
    try expectShown(&m,
        \\ W2|2 · editor
        \\>W4|4
        \\ W1|1
        \\ W3|3
        \\ W5|5
        \\ W6|6
        \\ W7|7
        \\
    );
    m.restart(.windows);
    try m.fill(f.sources());
    try testing.expectEqual(10, m.selected().?.window.id);
    // Launch Mode starts at the last one Launched.
    m.restart(.launch);
    try m.fill(f.sources());
    try expectShown(&m,
        \\>Files|files.desktop
        \\ Draw|Image Editor
        \\ Web|Browser
        \\
    );
}

test "a new Mode keeps the query" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    var m = try f.open(.jump);
    defer m.deinit();
    try setQuery(&m, "w4");
    m.restart(m.kind.next());
    try m.fill(f.sources());
    try expectShown(&m, ">W4|4\n");
}

test "moving skips headings and stops at the ends" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    var m = try f.open(.jump);
    defer m.deinit();
    // Only a heading comes after the last Window.
    m.move(1);
    try testing.expectEqual(10, m.selected().?.window.id);
    m.move(-2);
    try testing.expectEqual(4, m.selected().?.workspace);
    m.move(-100);
    try testing.expectEqual(1, m.selected().?.workspace);
    m.move(5);
    try testing.expectEqual(20, m.selected().?.window.id);
}

test "rotating forwards visits every Mode, and backwards undoes it" {
    var kind: Kind = .jump;
    for ([_]Kind{ .workspaces, .windows, .launch, .jump }) |want| {
        try testing.expectEqual(kind, want.previous());
        kind = kind.next();
        try testing.expectEqual(want, kind);
    }
}

test "running out of memory leaves a Mode that can be freed" {
    const S = struct {
        fn exercise(gpa: Allocator) !void {
            var f: Fixture = try .init(gpa);
            defer f.deinit();
            var m: Mode = .init(gpa, .jump);
            defer m.deinit();
            try m.fill(f.sources());
            try m.query.appendSlice(gpa, "w");
            try m.filter();
            m.restart(.launch);
            try m.fill(f.sources());
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.exercise, .{});
}
