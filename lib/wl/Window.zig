//! xdg_toplevel on a root Surface. Decorations are the client's (drawn by the
//! app's shell: not every compositor offers server-side ones — GNOME doesn't);
//! moving, resizing, maximizing and minimizing are asked for here.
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
/// Configure state machine. xdg_toplevel.configure fills `incoming`; the closing
/// xdg_surface.configure (serial) turns it into `pending`. The owner then applies
/// `pending` to its content and acks the serial *in the commit that shows it*
/// (`Surface.stageAck`) — the compositor never sees an ack for a size we don't have.
incoming: Configure = .{},
pending: ?Configure = null,
/// Size the window last had while floating (not maximized/fullscreen/tiled): what a
/// 0×0 configure ("client chooses", e.g. dragging out of maximized) resolves to.
floating: [2]i32 = .{ 0, 0 },
close_requested: bool = false,

pub const Configure = struct {
    serial: u32 = 0,
    /// Logical size to use (0×0 from the compositor already resolved).
    width: i32 = 0,
    height: i32 = 0,
    /// Maximized/fullscreen/tiled: the compositor dictates the size.
    constrained: bool = false,
    fullscreen: bool = false,
    maximized: bool = false,
};

/// A window edge or corner (xdg_toplevel.resize_edge).
pub const Edge = enum(u32) { top = 1, bottom = 2, left = 4, top_left = 5, bottom_left = 6, right = 8, top_right = 9, bottom_right = 10 };

/// In place. Blocks (roundtrips) until the first configure arrives (left pending for
/// the owner to apply and ack).
pub fn init(self: *Window, d: *Display, title: [:0]const u8, width: i32, height: i32) void {
    self.root.init(d);
    self.* = .{
        .root = self.root,
        .xdg_surface = c.xdg_wm_base_get_xdg_surface(d.globals.xdg_wm_base, self.root.surface).?,
        .toplevel = undefined,
        .floating = .{ width, height },
    };
    _ = c.xdg_surface_add_listener(self.xdg_surface, &xdg_surface_l, self);
    self.root.xdg = self.xdg_surface;
    self.toplevel = c.xdg_surface_get_toplevel(self.xdg_surface).?;
    _ = c.xdg_toplevel_add_listener(self.toplevel, &toplevel_l, self);
    c.xdg_toplevel_set_title(self.toplevel, title);
    c.xdg_toplevel_set_app_id(self.toplevel, "nurnami");
    _ = self.root.commit(); // initial commit, no buffer: asks for the first configure
    while (self.pending == null) d.roundtrip();
}

/// A close asked for since the last call (cleared: declining it is allowed).
pub fn takeCloseRequest(self: *Window) bool {
    defer self.close_requested = false;
    return self.close_requested;
}

pub fn setFullscreen(self: *Window, on: bool) void {
    if (on) c.xdg_toplevel_set_fullscreen(self.toplevel, null) else c.xdg_toplevel_unset_fullscreen(self.toplevel);
}

/// Move with the pointer (from the press `serial` on `seat`): the compositor drags.
pub fn move(self: *Window, seat: *c.struct_wl_seat, serial: u32) void {
    c.xdg_toplevel_move(self.toplevel, seat, serial);
}

pub fn resize(self: *Window, seat: *c.struct_wl_seat, serial: u32, edge: Edge) void {
    c.xdg_toplevel_resize(self.toplevel, seat, serial, @intFromEnum(edge));
}

pub fn setMaximized(self: *Window, on: bool) void {
    if (on) c.xdg_toplevel_set_maximized(self.toplevel) else c.xdg_toplevel_unset_maximized(self.toplevel);
}

pub fn minimize(self: *Window) void {
    c.xdg_toplevel_set_minimized(self.toplevel);
}

pub fn setTitle(self: *Window, title: [:0]const u8) void {
    c.xdg_toplevel_set_title(self.toplevel, title);
}

pub fn deinit(self: *Window) void {
    c.xdg_toplevel_destroy(self.toplevel);
    c.xdg_surface_destroy(self.xdg_surface);
    self.root.deinit();
}

fn from(data: ?*anyopaque) *Window {
    return @ptrCast(@alignCast(data));
}

const xdg_surface_l = listener.fill(c.struct_xdg_surface_listener, struct {
    pub fn configure(data: ?*anyopaque, _: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
        const self = from(data);
        var cfg = self.incoming;
        cfg.serial = serial;
        self.pending = cfg; // a newer configure supersedes an unapplied one
    }
});

const toplevel_l = listener.fill(c.struct_xdg_toplevel_listener, struct {
    pub fn configure(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, w: i32, h: i32, states: [*c]c.struct_wl_array) callconv(.c) void {
        const self = from(data);
        var cfg: Configure = .{};
        const st: [*]const u32 = @ptrCast(@alignCast(states.*.data));
        for (st[0 .. states.*.size / 4]) |s| switch (s) {
            c.XDG_TOPLEVEL_STATE_FULLSCREEN => {
                cfg.fullscreen = true;
                cfg.constrained = true;
            },
            c.XDG_TOPLEVEL_STATE_MAXIMIZED => {
                cfg.maximized = true;
                cfg.constrained = true;
            },
            c.XDG_TOPLEVEL_STATE_TILED_LEFT, c.XDG_TOPLEVEL_STATE_TILED_RIGHT, c.XDG_TOPLEVEL_STATE_TILED_TOP, c.XDG_TOPLEVEL_STATE_TILED_BOTTOM => cfg.constrained = true,
            else => {},
        };
        // 0 = we choose: the floating size.
        cfg.width = if (w > 0) w else self.floating[0];
        cfg.height = if (h > 0) h else self.floating[1];
        if (!cfg.constrained) self.floating = .{ cfg.width, cfg.height };
        std.log.scoped(.wl).debug("configure {d}x{d} → {d}x{d} constrained={}", .{ w, h, cfg.width, cfg.height, cfg.constrained });
        self.incoming = cfg;
    }
    pub fn close(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
        from(data).close_requested = true;
    }
});

/// The configure to apply now (cleared): the owner resizes its content to it. The
/// ack and the matching window geometry go out with the root's next commit.
pub fn takeConfigure(self: *Window) ?Configure {
    const cfg = self.pending orelse return null;
    self.pending = null;
    self.root.setGeometry(0, 0, cfg.width, cfg.height);
    self.root.stageAck(self.xdg_surface, cfg.serial);
    return cfg;
}
