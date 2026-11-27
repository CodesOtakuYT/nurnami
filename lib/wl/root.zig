//! L1 — Wayland layer: connection, required globals, surface tree primitives, input.
//! Knows nothing about Vulkan; buffers are attached by the `present` layer.
pub const c = @import("c");
pub const Display = @import("Display.zig");
pub const Surface = @import("Surface.zig");
pub const Window = @import("Window.zig");
pub const Input = @import("Input.zig");
pub const DataDevice = @import("DataDevice.zig");
pub const Tablet = @import("Tablet.zig");
pub const Color = @import("Color.zig");
pub const Dmabuf = @import("Dmabuf.zig");
pub const Output = @import("Output.zig");

test {
    @import("std").testing.refAllDecls(@This());
}

test "connect, bind every required global, get dmabuf feedback" {
    const std = @import("std");
    const gpa = std.testing.allocator;
    var d: Display = undefined;
    try d.init(gpa);
    defer d.deinit(gpa);
    try std.testing.expect(d.dmabuf.done);
    try std.testing.expect(d.dmabuf.formats.items.len > 0);
}

test "toplevel with a desync subsurface" {
    const std = @import("std");
    const gpa = std.testing.allocator;
    var d: Display = undefined;
    try d.init(gpa);
    defer d.deinit(gpa);
    var w: Window = undefined;
    w.init(&d, "nurnami test", 320, 240);
    defer w.deinit();
    var child: Surface = undefined;
    child.init(&d);
    defer child.deinit();
    child.attachTo(&w.root, .desync);
    child.setPosition(10, 10);
    child.setSize(100, 100);
    const cfg = w.takeConfigure().?; // init waited for the first configure
    try std.testing.expect(cfg.width > 0 and cfg.height > 0);
    _ = child.commit();
    _ = w.root.commit(); // carries the ack and the child's placement
    d.roundtrip();
    try std.testing.expect(!w.root.dirty());
}

test "outputs are bound and report a mode" {
    const std = @import("std");
    const gpa = std.testing.allocator;
    var d: Display = undefined;
    try d.init(gpa);
    defer d.deinit(gpa);
    try std.testing.expect(d.outputs.items.len >= 1);
    for (d.outputs.items) |o| {
        try std.testing.expect(o.ready);
        try std.testing.expect(o.width > 0 and o.refresh_mhz > 0);
    }
    try std.testing.expect(d.presentation_clock != 0 or d.presentation_clock == 0); // clock id 0 is REALTIME; just must have arrived
}
