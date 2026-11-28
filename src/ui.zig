//! The popup: an override-redirect window with a query line and a list,
//! drawn with Xft into a back buffer.

const std = @import("std");
const c = @import("c");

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
    up,
    down,
    page_up,
    page_down,
    accept,
    accept_create,
    cancel,
};

/// A key combo such as "Super+space" or "Super+Shift+space".
pub const Combo = struct {
    keycode: c_uint = 0,
    mods: c_uint = 0,

    pub fn parse(dpy: *c.Display, s: []const u8) Combo {
        var combo: Combo = .{};
        var it = std.mem.splitScalar(u8, s, '+');
        while (it.next()) |part| {
            if (it.peek() == null) {
                var buf: [64]u8 = undefined;
                if (part.len == 0 or part.len >= buf.len) return .{};
                @memcpy(buf[0..part.len], part);
                buf[part.len] = 0;
                var keysym = c.XStringToKeysym(@ptrCast(&buf));
                if (keysym == c.NoSymbol) {
                    buf[0] = std.ascii.toLower(buf[0]);
                    keysym = c.XStringToKeysym(@ptrCast(&buf));
                }
                if (keysym == c.NoSymbol) return .{};
                combo.keycode = c.XKeysymToKeycode(dpy, keysym);
            } else if (std.ascii.eqlIgnoreCase(part, "super") or std.ascii.eqlIgnoreCase(part, "mod4")) {
                combo.mods |= c.Mod4Mask;
            } else if (std.ascii.eqlIgnoreCase(part, "shift")) {
                combo.mods |= c.ShiftMask;
            } else if (std.ascii.eqlIgnoreCase(part, "ctrl") or std.ascii.eqlIgnoreCase(part, "control") or std.ascii.eqlIgnoreCase(part, "primary")) {
                combo.mods |= c.ControlMask;
            } else if (std.ascii.eqlIgnoreCase(part, "alt") or std.ascii.eqlIgnoreCase(part, "mod1")) {
                combo.mods |= c.Mod1Mask;
            }
        }
        return combo;
    }

    fn matches(combo: Combo, ev: *const c.XKeyEvent) bool {
        if (combo.keycode == 0) return false;
        const relevant: c_uint = c.ShiftMask | c.ControlMask | c.Mod1Mask | c.Mod4Mask;
        return ev.keycode == combo.keycode and (ev.state & relevant) == combo.mods;
    }
};

const Color = c.XftColor;

pub const Ui = struct {
    dpy: *c.Display,
    screen: c_int,
    root: c.Window,
    win: c.Window,
    visual: *c.Visual,
    colormap: c.Colormap,
    font: *c.XftFont,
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
    draw: ?*c.XftDraw = null,
    visible: bool = false,
    /// Rows the list shows at once, set when the popup opens.
    page_rows: usize = 1,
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
        const visible_rows: c_int = @intCast(std.math.clamp(rows, 1, max_rows));
        self.page_rows = @intCast(visible_rows);
        self.height = 2 * pad + self.row_h + pad / 2 + visible_rows * self.row_h + 2 * border;
        self.width = @min(popup_width, mon.w - 2 * pad);
        const x = mon.x + @divTrunc(mon.w - self.width, 2);
        const y = mon.y + @divTrunc(mon.h, 5);
        _ = c.XMoveResizeWindow(self.dpy, self.win, x, y, @intCast(self.width), @intCast(self.height));
        self.ensureBuffer();
        _ = c.XMapRaised(self.dpy, self.win);
        self.visible = true;
        self.scroll = 0;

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

    pub fn render(self: *Ui, prompt: []const u8, query: []const u8, rows: []const Row, shown: []const usize, selection: usize) void {
        if (!self.visible) return;
        const d = self.draw;
        c.XftDrawRect(d, &self.border_c, 0, 0, @intCast(self.width), @intCast(self.height));
        c.XftDrawRect(d, &self.bg, border, border, @intCast(self.width - 2 * border), @intCast(self.height - 2 * border));

        // Query line.
        const ascent = self.font.*.ascent;
        var x: c_int = pad + border;
        const text_y = pad + border + row_pad + ascent;
        x += self.text(x, text_y, 1000, prompt, &self.prompt_c) + 8;
        x += self.text(x, text_y, self.width - x - pad, query, &self.fg);
        c.XftDrawRect(d, &self.fg, x + 1, text_y - ascent, 2, @intCast(ascent + self.font.*.descent));

        // Keep the Selection in view.
        if (selection < self.scroll) self.scroll = selection;
        if (selection >= self.scroll + max_rows) self.scroll = selection + 1 - max_rows;
        if (self.scroll > shown.len) self.scroll = 0;
        // Keep a heading in view above the first entry of its section.
        if (self.scroll > 0 and rows[shown[self.scroll - 1]].heading and selection < self.scroll - 1 + max_rows) {
            self.scroll -= 1;
        }

        const list_y = pad + border + self.row_h + pad / 2;
        const end = @min(shown.len, self.scroll + max_rows);
        for (shown[self.scroll..end], self.scroll..) |idx, i| {
            const y: c_int = list_y + @as(c_int, @intCast(i - self.scroll)) * self.row_h;
            if (i == selection) {
                c.XftDrawRect(d, &self.sel_bg, border + pad / 2, y, @intCast(self.width - 2 * border - pad), @intCast(self.row_h));
            }
            const row = rows[idx];
            const ty = y + row_pad + ascent;
            if (row.heading) {
                var w = self.text(pad + border, ty, self.width, row.primary, &self.dim);
                if (row.secondary.len > 0) {
                    w += 16 + self.text(pad + border + w + 16, ty, self.width, row.secondary, &self.dim);
                }
                const line_x = pad + border + w + 10;
                const line_w = self.width - border - pad - line_x;
                if (line_w > 0) c.XftDrawRect(d, &self.border_c, line_x, y + @divTrunc(self.row_h, 2), @intCast(line_w), 1);
                continue;
            }
            const avail = self.width - 2 * (pad + border);
            const primary_max = if (row.secondary.len > 0) @divTrunc(avail * 2, 3) else avail;
            const used = self.text(pad + border, ty, primary_max, row.primary, &self.fg);
            if (row.secondary.len > 0) {
                const sx = pad + border + used + 16;
                _ = self.text(sx, ty, pad + border + avail - sx, row.secondary, &self.dim);
            }
        }
        if (shown.len == 0) {
            _ = self.text(pad + border, list_y + row_pad + ascent, self.width, "No matches", &self.dim);
        }

        const gc = c.XDefaultGC(self.dpy, self.screen);
        _ = c.XCopyArea(self.dpy, self.buffer, self.win, gc, 0, 0, @intCast(self.width), @intCast(self.height), 0, 0);
        _ = c.XFlush(self.dpy);
    }

    fn measure(self: *Ui, s: []const u8) c_int {
        if (s.len == 0) return 0;
        var ext: c.XGlyphInfo = undefined;
        c.XftTextExtentsUtf8(self.dpy, self.font, s.ptr, @intCast(s.len), &ext);
        return ext.xOff;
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
        if (len > 0) c.XftDrawStringUtf8(self.draw, col, self.font, x, y, s.ptr, @intCast(len));
        if (ellipsis) {
            c.XftDrawStringUtf8(self.draw, col, self.font, x + w, y, "…", "…".len);
            w += self.measure("…");
        }
        return w;
    }

    /// Interprets a key press, editing `query` in place.
    pub fn key(self: *Ui, ev: *c.XKeyEvent, query: *std.ArrayList(u8), gpa: std.mem.Allocator, advance: Combo) Key {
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

        if (advance.matches(ev)) return .down;

        switch (keysym) {
            c.XK_Escape => return .cancel,
            c.XK_Return, c.XK_KP_Enter => return if (shift) .accept_create else .accept,
            c.XK_Down, c.XK_Tab => return .down,
            c.XK_Page_Down, c.XK_KP_Page_Down => return .page_down,
            c.XK_Page_Up, c.XK_KP_Page_Up => return .page_up,
            c.XK_Up, c.XK_ISO_Left_Tab => return .up,
            c.XK_BackSpace => {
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
