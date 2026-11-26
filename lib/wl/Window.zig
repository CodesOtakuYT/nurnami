//! xdg_toplevel on a root Surface, server-side decorations.
//! Children are plain Surfaces attached with `Surface.attachTo(&window.root)`.
const Window = @This();
const std = @import("std");
const c = @import("c");
const Display = @import("Display.zig");
const Surface = @import("Surface.zig");
const listener = @import("listener.zig");

root: Surface,
xdg_surface: *c.struct_xdg_surface,
toplevel: *c.struct_xdg_toplevel,
decoration: *c.struct_zxdg_toplevel_decoration_v1,
/// Logical size from the last configure (0 = we choose).
width: i32,
height: i32,
configured: bool = false,
/// Set by configure; cleared by the owner after it resizes its buffers.
resized: bool = false,
close_requested: bool = false,

/// In place. Blocks (roundtrips) until the first configure arrives.
pub fn init(self: *Window, d: *Display, title: [:0]const u8, width: i32, height: i32) void {
    self.root.init(d);
    self.* = .{
        .root = self.root,
        .xdg_surface = c.xdg_wm_base_get_xdg_surface(d.globals.xdg_wm_base, self.root.surface).?,
        .toplevel = undefined,
        .decoration = undefined,
        .width = width,
        .height = height,
    };
    _ = c.xdg_surface_add_listener(self.xdg_surface, &xdg_surface_l, self);
    self.toplevel = c.xdg_surface_get_toplevel(self.xdg_surface).?;
    _ = c.xdg_toplevel_add_listener(self.toplevel, &toplevel_l, self);
    c.xdg_toplevel_set_title(self.toplevel, title);
    c.xdg_toplevel_set_app_id(self.toplevel, "nurnami");
    self.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(d.globals.zxdg_decoration_manager_v1, self.toplevel).?;
    c.zxdg_toplevel_decoration_v1_set_mode(self.decoration, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    self.root.commit();
    while (!self.configured) d.roundtrip();
}

pub fn setFullscreen(self: *Window, on: bool) void {
    if (on) c.xdg_toplevel_set_fullscreen(self.toplevel, null) else c.xdg_toplevel_unset_fullscreen(self.toplevel);
}

pub fn setTitle(self: *Window, title: [:0]const u8) void {
    c.xdg_toplevel_set_title(self.toplevel, title);
}

pub fn deinit(self: *Window) void {
    c.zxdg_toplevel_decoration_v1_destroy(self.decoration);
    c.xdg_toplevel_destroy(self.toplevel);
    c.xdg_surface_destroy(self.xdg_surface);
    self.root.deinit();
}

fn from(data: ?*anyopaque) *Window {
    return @ptrCast(@alignCast(data));
}

const xdg_surface_l = listener.fill(c.struct_xdg_surface_listener, struct {
    pub fn configure(data: ?*anyopaque, s: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
        c.xdg_surface_ack_configure(s, serial);
        from(data).configured = true;
    }
});

const toplevel_l = listener.fill(c.struct_xdg_toplevel_listener, struct {
    pub fn configure(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, w: i32, h: i32, _: [*c]c.struct_wl_array) callconv(.c) void {
        const self = from(data);
        if (w > 0 and h > 0 and (w != self.width or h != self.height)) {
            self.width = w;
            self.height = h;
            self.resized = true;
        }
    }
    pub fn close(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
        from(data).close_requested = true;
    }
});
