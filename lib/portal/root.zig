//! L2 — portal: xdg-desktop-portal over `dbus`. Desktop services a sandboxed or
//! Wayland client must ask for (screen capture now; more portals as needed).
const std = @import("std");
pub const ScreenCast = @import("ScreenCast.zig");

test {
    std.testing.refAllDecls(@This());
}
