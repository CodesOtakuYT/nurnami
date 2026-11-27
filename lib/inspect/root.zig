//! L6 — inspect: the debug overlay for a runtime.Player and the GPU (playback
//! pipeline, A/V sync, graphs, memory, shaders, a frame capture), composed with
//! lib/ui — any app playing media shows it.
pub const Debug = @import("Debug.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
