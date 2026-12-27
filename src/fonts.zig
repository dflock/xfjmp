//! Picks a font for each character: the main one if it has the character,
//! else another installed font that does. These fallbacks open when they are
//! first needed, and stay open.

const std = @import("std");
const c = @import("c");

/// Both limits bound what odd titles can cost one opening of the popup.
/// Past them, characters show as boxes until the next.
const max_fallbacks = 8;
const max_missing = 64;

/// The first Xft that can draw colour fonts. Older ones cause an X error.
const xft_with_colour = 20305;

pub const Fonts = struct {
    dpy: *c.Display,
    screen: c_int,
    /// What the main font was opened by; fallbacks should resemble it.
    name: [:0]const u8,
    /// Also sets the height of a row.
    main: *c.XftFont,
    fallbacks: [max_fallbacks]*c.XftFont = undefined,
    fallback_count: usize = 0,
    /// Characters that no font has, so as not to search for them again.
    missing: [max_missing]u32 = undefined,
    missing_count: usize = 0,

    pub const Run = struct { font: *c.XftFont, text: []const u8 };

    pub fn init(dpy: *c.Display, screen: c_int, name: [:0]const u8) !Fonts {
        const main = c.XftFontOpenName(dpy, screen, name) orelse return error.FontNotFound;
        return .{ .dpy = dpy, .screen = screen, .name = name, .main = main };
    }

    pub fn deinit(self: *Fonts) void {
        self.closeFallbacks();
    }

    /// Makes room if a limit was reached. The daemon runs for weeks, so it
    /// would otherwise end up showing boxes for good.
    pub fn makeRoom(self: *Fonts) void {
        if (self.fallback_count == max_fallbacks) self.closeFallbacks();
        if (self.missing_count == max_missing) self.missing_count = 0;
    }

    fn closeFallbacks(self: *Fonts) void {
        for (self.fallbacks[0..self.fallback_count]) |f| c.XftFontClose(self.dpy, f);
        self.fallback_count = 0;
    }

    /// Takes the longest start of `rest` that one font can draw.
    pub fn nextRun(self: *Fonts, rest: *[]const u8) ?Run {
        var s = rest.*;
        var font: ?*c.XftFont = null;
        var i: usize = 0;
        while (i < s.len) {
            var n: usize = 1;
            var f = self.main;
            if (s[i] >= 0x80) {
                var cp: c.FcChar32 = 0;
                const got = c.FcUtf8ToUcs4(s.ptr + i, &cp, @intCast(s.len - i));
                // Xft stops at invalid UTF-8, whatever the font.
                if (got > 0) {
                    n = @intCast(got);
                    if (self.fontFor(cp)) |found| {
                        f = found;
                    } else {
                        if (i > 0) break;
                        s = s[n..];
                        continue;
                    }
                }
            }
            if (font == null) font = f else if (font.? != f) break;
            i += n;
        }
        rest.* = s[i..];
        return .{ .font = font orelse return null, .text = s[0..i] };
    }

    /// The font to draw a character with, or null to leave it out. The main
    /// font draws a box for a character that no font has.
    fn fontFor(self: *Fonts, cp: u32) ?*c.XftFont {
        if (self.has(self.main, cp)) return self.main;
        if (isInvisible(cp)) return null;
        for (self.fallbacks[0..self.fallback_count]) |f| {
            if (self.has(f, cp)) return f;
        }
        if (self.fallback_count == max_fallbacks or self.missing_count == max_missing) return self.main;
        if (std.mem.indexOfScalar(u32, self.missing[0..self.missing_count], cp) != null) return self.main;
        if (self.open(cp)) |f| {
            self.fallbacks[self.fallback_count] = f;
            self.fallback_count += 1;
            return f;
        }
        self.missing[self.missing_count] = cp;
        self.missing_count += 1;
        return self.main;
    }

    fn has(self: *Fonts, font: *c.XftFont, cp: u32) bool {
        return c.XftCharExists(self.dpy, font, cp) != 0;
    }

    /// Opens the best installed font that has a character.
    fn open(self: *Fonts, cp: u32) ?*c.XftFont {
        const pattern = c.FcNameParse(self.name) orelse return null;
        defer c.FcPatternDestroy(pattern);
        const chars = c.FcCharSetCreate() orelse return null;
        defer c.FcCharSetDestroy(chars);
        if (c.FcCharSetAddChar(chars, cp) == 0) return null;
        if (c.FcPatternAddCharSet(pattern, c.FC_CHARSET, chars) == 0) return null;
        var result: c.FcResult = undefined;
        const match = c.XftFontMatch(self.dpy, self.screen, pattern, &result) orelse return null;
        // fontconfig gives its nearest match, which may lack the character.
        const font = if (usable(match, cp)) c.XftFontOpenPattern(self.dpy, match) else null;
        // An open font owns its pattern.
        if (font == null) c.FcPatternDestroy(match);
        return font;
    }

    fn usable(match: *c.FcPattern, cp: u32) bool {
        var chars: ?*c.FcCharSet = null;
        if (c.FcPatternGetCharSet(match, c.FC_CHARSET, 0, &chars) != c.FcResultMatch) return false;
        if (c.FcCharSetHasChar(chars, cp) == 0) return false;
        var colour: c.FcBool = 0;
        _ = c.FcPatternGetBool(match, c.FC_COLOR, 0, &colour);
        return colour == 0 or c.XftGetVersion() >= xft_with_colour;
    }
};

/// Characters that only affect how their neighbours look, such as the one
/// that asks for the emoji form of a symbol. Xft would show them as boxes.
fn isInvisible(cp: u32) bool {
    return switch (cp) {
        0x200b...0x200f, 0x202a...0x202e, 0x2060...0x2064, 0x2066...0x2069, 0xfe00...0xfe0f, 0xfeff, 0xe0020...0xe007f, 0xe0100...0xe01ef => true,
        else => false,
    };
}
