//! What the desktop and the popup tell the daemon. Nothing here depends on
//! X; `x11/events.zig` makes these from X events.

const core = @import("core");

pub const Event = union(enum) {
    /// The user went to another Workspace.
    workspace_switched,
    /// Workspaces were added, removed, renamed or swapped.
    workspaces_changed,
    window_focused: core.WindowId,
    /// Windows opened or closed.
    windows_changed,

    // About the popup:
    key: KeyPress,
    /// What it shows was lost, and must be drawn again.
    redraw,
    /// The user clicked elsewhere, or it lost the focus.
    dismissed,
};

pub const KeyPress = struct {
    /// A keysym: the `XK_` numbers. Wayland programs use the same ones.
    sym: u32,
    /// What it types, if anything. Valid until the next event.
    text: []const u8 = "",
    ctrl: bool = false,
    shift: bool = false,
    super: bool = false,
};
