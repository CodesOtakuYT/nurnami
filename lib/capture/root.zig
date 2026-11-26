//! L2 — capture: screens and windows as GPU images (portal + PipeWire dma-bufs,
//! imported into Vulkan, zero copy).
const std = @import("std");
pub const Screen = @import("Screen.zig");

test {
    std.testing.refAllDecls(@This());
}
