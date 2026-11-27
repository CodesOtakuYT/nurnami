//! Editing: a session on a file (its cut, the player playing it, thumbnails,
//! export) and the timeline strip widget — shared by the player's edit mode and
//! the editor app.
pub const Session = @import("Session.zig");
pub const ProjectSession = @import("ProjectSession.zig");
pub const strip = @import("strip.zig");
pub const tracks = @import("tracks.zig");
pub const TextLayers = @import("TextLayers.zig");
pub const Scene = @import("Scene.zig");
pub const smart = @import("smart.zig");
pub const Export = @import("Export.zig");
pub const CameraRecorder = @import("CameraRecorder.zig");
pub const Workspace = @import("Workspace.zig");
pub const timecode = @import("timecode.zig");
pub const VectorLayers = @import("VectorLayers.zig");
pub const Exports = @import("Exports.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("scenarios.zig");
}
