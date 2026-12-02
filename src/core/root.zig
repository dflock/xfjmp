//! The X-free core of xfjmp: matching and history.

pub const desktop_entry = @import("desktop_entry.zig");
pub const match = @import("match.zig");
pub const WorkspaceHistory = @import("workspace_history.zig").WorkspaceHistory;
pub const WindowHistory = @import("window_history.zig").WindowHistory;
pub const WindowId = @import("window_history.zig").WindowId;

test {
    _ = desktop_entry;
    _ = match;
    _ = @import("workspace_history.zig");
    _ = @import("window_history.zig");
}
