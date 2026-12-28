//! What the popup looks like and what its keys do: a query line above a list
//! that scrolls. `Popup` does the drawing.

const std = @import("std");
/// Only for the names of keys.
const c = @import("c");
const core = @import("core");
const KeyPress = @import("event.zig").KeyPress;
const popup_mod = @import("x11/popup.zig");
const Color = popup_mod.Color;
const Popup = popup_mod.Popup;
const Desktop = @import("x11/desktop.zig").Desktop;

// ---- look and feel (compile-time, no config file in v1) ---------------

const font_name = "sans-serif:size=12";
const color_bg = "#1e1f24";
const color_border = "#3d3f4a";
const color_fg = "#e6e6e6";
const color_dim = "#8a8d99";
const color_sel_bg = "#2f4f7a";
const color_prompt = "#7aa2f7";
const popup_width = 720;
const max_rows = 12;
const pad = 12;
const row_pad = 6;
const border = 1;

pub const Row = struct {
    primary: []const u8,
    secondary: []const u8,
    /// A section heading: drawn dim with a rule, never selectable.
    heading: bool = false,
};

/// What a key press asks for.
pub const Key = enum {
    none,
    edited,
    reload,
    next_mode,
    previous_mode,
    jump_mode,
    up,
    down,
    page_up,
    page_down,
    accept,
    accept_create,
    cancel,
};

/// What one visible row position holds.
const Slot = struct {
    content: union(enum) { nothing, no_matches, row: usize } = .nothing,
    selected: bool = false,
    /// A heading's note changes; compared by address, as the Mode never
    /// reuses the memory of an old one.
    note: []const u8 = "",

    fn same(a: Slot, b: Slot) bool {
        return std.meta.eql(a.content, b.content) and a.selected == b.selected and
            a.note.ptr == b.note.ptr and a.note.len == b.note.len;
    }
};

pub const Ui = struct {
    popup: Popup,
    fg: Color,
    dim: Color,
    bg: Color,
    sel_bg: Color,
    border_c: Color,
    prompt_c: Color,
    row_h: c_int,
    /// What each row of the popup shows, unless `stale`.
    slots: [max_rows]Slot = @splat(.{}),
    stale: bool = true,
    /// Rows the list shows at once, set when the popup opens.
    page_rows: usize = 1,
    /// How many rows the popup has space for.
    popup_rows: usize = 1,
    scroll: usize = 0,

    /// `desktop` must stay where it is.
    pub fn init(desktop: *Desktop) !Ui {
        var popup: Popup = try .init(desktop, font_name);
        return .{
            .fg = popup.color(color_fg),
            .dim = popup.color(color_dim),
            .bg = popup.color(color_bg),
            .sel_bg = popup.color(color_sel_bg),
            .border_c = popup.color(color_border),
            .prompt_c = popup.color(color_prompt),
            .row_h = popup.line_height + 2 * row_pad,
            .popup = popup,
        };
    }

    pub fn deinit(self: *Ui) void {
        self.popup.deinit();
    }

    /// Opens the popup with space for so many rows, on the monitor where
    /// `near` is. False if it can't have the keyboard.
    pub fn show(self: *Ui, near: core.WindowId, rows: usize) bool {
        self.start(rows);
        return self.popup.show(near, popup_width, pad, self.height());
    }

    /// Fits the open popup to a different number of rows.
    pub fn resize(self: *Ui, rows: usize) void {
        if (!self.popup.visible) return;
        self.start(rows);
        self.popup.resize(self.height());
    }

    fn start(self: *Ui, rows: usize) void {
        self.popup_rows = std.math.clamp(rows, 1, max_rows);
        self.scroll = 0;
        self.stale = true;
    }

    fn height(self: *const Ui) c_int {
        return 2 * pad + self.row_h + pad / 2 + @as(c_int, @intCast(self.popup_rows)) * self.row_h + 2 * border;
    }

    pub fn hide(self: *Ui) void {
        self.popup.hide();
    }

    /// Makes the next render redraw everything.
    pub fn invalidate(self: *Ui) void {
        self.stale = true;
    }

    pub fn render(self: *Ui, prompt: []const u8, query: []const u8, rows: []const Row, shown: []const usize, selection: usize) void {
        if (!self.popup.visible) return;
        const list_y = pad + border + self.row_h + pad / 2;
        const inner_w = self.popup.width - 2 * border;
        const whole = self.stale;
        self.stale = false;
        if (whole) {
            self.slots = @splat(.{});
            self.popup.fill(self.bg, border, border, inner_w, self.popup.height - 2 * border);
            self.popup.fill(self.border_c, 0, 0, self.popup.width, border);
            self.popup.fill(self.border_c, 0, self.popup.height - border, self.popup.width, border);
            self.popup.fill(self.border_c, 0, 0, border, self.popup.height);
            self.popup.fill(self.border_c, self.popup.width - border, 0, border, self.popup.height);
        } else {
            self.popup.fill(self.bg, border, border, inner_w, list_y - border);
        }

        // Query line.
        var x: c_int = pad + border;
        const query_y = pad + border;
        x += self.text(x, query_y, 1000, prompt, self.prompt_c) + 8;
        x += self.text(x, query_y, self.popup.width - x - pad, query, self.fg);
        self.popup.fill(self.fg, x + 1, query_y + row_pad, 2, self.row_h - 2 * row_pad);

        // A heading that ends the list stays in view below the rest.
        const pinned: usize = if (shown.len > 0 and rows[shown[shown.len - 1]].heading) 1 else 0;
        const list = shown[0 .. shown.len - pinned];
        const room = max_rows - pinned;
        self.page_rows = @min(self.popup_rows, room);

        // Keep the Selection in view, without leaving a gap below the list.
        if (selection < self.scroll) self.scroll = selection;
        if (selection >= self.scroll + room) self.scroll = selection + 1 - room;
        self.scroll = @min(self.scroll, list.len -| room);
        // Keep a heading in view above the first entry of its section.
        if (self.scroll > 0 and rows[list[self.scroll - 1]].heading and selection < self.scroll - 1 + room) {
            self.scroll -= 1;
        }

        // Redraw only the rows that differ from what's there.
        const in_view = list[self.scroll..@min(list.len, self.scroll + room)];
        var changed: [max_rows]bool = @splat(false);
        for (&self.slots, &changed, 0..) |*slot, *ch, i| {
            const row: ?usize = if (i < in_view.len)
                in_view[i]
            else if (pinned == 1 and i == in_view.len)
                shown[shown.len - 1]
            else
                null;
            const now: Slot = if (row) |idx| .{
                .content = .{ .row = idx },
                .selected = i < in_view.len and self.scroll + i == selection,
                .note = rows[idx].secondary,
            } else if (i == 0) .{ .content = .no_matches } else .{};
            if (slot.same(now)) continue;
            slot.* = now;
            ch.* = true;
            const y: c_int = list_y + @as(c_int, @intCast(i)) * self.row_h;
            self.popup.fill(self.bg, border, y, inner_w, @min(self.row_h, self.popup.height - border - y));
            switch (now.content) {
                .nothing => {},
                .no_matches => _ = self.text(pad + border, y, self.popup.width, "No matches", self.dim),
                .row => |idx| self.drawRow(rows[idx], y, now.selected),
            }
        }

        if (whole) {
            self.popup.copy(0, self.popup.height);
        } else {
            self.popup.copy(border, list_y - border);
            var i: usize = 0;
            while (i < max_rows) {
                const from = i;
                while (i < max_rows and changed[i]) i += 1;
                if (i > from) self.popup.copy(list_y + @as(c_int, @intCast(from)) * self.row_h, @as(c_int, @intCast(i - from)) * self.row_h);
                if (i == from) i += 1;
            }
        }
        self.popup.flush();
    }

    fn drawRow(self: *Ui, row: Row, y: c_int, selected: bool) void {
        if (selected) self.popup.fill(self.sel_bg, border + pad / 2, y, self.popup.width - 2 * border - pad, self.row_h);
        if (row.heading) {
            var w = self.text(pad + border, y, self.popup.width, row.primary, self.dim);
            if (row.secondary.len > 0) {
                w += 16 + self.text(pad + border + w + 16, y, self.popup.width, row.secondary, self.dim);
            }
            const line_x = pad + border + w + 10;
            self.popup.fill(self.border_c, line_x, y + @divTrunc(self.row_h, 2), self.popup.width - border - pad - line_x, 1);
            return;
        }
        const avail = self.popup.width - 2 * (pad + border);
        const primary_max = if (row.secondary.len > 0) @divTrunc(avail * 2, 3) else avail;
        const used = self.text(pad + border, y, primary_max, row.primary, self.fg);
        if (row.secondary.len > 0) {
            const sx = pad + border + used + 16;
            _ = self.text(sx, y, pad + border + avail - sx, row.secondary, self.dim);
        }
    }

    /// Draws `s` in the row whose top is at `y`, truncated with an ellipsis to
    /// fit `max_w`. Returns the width drawn.
    fn text(self: *Ui, x: c_int, y: c_int, max_w: c_int, s: []const u8, col: Color) c_int {
        if (max_w <= 0 or s.len == 0) return 0;
        var w = self.popup.measure(s);
        var len = s.len;
        var ellipsis = false;
        if (w > max_w) {
            const ell_w = self.popup.measure("…");
            ellipsis = true;
            while (len > 0) {
                len -= 1;
                while (len > 0 and (s[len] & 0xC0) == 0x80) len -= 1;
                w = self.popup.measure(s[0..len]);
                if (w + ell_w <= max_w) break;
            }
        }
        self.popup.text(x, y, self.row_h, s[0..len], col);
        if (ellipsis) {
            self.popup.text(x + w, y, self.row_h, "…", col);
            w += self.popup.measure("…");
        }
        return w;
    }
};

/// What a key press asks for, having edited `query` if that's what it does.
pub fn interpret(press: KeyPress, query: *std.ArrayList(u8), gpa: std.mem.Allocator) Key {
    switch (press.sym) {
        c.XK_Escape => return .cancel,
        c.XK_Return, c.XK_KP_Enter => return if (press.shift) .accept_create else .accept,
        c.XK_Down, c.XK_Tab => return .down,
        c.XK_Page_Down, c.XK_KP_Page_Down => return .page_down,
        c.XK_Page_Up, c.XK_KP_Page_Up => return .page_up,
        c.XK_Up, c.XK_ISO_Left_Tab => return .up,
        c.XK_Right, c.XK_KP_Right => return .next_mode,
        c.XK_Left, c.XK_KP_Left => return .previous_mode,
        // On the press: the opening hotkey's release comes after the Mode opens.
        c.XK_Super_L, c.XK_Super_R => return if (press.shift) .previous_mode else .next_mode,
        // The hotkey again, or still held: Super has already rotated. Letters
        // still type, as Super may not be up yet when typing starts.
        c.XK_space => if (press.super) return .none,
        c.XK_BackSpace => {
            if (query.items.len == 0) return .jump_mode;
            if (press.ctrl) {
                deleteWord(query);
            } else {
                deleteChar(query);
            }
            return .edited;
        },
        else => {},
    }
    if (press.ctrl) {
        switch (press.sym) {
            c.XK_n, c.XK_j => return .down,
            c.XK_p, c.XK_k => return .up,
            c.XK_u => {
                query.clearRetainingCapacity();
                return .edited;
            },
            c.XK_w => {
                deleteWord(query);
                return .edited;
            },
            c.XK_r => return .reload,
            c.XK_g, c.XK_bracketleft => return .cancel,
            else => return .none,
        }
    }
    if (press.text.len > 0 and press.text[0] >= 0x20 and press.text[0] != 0x7f) {
        query.appendSlice(gpa, press.text) catch return .none;
        return .edited;
    }
    return .none;
}

fn deleteChar(q: *std.ArrayList(u8)) void {
    var len = q.items.len;
    if (len == 0) return;
    len -= 1;
    while (len > 0 and (q.items[len] & 0xC0) == 0x80) len -= 1;
    q.shrinkRetainingCapacity(len);
}

fn deleteWord(q: *std.ArrayList(u8)) void {
    var len = q.items.len;
    while (len > 0 and q.items[len - 1] == ' ') len -= 1;
    while (len > 0 and q.items[len - 1] != ' ') len -= 1;
    q.shrinkRetainingCapacity(len);
}

const testing = std.testing;

fn expectKey(expected: Key, press: KeyPress, before: []const u8, after: []const u8) !void {
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(testing.allocator);
    try query.appendSlice(testing.allocator, before);
    try testing.expectEqual(expected, interpret(press, &query, testing.allocator));
    try testing.expectEqualStrings(after, query.items);
}

test "typing and deleting edit the query" {
    try expectKey(.edited, .{ .sym = c.XK_b, .text = "b" }, "a", "ab");
    try expectKey(.edited, .{ .sym = c.XK_eacute, .text = "é" }, "caf", "café");
    try expectKey(.edited, .{ .sym = c.XK_BackSpace, .text = "\x08" }, "café", "caf");
    try expectKey(.edited, .{ .sym = c.XK_BackSpace, .ctrl = true }, "two words ", "two ");
    try expectKey(.edited, .{ .sym = c.XK_w, .text = "\x17", .ctrl = true }, "two words", "two ");
    try expectKey(.edited, .{ .sym = c.XK_u, .text = "\x15", .ctrl = true }, "two words", "");
    // Keys that type nothing, or only a control character.
    try expectKey(.none, .{ .sym = c.XK_Shift_L }, "a", "a");
    try expectKey(.none, .{ .sym = c.XK_Delete, .text = "\x7f" }, "a", "a");
}

test "keys that depend on what is held, or on the query" {
    try expectKey(.accept, .{ .sym = c.XK_Return, .text = "\r" }, "a", "a");
    try expectKey(.accept_create, .{ .sym = c.XK_Return, .text = "\r", .shift = true }, "a", "a");
    try expectKey(.next_mode, .{ .sym = c.XK_Super_L }, "a", "a");
    try expectKey(.previous_mode, .{ .sym = c.XK_Super_L, .shift = true }, "a", "a");
    try expectKey(.jump_mode, .{ .sym = c.XK_BackSpace }, "", "");
    // The opening hotkey again, while a letter still types.
    try expectKey(.none, .{ .sym = c.XK_space, .text = " ", .super = true }, "a", "a");
    try expectKey(.edited, .{ .sym = c.XK_b, .text = "b", .super = true }, "a", "ab");
    try expectKey(.down, .{ .sym = c.XK_n, .text = "\x0e", .ctrl = true }, "a", "a");
    try expectKey(.none, .{ .sym = c.XK_b, .text = "\x02", .ctrl = true }, "a", "a");
}
