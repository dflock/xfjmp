//! The X-free core of xfjmp: matching and history.

pub const desktop_entry = @import("desktop_entry.zig");
pub const match = @import("match.zig");
pub const AppHistory = @import("app_history.zig").AppHistory;
pub const WorkspaceHistory = @import("workspace_history.zig").WorkspaceHistory;
pub const WindowHistory = @import("window_history.zig").WindowHistory;
pub const Window = @import("window.zig").Window;
pub const WindowId = @import("window.zig").WindowId;

test {
    _ = desktop_entry;
    _ = match;
    _ = @import("app_history.zig");
    _ = @import("workspace_history.zig");
    _ = @import("window_history.zig");
}
