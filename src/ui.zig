//! The popup: an override-redirect window with a query line and a list,
//! drawn with Xft into a back buffer.

const std = @import("std");
const c = @import("c");
const Fonts = @import("fonts.zig").Fonts;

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

pub const Key = union(enum) {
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

const Color = c.XftColor;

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
    dpy: *c.Display,
    screen: c_int,
    root: c.Window,
    win: c.Window,
    visual: *c.Visual,
    colormap: c.Colormap,
    /// The main font, which sets the height of a row.
    font: *c.XftFont,
    fonts: Fonts,
    xic: c.XIC,
    fg: Color,
    dim: Color,
    bg: Color,
    sel_bg: Color,
    border_c: Color,
    prompt_c: Color,
    row_h: c_int,
    width: c_int = popup_width,
    height: c_int = 0,
    buffer: c.Pixmap = 0,
    /// What each row of the buffer shows, unless `stale`.
    slots: [max_rows]Slot = @splat(.{}),
    stale: bool = true,
    draw: ?*c.XftDraw = null,
    visible: bool = false,
    /// Rows the list shows at once, set when the popup opens.
    page_rows: usize = 1,
    /// How many rows the popup has space for.
    popup_rows: usize = 1,
    scroll: usize = 0,

    pub fn init(dpy: *c.Display, screen: c_int) !Ui {
        const root = c.XRootWindow(dpy, screen);
        const visual = c.XDefaultVisual(dpy, screen);
        const colormap = c.XDefaultColormap(dpy, screen);
        const font = c.XftFontOpenName(dpy, screen, font_name) orelse return error.FontNotFound;

        var attrs: c.XSetWindowAttributes = std.mem.zeroes(c.XSetWindowAttributes);
        attrs.override_redirect = c.True;
        attrs.event_mask = c.ExposureMask | c.KeyPressMask | c.ButtonPressMask | c.FocusChangeMask;
        const win = c.XCreateWindow(dpy, root, 0, 0, popup_width, 100, 0, c.CopyFromParent, c.InputOutput, visual, c.CWOverrideRedirect | c.CWEventMask, &attrs);

        var class_hint = c.XClassHint{ .res_name = @constCast("xfjmp"), .res_class = @constCast("Xfjmp") };
        _ = c.XSetClassHint(dpy, win, &class_hint);
        _ = c.XStoreName(dpy, win, "xfjmp");

        var xic: c.XIC = null;
        if (c.XOpenIM(dpy, null, null, null)) |xim| {
            xic = c.XCreateIC(xim, c.XNInputStyle, c.XIMPreeditNothing | c.XIMStatusNothing, c.XNClientWindow, win, c.XNFocusWindow, win, @as(?*anyopaque, null));
        }

        var ui: Ui = .{
            .dpy = dpy,
            .screen = screen,
            .root = root,
            .win = win,
            .visual = visual,
            .colormap = colormap,
            .font = font,
            .fonts = .{ .dpy = dpy, .screen = screen, .name = font_name, .main = font },
            .xic = xic,
            .fg = undefined,
            .dim = undefined,
            .bg = undefined,
            .sel_bg = undefined,
            .border_c = undefined,
            .prompt_c = undefined,
            .row_h = font.*.ascent + font.*.descent + 2 * row_pad,
        };
        ui.fg = ui.color(color_fg);
        ui.dim = ui.color(color_dim);
        ui.bg = ui.color(color_bg);
        ui.sel_bg = ui.color(color_sel_bg);
        ui.border_c = ui.color(color_border);
        ui.prompt_c = ui.color(color_prompt);
        return ui;
    }

    pub fn deinit(self: *Ui) void {
        self.fonts.deinit();
    }

    fn color(self: *Ui, name: [:0]const u8) Color {
        var col: Color = undefined;
        if (c.XftColorAllocName(self.dpy, self.visual, self.colormap, name, &col) == 0) {
            col = std.mem.zeroes(Color);
            col.color.alpha = 0xffff;
        }
        return col;
    }

    /// Shows the popup centred horizontally on the given monitor, a quarter
    /// of the way down, and grabs the keyboard and pointer.
    pub fn show(self: *Ui, mon: Rect, time: c.Time, rows: usize) bool {
        self.fonts.makeRoom();
        self.setRows(rows);
        self.width = @min(popup_width, mon.w - 2 * pad);
        const x = mon.x + @divTrunc(mon.w - self.width, 2);
        const y = mon.y + @divTrunc(mon.h, 5);
        _ = c.XMoveResizeWindow(self.dpy, self.win, x, y, @intCast(self.width), @intCast(self.height));
        self.ensureBuffer();
        _ = c.XMapRaised(self.dpy, self.win);
        self.visible = true;
        self.scroll = 0;
        self.stale = true;

        // The hotkey's own grab may still be active while the key is held,
        // so retry for up to half a second, like dmenu does.
        var grabbed = false;
        var tries: usize = 0;
        while (tries < 500) : (tries += 1) {
            if (c.XGrabKeyboard(self.dpy, self.win, c.True, c.GrabModeAsync, c.GrabModeAsync, time) == c.GrabSuccess) {
                grabbed = true;
                break;
            }
            sleepMs(1);
        }
        if (!grabbed) {
            self.hide();
            return false;
        }
        _ = c.XGrabPointer(self.dpy, self.win, c.True, c.ButtonPressMask, c.GrabModeAsync, c.GrabModeAsync, c.None, c.None, time);
        _ = c.XSetInputFocus(self.dpy, self.win, c.RevertToParent, time);
        if (self.xic != null) c.XSetICFocus(self.xic);
        return true;
    }

    /// Fits the open popup to a different number of rows.
    pub fn resize(self: *Ui, rows: usize) void {
        if (!self.visible) return;
        self.setRows(rows);
        _ = c.XResizeWindow(self.dpy, self.win, @intCast(self.width), @intCast(self.height));
        self.ensureBuffer();
        self.scroll = 0;
        self.stale = true;
    }

    fn setRows(self: *Ui, rows: usize) void {
        self.popup_rows = std.math.clamp(rows, 1, max_rows);
        self.height = 2 * pad + self.row_h + pad / 2 + @as(c_int, @intCast(self.popup_rows)) * self.row_h + 2 * border;
    }

    pub fn hide(self: *Ui) void {
        if (!self.visible) return;
        _ = c.XUngrabKeyboard(self.dpy, c.CurrentTime);
        _ = c.XUngrabPointer(self.dpy, c.CurrentTime);
        _ = c.XUnmapWindow(self.dpy, self.win);
        _ = c.XFlush(self.dpy);
        self.visible = false;
    }

    fn ensureBuffer(self: *Ui) void {
        if (self.buffer != 0) {
            c.XftDrawDestroy(self.draw);
            _ = c.XFreePixmap(self.dpy, self.buffer);
        }
        self.buffer = c.XCreatePixmap(self.dpy, self.win, @intCast(self.width), @intCast(self.height), @intCast(c.XDefaultDepth(self.dpy, self.screen)));
        self.draw = c.XftDrawCreate(self.dpy, self.buffer, self.visual, self.colormap);
    }

    /// True if a button press at root coordinates is outside the popup.
    pub fn isOutside(self: *Ui, ev: *const c.XButtonEvent) bool {
        return ev.window != self.win or ev.x < 0 or ev.y < 0 or ev.x >= self.width or ev.y >= self.height;
    }

    /// Makes the next render redraw everything.
    pub fn invalidate(self: *Ui) void {
        self.stale = true;
    }

    pub fn render(self: *Ui, prompt: []const u8, query: []const u8, rows: []const Row, shown: []const usize, selection: usize) void {
        if (!self.visible) return;
        const list_y = pad + border + self.row_h + pad / 2;
        const inner_w = self.width - 2 * border;
        const whole = self.stale;
        self.stale = false;
        if (whole) {
            self.slots = @splat(.{});
            self.fill(&self.bg, border, border, inner_w, self.height - 2 * border);
            self.fill(&self.border_c, 0, 0, self.width, border);
            self.fill(&self.border_c, 0, self.height - border, self.width, border);
            self.fill(&self.border_c, 0, 0, border, self.height);
            self.fill(&self.border_c, self.width - border, 0, border, self.height);
        } else {
            self.fill(&self.bg, border, border, inner_w, list_y - border);
        }

        // Query line.
        const ascent = self.font.*.ascent;
        var x: c_int = pad + border;
        const text_y = pad + border + row_pad + ascent;
        x += self.text(x, text_y, 1000, prompt, &self.prompt_c) + 8;
        x += self.text(x, text_y, self.width - x - pad, query, &self.fg);
        self.fill(&self.fg, x + 1, text_y - ascent, 2, ascent + self.font.*.descent);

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
            self.fill(&self.bg, border, y, inner_w, @min(self.row_h, self.height - border - y));
            switch (now.content) {
                .nothing => {},
                .no_matches => _ = self.text(pad + border, y + row_pad + ascent, self.width, "No matches", &self.dim),
                .row => |idx| self.drawRow(rows[idx], y, now.selected),
            }
        }

        if (whole) {
            self.copy(0, self.height);
        } else {
            self.copy(border, list_y - border);
            var i: usize = 0;
            while (i < max_rows) {
                const from = i;
                while (i < max_rows and changed[i]) i += 1;
                if (i > from) self.copy(list_y + @as(c_int, @intCast(from)) * self.row_h, @as(c_int, @intCast(i - from)) * self.row_h);
                if (i == from) i += 1;
            }
        }
        _ = c.XFlush(self.dpy);
    }

    fn drawRow(self: *Ui, row: Row, y: c_int, selected: bool) void {
        if (selected) self.fill(&self.sel_bg, border + pad / 2, y, self.width - 2 * border - pad, self.row_h);
        const ty = y + row_pad + self.font.*.ascent;
        if (row.heading) {
            var w = self.text(pad + border, ty, self.width, row.primary, &self.dim);
            if (row.secondary.len > 0) {
                w += 16 + self.text(pad + border + w + 16, ty, self.width, row.secondary, &self.dim);
            }
            const line_x = pad + border + w + 10;
            self.fill(&self.border_c, line_x, y + @divTrunc(self.row_h, 2), self.width - border - pad - line_x, 1);
            return;
        }
        const avail = self.width - 2 * (pad + border);
        const primary_max = if (row.secondary.len > 0) @divTrunc(avail * 2, 3) else avail;
        const used = self.text(pad + border, ty, primary_max, row.primary, &self.fg);
        if (row.secondary.len > 0) {
            const sx = pad + border + used + 16;
            _ = self.text(sx, ty, pad + border + avail - sx, row.secondary, &self.dim);
        }
    }

    /// Copies a band of the back buffer to the window.
    fn copy(self: *Ui, y: c_int, h: c_int) void {
        const gc = c.XDefaultGC(self.dpy, self.screen);
        _ = c.XSetGraphicsExposures(self.dpy, gc, c.False);
        _ = c.XCopyArea(self.dpy, self.buffer, self.win, gc, 0, y, @intCast(self.width), @intCast(h), 0, y);
    }

    /// Fills a rectangle. All the colours are opaque, so this uses a plain X
    /// fill: XftDrawRect blends, which costs the X server far more.
    fn fill(self: *Ui, col: *const Color, x: c_int, y: c_int, w: c_int, h: c_int) void {
        if (w <= 0 or h <= 0) return;
        const gc = c.XDefaultGC(self.dpy, self.screen);
        _ = c.XSetForeground(self.dpy, gc, col.pixel);
        _ = c.XFillRectangle(self.dpy, self.buffer, gc, x, y, @intCast(w), @intCast(h));
    }

    fn measure(self: *Ui, s: []const u8) c_int {
        var w: c_int = 0;
        var rest = s;
        while (self.fonts.nextRun(&rest)) |run| w += self.measureRun(run);
        return w;
    }

    fn measureRun(self: *Ui, run: Fonts.Run) c_int {
        var ext: c.XGlyphInfo = undefined;
        c.XftTextExtentsUtf8(self.dpy, run.font, run.text.ptr, @intCast(run.text.len), &ext);
        return ext.xOff;
    }

    fn drawRuns(self: *Ui, x: c_int, y: c_int, s: []const u8, col: *const Color) void {
        var run_x = x;
        var rest = s;
        while (self.fonts.nextRun(&rest)) |run| {
            // Other fonts can have taller glyphs, so keep those to their row.
            const clip = run.font != self.font;
            if (clip) {
                const band: c.XRectangle = .{ .x = 0, .y = 0, .width = @intCast(self.width), .height = @intCast(self.row_h) };
                _ = c.XftDrawSetClipRectangles(self.draw, 0, y - self.font.*.ascent - row_pad, &band, 1);
            }
            c.XftDrawStringUtf8(self.draw, col, run.font, run_x, y, run.text.ptr, @intCast(run.text.len));
            if (clip) _ = c.XftDrawSetClip(self.draw, null);
            if (rest.len > 0) run_x += self.measureRun(run);
        }
    }

    /// Draws `s`, truncated with an ellipsis to fit `max_w`. Returns the width drawn.
    fn text(self: *Ui, x: c_int, y: c_int, max_w: c_int, s: []const u8, col: *const Color) c_int {
        if (max_w <= 0 or s.len == 0) return 0;
        var w = self.measure(s);
        var len = s.len;
        var ellipsis = false;
        if (w > max_w) {
            const ell_w = self.measure("…");
            ellipsis = true;
            while (len > 0) {
                len -= 1;
                while (len > 0 and (s[len] & 0xC0) == 0x80) len -= 1;
                w = self.measure(s[0..len]);
                if (w + ell_w <= max_w) break;
            }
        }
        self.drawRuns(x, y, s[0..len], col);
        if (ellipsis) {
            self.drawRuns(x + w, y, "…", col);
            w += self.measure("…");
        }
        return w;
    }

    /// Interprets a key press, editing `query` in place.
    pub fn key(self: *Ui, ev: *c.XKeyEvent, query: *std.ArrayList(u8), gpa: std.mem.Allocator) Key {
        var buf: [64]u8 = undefined;
        var keysym: c.KeySym = 0;
        var n: c_int = 0;
        if (self.xic != null) {
            var status: c_int = 0;
            n = c.Xutf8LookupString(self.xic, ev, &buf, buf.len, &keysym, &status);
            if (status == c.XBufferOverflow) n = 0;
        } else {
            n = c.XLookupString(ev, &buf, buf.len, &keysym, null);
        }
        const state = ev.state;
        const ctrl = state & c.ControlMask != 0;
        const shift = state & c.ShiftMask != 0;

        switch (keysym) {
            c.XK_Escape => return .cancel,
            c.XK_Return, c.XK_KP_Enter => return if (shift) .accept_create else .accept,
            c.XK_Down, c.XK_Tab => return .down,
            c.XK_Page_Down, c.XK_KP_Page_Down => return .page_down,
            c.XK_Page_Up, c.XK_KP_Page_Up => return .page_up,
            c.XK_Up, c.XK_ISO_Left_Tab => return .up,
            c.XK_Right, c.XK_KP_Right => return .next_mode,
            c.XK_Left, c.XK_KP_Left => return .previous_mode,
            // On the press: the opening hotkey's release comes after the Mode opens.
            c.XK_Super_L, c.XK_Super_R => return if (shift) .previous_mode else .next_mode,
            // The hotkey again, or still held: Super has already rotated. Letters
            // still type, as Super may not be up yet when typing starts.
            c.XK_space => if (state & c.Mod4Mask != 0) return .none,
            c.XK_BackSpace => {
                if (query.items.len == 0) return .jump_mode;
                if (ctrl) {
                    deleteWord(query);
                } else {
                    deleteChar(query);
                }
                return .edited;
            },
            else => {},
        }
        if (ctrl) {
            switch (keysym) {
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
        if (n > 0 and buf[0] >= 0x20 and buf[0] != 0x7f) {
            query.appendSlice(gpa, buf[0..@intCast(n)]) catch return .none;
            return .edited;
        }
        return .none;
    }
};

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

pub const Rect = struct { x: c_int, y: c_int, w: c_int, h: c_int };

fn sleepMs(ms: c_long) void {
    var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = ms * std.time.ns_per_ms };
    _ = c.nanosleep(&ts, null);
}

/// The monitor containing the active Window's centre, else the pointer.
pub fn chooseMonitor(dpy: *c.Display, root: c.Window, active: c.Window) Rect {
    var px: c_int = 0;
    var py: c_int = 0;
    var found = false;
    if (active != 0) {
        var attrs: c.XWindowAttributes = undefined;
        if (c.XGetWindowAttributes(dpy, active, &attrs) != 0) {
            var rx: c_int = 0;
            var ry: c_int = 0;
            var child: c.Window = 0;
            if (c.XTranslateCoordinates(dpy, active, root, 0, 0, &rx, &ry, &child) != 0) {
                px = rx + @divTrunc(attrs.width, 2);
                py = ry + @divTrunc(attrs.height, 2);
                found = true;
            }
        }
    }
    if (!found) {
        var r: c.Window = 0;
        var ch: c.Window = 0;
        var wx: c_int = 0;
        var wy: c_int = 0;
        var mask: c_uint = 0;
        _ = c.XQueryPointer(dpy, root, &r, &ch, &px, &py, &wx, &wy, &mask);
    }

    var n: c_int = 0;
    const mons = c.XRRGetMonitors(dpy, root, c.True, &n);
    defer if (mons != null) c.XRRFreeMonitors(mons);
    var fallback: ?Rect = null;
    if (mons != null) {
        for (mons[0..@intCast(n)]) |m| {
            const r: Rect = .{ .x = m.x, .y = m.y, .w = m.width, .h = m.height };
            if (fallback == null or m.primary != 0) fallback = r;
            if (px >= m.x and px < m.x + m.width and py >= m.y and py < m.y + m.height) return r;
        }
    }
    if (fallback) |f| return f;
    const s = c.XDefaultScreen(dpy);
    return .{ .x = 0, .y = 0, .w = c.XDisplayWidth(dpy, s), .h = c.XDisplayHeight(dpy, s) };
}
