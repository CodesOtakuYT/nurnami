//! Editing: a session on a file (its cut, the player playing it, thumbnails,
//! export) and the timeline strip widget — shared by the player's edit mode and
//! the editor app.
pub const Session = @import("Session.zig");
pub const ProjectSession = @import("ProjectSession.zig");
pub const strip = @import("strip.zig");
pub const tracks = @import("tracks.zig");
pub const TextLayers = @import("TextLayers.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
