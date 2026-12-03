//! Parsing `.desktop` files, after the freedesktop.org Desktop Entry spec.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What decides whether an entry is listed, and in which language.
pub const Context = struct {
    /// `$XDG_CURRENT_DESKTOP`: colon-separated desktop names.
    desktops: []const u8 = "",
    locale: Locale = .{},
};

/// A POSIX locale, split up: `lang_COUNTRY.ENCODING@MODIFIER`.
pub const Locale = struct {
    lang: []const u8 = "",
    country: []const u8 = "",
    modifier: []const u8 = "",

    pub fn parse(s: []const u8) Locale {
        var l: Locale = .{};
        var rest = s;
        if (std.mem.indexOfScalar(u8, rest, '@')) |i| {
            l.modifier = rest[i + 1 ..];
            rest = rest[0..i];
        }
        if (std.mem.indexOfScalar(u8, rest, '.')) |i| rest = rest[0..i];
        if (std.mem.indexOfScalar(u8, rest, '_')) |i| {
            l.country = rest[i + 1 ..];
            rest = rest[0..i];
        }
        if (std.mem.eql(u8, rest, "C") or std.mem.eql(u8, rest, "POSIX")) return .{};
        l.lang = rest;
        return l;
    }

    /// How well a key's `[tag]` suits this locale: 0 not at all, 1 for an
    /// untagged key, up to 5. The most specific match wins.
    fn rate(l: Locale, tag_opt: ?[]const u8) u8 {
        const tag = Locale.parse(tag_opt orelse return 1);
        if (l.lang.len == 0 or !std.mem.eql(u8, l.lang, tag.lang)) return 0;
        if (tag.country.len > 0 and !std.mem.eql(u8, l.country, tag.country)) return 0;
        if (tag.modifier.len > 0 and !std.mem.eql(u8, l.modifier, tag.modifier)) return 0;
        var score: u8 = 2;
        if (tag.modifier.len > 0) score += 1;
        if (tag.country.len > 0) score += 2;
        return score;
    }
};

pub const Entry = struct {
    name: []const u8,
    generic_name: []const u8,
    /// Space-separated.
    keywords: []const u8,
    /// Empty if there is none.
    try_exec: []const u8,
};

const Localised = struct {
    value: []const u8 = "",
    rating: u8 = 0,

    fn offer(self: *Localised, locale: Locale, tag: ?[]const u8, value: []const u8) void {
        const rating = locale.rate(tag);
        if (rating <= self.rating) return;
        self.* = .{ .value = value, .rating = rating };
    }
};

/// Parses a `.desktop` file. Returns null if it isn't an Application that
/// should be listed. The Entry's strings are allocated from `arena`.
pub fn parse(arena: Allocator, bytes: []const u8, context: Context) !?Entry {
    const Key = enum { Type, Name, GenericName, Keywords, Exec, TryExec, NoDisplay, Hidden, OnlyShowIn, NotShowIn, DBusActivatable };
    var name: Localised = .{};
    var generic_name: Localised = .{};
    var keywords: Localised = .{};
    var is_application = false;
    var has_exec = false;
    var dbus = false;
    var try_exec: []const u8 = "";
    var only: ?[]const u8 = null;
    var not: []const u8 = "";

    var in_group = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            if (in_group) break;
            in_group = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        var key_name = std.mem.trimEnd(u8, line[0..eq], " \t");
        var tag: ?[]const u8 = null;
        if (key_name.len > 0 and key_name[key_name.len - 1] == ']') {
            const open = std.mem.indexOfScalar(u8, key_name, '[') orelse continue;
            tag = key_name[open + 1 .. key_name.len - 1];
            key_name = key_name[0..open];
        }
        const key = std.meta.stringToEnum(Key, key_name) orelse continue;
        const value = std.mem.trimStart(u8, line[eq + 1 ..], " \t");
        const yes = std.mem.eql(u8, value, "true");
        switch (key) {
            .Name => name.offer(context.locale, tag, value),
            .GenericName => generic_name.offer(context.locale, tag, value),
            .Keywords => keywords.offer(context.locale, tag, value),
            .Type => is_application = std.mem.eql(u8, value, "Application"),
            .Exec => has_exec = value.len > 0,
            .TryExec => try_exec = value,
            .NoDisplay, .Hidden => if (yes) return null,
            .OnlyShowIn => only = value,
            .NotShowIn => not = value,
            .DBusActivatable => dbus = yes,
        }
    }
    if (!is_application or name.value.len == 0 or !(has_exec or dbus)) return null;
    if (!shownIn(context.desktops, only, not)) return null;

    const words = try unescape(arena, keywords.value);
    std.mem.replaceScalar(u8, words, ';', ' ');
    return .{
        .name = try unescape(arena, name.value),
        .generic_name = try unescape(arena, generic_name.value),
        .keywords = std.mem.trimEnd(u8, words, " "),
        .try_exec = try unescape(arena, try_exec),
    };
}

/// The first current desktop named in either list decides.
fn shownIn(desktops: []const u8, only: ?[]const u8, not: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, desktops, ':');
    while (it.next()) |d| {
        if (only) |o| if (listHas(o, d)) return true;
        if (listHas(not, d)) return false;
    }
    return only == null;
}

fn listHas(list: []const u8, item: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ';');
    while (it.next()) |x| {
        if (std.mem.eql(u8, x, item)) return true;
    }
    return false;
}

fn unescape(arena: Allocator, s: []const u8) ![]u8 {
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        var ch = s[i];
        if (ch == '\\' and i + 1 < s.len) {
            i += 1;
            // Line breaks and tabs would only spoil a one-line row.
            ch = switch (s[i]) {
                's', 'n', 't', 'r' => ' ',
                else => s[i],
            };
        }
        out[n] = ch;
        n += 1;
    }
    return out[0..n];
}

const testing = std.testing;

const xfce: Context = .{ .desktops = "XFCE" };

fn expectListed(expected: bool, body: []const u8, context: Context) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = try std.mem.concat(arena.allocator(), u8, &.{ "[Desktop Entry]\nType=Application\nName=X\nExec=x\n", body });
    try testing.expectEqual(expected, try parse(arena.allocator(), bytes, context) != null);
}

fn expectName(expected: []const u8, locale: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const e = (try parse(arena.allocator(),
        \\[Desktop Entry]
        \\Type=Application
        \\Exec=x
        \\Name[sr@latin]=sr-latin
        \\Name[de]=german
        \\Name=plain
        \\Name[de_AT]=austrian
        \\Name[sr]=sr
    , .{ .locale = .parse(locale) })).?;
    try testing.expectEqualStrings(expected, e.name);
}

test "reads only the Desktop Entry group" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const e = (try parse(arena.allocator(), "# comment\r\n[Other]\r\nName=No\r\n[Desktop Entry]\r\nType = Application\r\nName = Text Editor\r\n" ++
        "GenericName=Editor\r\nKeywords=a\\sb;text;\r\nExec=ed %U\r\nTryExec=ed\r\n[Desktop Action new]\r\nName=New Window\r\n", xfce)).?;
    try testing.expectEqualStrings("Text Editor", e.name);
    try testing.expectEqualStrings("Editor", e.generic_name);
    try testing.expectEqualStrings("a b text", e.keywords);
    try testing.expectEqualStrings("ed", e.try_exec);
}

test "entries that aren't launchable are left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try parse(a, "", xfce) == null);
    try testing.expect(try parse(a, "[Desktop Entry]\nType=Link\nName=X\nExec=x\n", xfce) == null);
    try testing.expect(try parse(a, "[Desktop Entry]\nType=Application\nExec=x\n", xfce) == null);
    try testing.expect(try parse(a, "[Desktop Entry]\nType=Application\nName=X\n", xfce) == null);
    try testing.expect(try parse(a, "[Desktop Entry]\nType=Application\nName=X\nDBusActivatable=true\n", xfce) != null);
    try expectListed(false, "NoDisplay=true\n", xfce);
    try expectListed(false, "Hidden=true\n", xfce);
    try expectListed(true, "NoDisplay=false\n", xfce);
}

test "OnlyShowIn and NotShowIn" {
    try expectListed(true, "OnlyShowIn=GNOME;XFCE;\n", xfce);
    try expectListed(false, "OnlyShowIn=GNOME;\n", xfce);
    try expectListed(false, "NotShowIn=XFCE\n", xfce);
    try expectListed(true, "NotShowIn=KDE;\n", xfce);
    try expectListed(false, "OnlyShowIn=XFCE;\n", .{});
    // The first current desktop named in either list wins.
    try expectListed(true, "OnlyShowIn=XFCE;\nNotShowIn=GNOME;\n", .{ .desktops = "XFCE:GNOME" });
    try expectListed(false, "OnlyShowIn=XFCE;\nNotShowIn=GNOME;\n", .{ .desktops = "GNOME:XFCE" });
}

test "the most specific localised name wins" {
    try expectName("austrian", "de_AT.UTF-8");
    try expectName("german", "de_DE.UTF-8");
    try expectName("german", "de");
    try expectName("sr-latin", "sr_RS.UTF-8@latin");
    try expectName("sr", "sr_RS");
    try expectName("plain", "en_GB.UTF-8");
    try expectName("plain", "C.UTF-8");
    try expectName("plain", "");
}

test "running out of memory is reported, and nothing leaks" {
    const S = struct {
        fn exercise(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try parse(arena.allocator(), "[Desktop Entry]\nType=Application\nName=X\nGenericName=Y\nKeywords=a;b;\nExec=x\n", .{});
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.exercise, .{});
}

test "fuzz: any file parses without a crash" {
    const S = struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var locale_buf: [32]u8 = undefined;
            const locale = locale_buf[0..smith.slice(&locale_buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            for ([_][]const u8{ "", "[Desktop Entry]\nType=Application\nName=X\nExec=x\n" }) |before| {
                const file = try std.mem.concat(arena.allocator(), u8, &.{ before, bytes });
                const e = try parse(arena.allocator(), file, .{ .desktops = "XFCE:GNOME", .locale = .parse(locale) }) orelse continue;
                try testing.expect(e.name.len > 0);
            }
        }
    };
    // Each input is the file then the locale, each after its length.
    const file = "Name[en_GB@x]=B\\s\\\nKeywords=a;b;\nTryExec=a\nOnlyShowIn=XFCE;\n[";
    const seed = std.mem.toBytes(std.mem.nativeToLittle(u32, file.len)) ++ file.* ++ "\x05\x00\x00\x00en_GB".*;
    try testing.fuzz({}, S.one, .{ .corpus = &.{&seed} });
}
