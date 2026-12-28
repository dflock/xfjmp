//! Turns X events into the daemon's own.

const c = @import("c");
const Event = @import("../event.zig").Event;
const Desktop = @import("desktop.zig").Desktop;
const Popup = @import("popup.zig").Popup;

/// The next event that matters to the daemon, or null once there are none
/// waiting. Actions on the desktop until the next call count as the user's
/// response to it.
pub fn next(desktop: *Desktop, popup: *Popup) ?Event {
    desktop.event_time = c.CurrentTime;
    while (c.XPending(desktop.dpy) > 0) {
        var ev: c.XEvent = undefined;
        _ = c.XNextEvent(desktop.dpy, &ev);
        if (c.XFilterEvent(&ev, c.None) != 0) continue;
        const event: ?Event = switch (ev.type) {
            c.PropertyNotify => if (ev.xproperty.window == desktop.root) desktop.propertyChanged(ev.xproperty.atom) else null,
            c.KeyPress => blk: {
                desktop.event_time = ev.xkey.time;
                break :blk .{ .key = popup.keyPress(&ev.xkey) };
            },
            c.Expose => if (ev.xexpose.count == 0) .redraw else null,
            c.ButtonPress => if (popup.isOutside(&ev.xbutton)) .dismissed else null,
            c.FocusOut => if (ev.xfocus.mode == c.NotifyNormal and ev.xfocus.detail != c.NotifyInferior) .dismissed else null,
            else => null,
        };
        if (event) |e| return e;
    }
    return null;
}
