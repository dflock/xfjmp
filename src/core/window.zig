//! What xfjmp knows about a Window.

/// Unique among the Windows that are open.
pub const WindowId = u32;

pub const Window = struct {
    id: WindowId,
    title: []const u8,
    /// The name of the program it belongs to.
    app: []const u8,
    /// 0-based Workspace index, or `sticky`.
    workspace: u32,

    /// Marks a Window that is on every Workspace.
    pub const sticky: u32 = 0xFFFF_FFFF;
};
