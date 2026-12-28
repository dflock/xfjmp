//! The popup's window on an X display: showing it, drawing in it and the keys
//! pressed in it. What to draw is up to `ui.zig`.
//!
//! It is an override-redirect window, so the window manager leaves it alone.
//! Drawing goes to a back buffer, until it is copied to the window.

const std = @import("std");
const c = @import("c");
const core = @import("core");
const sys = @import("../sys.zig");
const KeyPress = @import("../event.zig").KeyPress;
const Desktop = @import("desktop.zig").Desktop;
const Fonts = @import("fonts.zig").Fonts;

pub const Color = c.XftColor;

pub const Popup = struct {
    desktop: *Desktop,
    win: c.Window,
    visual: *c.Visual,
    colormap: c.Colormap,
    fonts: Fonts,
    xic: c.XIC,
    /// Of the main font.
    line_height: c_int,
    width: c_int = 0,
    height: c_int = 0,
    buffer: c.Pixmap = 0,
    draw: ?*c.XftDraw = null,
    visible: bool = false,
    /// What the last key press typed.
    key_text: [64]u8 = undefined,

    pub fn init(desktop: *Desktop, font_name: [:0]const u8) !Popup {
        const dpy = desktop.dpy;
        const visual = c.XDefaultVisual(dpy, desktop.screen);
        const fonts: Fonts = try .init(dpy, desktop.screen, font_name);

        var attrs: c.XSetWindowAttributes = std.mem.zeroes(c.XSetWindowAttributes);
        attrs.override_redirect = c.True;
        attrs.event_mask = c.ExposureMask | c.KeyPressMask | c.ButtonPressMask | c.FocusChangeMask;
        const win = c.XCreateWindow(dpy, desktop.root, 0, 0, 100, 100, 0, c.CopyFromParent, c.InputOutput, visual, c.CWOverrideRedirect | c.CWEventMask, &attrs);
        desktop.popup = win;

        var class_hint = c.XClassHint{ .res_name = @constCast("xfjmp"), .res_class = @constCast("Xfjmp") };
        _ = c.XSetClassHint(dpy, win, &class_hint);
        _ = c.XStoreName(dpy, win, "xfjmp");

        var xic: c.XIC = null;
        if (c.XOpenIM(dpy, null, null, null)) |xim| {
            xic = c.XCreateIC(xim, c.XNInputStyle, c.XIMPreeditNothing | c.XIMStatusNothing, c.XNClientWindow, win, c.XNFocusWindow, win, @as(?*anyopaque, null));
        }

        return .{
            .desktop = desktop,
            .win = win,
            .visual = visual,
            .colormap = c.XDefaultColormap(dpy, desktop.screen),
            .fonts = fonts,
            .xic = xic,
            .line_height = fonts.main.*.ascent + fonts.main.*.descent,
        };
    }

    pub fn deinit(self: *Popup) void {
        self.fonts.deinit();
    }

    pub fn color(self: *Popup, name: [:0]const u8) Color {
        var col: Color = undefined;
        if (c.XftColorAllocName(self.desktop.dpy, self.visual, self.colormap, name, &col) == 0) {
            col = std.mem.zeroes(Color);
            col.color.alpha = 0xffff;
        }
        return col;
    }

    /// Shows the popup and grabs the keyboard and pointer. It goes on the
    /// monitor where `near` is, centred horizontally and a fifth of the way
    /// down. It is as wide as asked, if there is space with that margin.
    pub fn show(self: *Popup, near: core.WindowId, max_width: c_int, margin: c_int, height: c_int) bool {
        const dpy = self.desktop.dpy;
        self.fonts.makeRoom();
        const mon = chooseMonitor(dpy, self.desktop.root, near);
        self.width = @min(max_width, mon.w - 2 * margin);
        self.height = height;
        const x = mon.x + @divTrunc(mon.w - self.width, 2);
        const y = mon.y + @divTrunc(mon.h, 5);
        _ = c.XMoveResizeWindow(dpy, self.win, x, y, @intCast(self.width), @intCast(self.height));
        self.ensureBuffer();
        _ = c.XMapRaised(dpy, self.win);
        self.visible = true;

        // The hotkey's own grab may still be active while the key is held,
        // so retry for up to half a second, like dmenu does.
        const grabbed = for (0..500) |_| {
            if (c.XGrabKeyboard(dpy, self.win, c.True, c.GrabModeAsync, c.GrabModeAsync, c.CurrentTime) == c.GrabSuccess) break true;
            sys.sleepMs(1);
        } else false;
        if (!grabbed) {
            self.hide();
            return false;
        }
        _ = c.XGrabPointer(dpy, self.win, c.True, c.ButtonPressMask, c.GrabModeAsync, c.GrabModeAsync, c.None, c.None, c.CurrentTime);
        _ = c.XSetInputFocus(dpy, self.win, c.RevertToParent, c.CurrentTime);
        if (self.xic != null) c.XSetICFocus(self.xic);
        return true;
    }

    /// Changes the height of the open popup.
    pub fn resize(self: *Popup, height: c_int) void {
        self.height = height;
        _ = c.XResizeWindow(self.desktop.dpy, self.win, @intCast(self.width), @intCast(self.height));
        self.ensureBuffer();
    }

    pub fn hide(self: *Popup) void {
        if (!self.visible) return;
        _ = c.XUngrabKeyboard(self.desktop.dpy, c.CurrentTime);
        _ = c.XUngrabPointer(self.desktop.dpy, c.CurrentTime);
        _ = c.XUnmapWindow(self.desktop.dpy, self.win);
        _ = c.XFlush(self.desktop.dpy);
        self.visible = false;
    }

    fn ensureBuffer(self: *Popup) void {
        if (self.buffer != 0) {
            c.XftDrawDestroy(self.draw);
            _ = c.XFreePixmap(self.desktop.dpy, self.buffer);
        }
        self.buffer = c.XCreatePixmap(self.desktop.dpy, self.win, @intCast(self.width), @intCast(self.height), @intCast(c.XDefaultDepth(self.desktop.dpy, self.desktop.screen)));
        self.draw = c.XftDrawCreate(self.desktop.dpy, self.buffer, self.visual, self.colormap);
    }

    /// True if a button press at root coordinates is outside the popup.
    pub fn isOutside(self: *Popup, ev: *const c.XButtonEvent) bool {
        return ev.window != self.win or ev.x < 0 or ev.y < 0 or ev.x >= self.width or ev.y >= self.height;
    }

    /// What a key press means in the user's keyboard layout and locale.
    pub fn keyPress(self: *Popup, ev: *c.XKeyEvent) KeyPress {
        const buf = &self.key_text;
        var sym: c.KeySym = 0;
        var n: c_int = 0;
        if (self.xic != null) {
            var status: c_int = 0;
            n = c.Xutf8LookupString(self.xic, ev, buf, buf.len, &sym, &status);
            if (status == c.XBufferOverflow) n = 0;
        } else {
            n = c.XLookupString(ev, buf, buf.len, &sym, null);
        }
        return .{
            .sym = @truncate(sym),
            .text = buf[0..@intCast(@max(n, 0))],
            .ctrl = ev.state & c.ControlMask != 0,
            .shift = ev.state & c.ShiftMask != 0,
            .super = ev.state & c.Mod4Mask != 0,
        };
    }

    // ---- drawing -------------------------------------------------------

    /// Fills a rectangle. All the colours are opaque, so this uses a plain X
    /// fill: XftDrawRect blends, which costs the X server far more.
    pub fn fill(self: *Popup, col: Color, x: c_int, y: c_int, w: c_int, h: c_int) void {
        if (w <= 0 or h <= 0) return;
        const gc = c.XDefaultGC(self.desktop.dpy, self.desktop.screen);
        _ = c.XSetForeground(self.desktop.dpy, gc, col.pixel);
        _ = c.XFillRectangle(self.desktop.dpy, self.buffer, gc, x, y, @intCast(w), @intCast(h));
    }

    /// How wide `s` is.
    pub fn measure(self: *Popup, s: []const u8) c_int {
        var w: c_int = 0;
        var rest = s;
        while (self.fonts.nextRun(&rest)) |run| w += self.measureRun(run);
        return w;
    }

    fn measureRun(self: *Popup, run: Fonts.Run) c_int {
        var ext: c.XGlyphInfo = undefined;
        c.XftTextExtentsUtf8(self.desktop.dpy, run.font, run.text.ptr, @intCast(run.text.len), &ext);
        return ext.xOff;
    }

    /// Draws `s` from `x`, in the middle of the band from `y` that is `h` high.
    pub fn text(self: *Popup, x: c_int, y: c_int, h: c_int, s: []const u8, col: Color) void {
        const baseline = y + @divTrunc(h - self.line_height, 2) + self.fonts.main.*.ascent;
        var run_x = x;
        var rest = s;
        while (self.fonts.nextRun(&rest)) |run| {
            // Other fonts can have taller glyphs, so keep those to the band.
            const clip = run.font != self.fonts.main;
            if (clip) {
                const band: c.XRectangle = .{ .x = 0, .y = 0, .width = @intCast(self.width), .height = @intCast(h) };
                _ = c.XftDrawSetClipRectangles(self.draw, 0, y, &band, 1);
            }
            c.XftDrawStringUtf8(self.draw, &col, run.font, run_x, baseline, run.text.ptr, @intCast(run.text.len));
            if (clip) _ = c.XftDrawSetClip(self.draw, null);
            if (rest.len > 0) run_x += self.measureRun(run);
        }
    }

    /// Copies a band of the back buffer to the window.
    pub fn copy(self: *Popup, y: c_int, h: c_int) void {
        const gc = c.XDefaultGC(self.desktop.dpy, self.desktop.screen);
        _ = c.XSetGraphicsExposures(self.desktop.dpy, gc, c.False);
        _ = c.XCopyArea(self.desktop.dpy, self.buffer, self.win, gc, 0, y, @intCast(self.width), @intCast(h), 0, y);
    }

    /// Sends everything drawn to the X server.
    pub fn flush(self: *Popup) void {
        _ = c.XFlush(self.desktop.dpy);
    }

    /// Waits until the X server has drawn everything.
    pub fn finishDrawing(self: *Popup) void {
        _ = c.XSync(self.desktop.dpy, c.False);
    }
};

const Rect = struct { x: c_int, y: c_int, w: c_int, h: c_int };

/// The monitor containing the active Window's centre, else the pointer.
fn chooseMonitor(dpy: *c.Display, root: c.Window, active: c.Window) Rect {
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
