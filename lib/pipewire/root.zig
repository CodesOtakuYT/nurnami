//! L1 — pipewire: the PipeWire loop on io_uring and connections to daemons. Audio
//! streams (`audio`) and screen capture (`capture`) build on it; it owns the one
//! PipeWire C binding they share.
const std = @import("std");
pub const c = @import("c");
pub const Context = @import("Context.zig");
pub const Core = Context.Core;
pub const pod = @import("pod.zig");

test {
    std.testing.refAllDecls(@This());
}
