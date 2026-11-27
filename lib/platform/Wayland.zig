//! The Wayland platform: lib/wl (connection, surfaces, toplevels, seats) and
//! lib/present (dmabuf swapchains with explicit sync) behind the platform interface.
const Wayland = @This();
const std = @import("std");
const sys = @import("sys");
const gpu = @import("gpu");
const wl = @import("wl");
const pres = @import("present");
const platform = @import("root.zig");
const vk = gpu.vk;
const c = wl.c;
const log = std.log.scoped(.wl);

gpa: std.mem.Allocator,
loop: *sys.Loop,
display: wl.Display,

pub fn create(gpa: std.mem.Allocator, loop: *sys.Loop) !*Wayland {
    const w = try gpa.create(Wayland);
    errdefer gpa.destroy(w);
    w.* = .{ .gpa = gpa, .loop = loop, .display = undefined };
    try w.display.init(gpa);
    w.display.attach(loop);
    return w;
}

pub fn destroy(w: *Wayland) void {
    w.display.deinit(w.gpa);
    w.gpa.destroy(w);
}

pub fn flush(w: *Wayland) void {
    w.display.flush();
}

pub fn seatCount(w: *const Wayland) usize {
    return w.display.seats.items.len;
}

pub fn setCursor(w: *Wayland, input: *wl.Input, cu: platform.Cursor) void {
    input.setCursor(w.display.globals.wp_cursor_shape_manager_v1, switch (cu) {
        .hidden => null,
        .default => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT,
        .pointer => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_POINTER,
        .text => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT,
        .grab => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_GRAB,
        .grabbing => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_GRABBING,
        .ew_resize => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_EW_RESIZE,
        .ns_resize => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NS_RESIZE,
        .nwse_resize => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NWSE_RESIZE,
        .nesw_resize => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NESW_RESIZE,
        .crosshair => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_CROSSHAIR,
    });
}

/// A wl_surface we created → its owner.
fn target(s: *c.struct_wl_surface) ?*anyopaque {
    return wl.Surface.of(s).owner;
}

pub fn event(e: wl.Input.Event) platform.Event {
    return switch (e) {
        .key => |k| .{ .key = .{ .keysym = k.keysym, .codepoint = k.codepoint, .pressed = k.pressed, .repeat = k.repeat, .mods = k.mods } },
        .pointer_motion => |m| .{ .pointer_motion = .{ .target = target(m.surface), .x = m.x, .y = m.y } },
        .pointer_button => |b| .{ .pointer_button = .{ .button = b.button, .pressed = b.pressed, .mods = b.mods } },
        .pointer_axis => |a| .{ .pointer_axis = .{ .axis = a.axis, .value = a.value, .mods = a.mods } },
        .pointer_relative => |r| .{ .pointer_relative = .{ .dx = r.dx, .dy = r.dy } },
        .focus => |f| .{ .focus = .{ .target = target(f.surface), .keyboard = f.keyboard, .entered = f.entered } },
        .drop => |d| .{ .drop = .{ .target = target(d.surface), .paths = d.paths } },
        .pen => |p| .{ .pen = .{ .target = target(p.surface), .x = p.x, .y = p.y, .pressure = p.pressure, .tilt = p.tilt, .distance = p.distance, .down = p.down, .near = p.near, .eraser = p.eraser, .buttons = p.buttons } },
    };
}

// ── surfaces ──

pub const Surface = struct {
    platform: *Wayland,
    /// Owned (subsurfaces) or a window's root.
    wl: *wl.Surface,
    own: wl.Surface = undefined,
    owned: bool,
    /// Single-pixel buffer for solid content, and its colour.
    solid: ?*c.struct_wl_buffer = null,
    solid_rgba: [4]f32 = .{ -1, -1, -1, -1 },

    pub fn destroy(s: *Surface) void {
        if (s.solid) |b| c.wl_buffer_destroy(b);
        if (s.owned) {
            // The subsurface goes away with the parent's next commit.
            if (s.own.parent) |p| p.needs_commit = true;
            s.own.deinit();
            s.platform.gpa.destroy(s);
        }
    }

    pub fn setOwner(s: *Surface, owner: *anyopaque) void {
        s.wl.owner = owner;
    }
    pub fn setSize(s: *Surface, w: i32, h: i32) void {
        s.wl.setSize(w, h);
    }
    pub fn setSource(s: *Surface, rect: ?[4]f64) void {
        s.wl.setSource(rect);
    }
    pub fn setDescription(s: *Surface, p: platform.ColorParams) void {
        const desc = s.platform.display.description(p) catch |e| std.debug.panic("wl: image description: {t}", .{e});
        s.wl.setDescription(desc);
    }
    pub fn setPosition(s: *Surface, x: i32, y: i32) void {
        s.wl.setPosition(x, y);
    }
    pub fn setMode(s: *Surface, m: platform.Mode) void {
        s.wl.setMode(m);
    }
    pub fn placeAbove(s: *Surface, o: *Surface) void {
        s.wl.placeAbove(o.wl);
    }
    pub fn placeBelow(s: *Surface, o: *Surface) void {
        s.wl.placeBelow(o.wl);
    }
    pub fn touch(s: *Surface) void {
        s.wl.needs_commit = true;
    }
    pub fn stageSolid(s: *Surface, rgba: [4]f32) void {
        if (s.solid == null or !std.meta.eql(s.solid_rgba, rgba)) {
            if (s.solid) |b| c.wl_buffer_destroy(b);
            const ch = struct {
                fn f(x: f32) u32 {
                    return @intFromFloat(@round(@as(f64, std.math.clamp(x, 0, 1)) * @as(f64, std.math.maxInt(u32))));
                }
            }.f;
            s.solid = c.wp_single_pixel_buffer_manager_v1_create_u32_rgba_buffer(s.platform.display.globals.wp_single_pixel_buffer_manager_v1, ch(rgba[0]), ch(rgba[1]), ch(rgba[2]), ch(rgba[3])).?;
            s.solid_rgba = rgba;
        }
        s.wl.stageBuffer(.{ .plain = s.solid.? });
    }
    pub fn stageDetach(s: *Surface) void {
        s.wl.stageBuffer(.detach);
    }
    pub fn dirty(s: *Surface) bool {
        return s.wl.dirty();
    }
    pub fn commit(s: *Surface) ?u64 {
        return s.wl.commit();
    }
    pub fn frameWanted(s: *Surface) bool {
        return s.wl.frame_wanted;
    }
    pub fn scale120(s: *Surface) u32 {
        return s.wl.scale120;
    }
    pub fn presented(s: *Surface) ?platform.Presented {
        return s.wl.presented;
    }
    pub fn feedbackLog(s: *Surface) platform.FeedbackLog {
        return .{ .log = &s.wl.log, .total = s.wl.log_total, .dropped = s.wl.feedback_dropped };
    }
};

pub fn createSurface(w: *Wayland, parent: *Surface, mode: platform.Mode) !*Surface {
    const s = try w.gpa.create(Surface);
    s.* = .{ .platform = w, .wl = undefined, .owned = true };
    s.own.init(&w.display);
    s.wl = &s.own;
    s.own.attachTo(parent.wl, mode);
    return s;
}

// ── windows ──

pub const Window = struct {
    platform: *Wayland,
    window: wl.Window,
    root: Surface,

    pub fn destroy(w: *Window) void {
        w.root.destroy();
        w.window.deinit();
        w.platform.gpa.destroy(w);
    }
    pub fn takeConfigure(w: *Window) ?platform.Configure {
        return w.window.takeConfigure();
    }
    pub fn closeRequested(w: *const Window) bool {
        return w.window.close_requested;
    }
    pub fn takeCloseRequest(w: *Window) bool {
        return w.window.takeCloseRequest();
    }
    pub fn setTitle(w: *Window, t: [:0]const u8) void {
        w.window.setTitle(t);
    }
    pub fn setFullscreen(w: *Window, on: bool) void {
        w.window.setFullscreen(on);
    }
    pub fn setMaximized(w: *Window, on: bool) void {
        w.window.setMaximized(on);
    }
    /// With `input`'s live grab (its press still held); none: nothing to ask.
    pub fn move(w: *Window, input: *wl.Input) void {
        const serial = input.grabSerial() orelse return log.debug("move: seat has no press held", .{});
        w.window.move(input.seat, serial);
    }
    pub fn resize(w: *Window, input: *wl.Input, edge: platform.Edge) void {
        const serial = input.grabSerial() orelse return log.debug("resize: seat has no press held", .{});
        w.window.resize(input.seat, serial, edge);
    }
};

pub fn createWindow(w: *Wayland, title: [:0]const u8, width: u32, height: u32) !*Window {
    const win = try w.gpa.create(Window);
    errdefer w.gpa.destroy(win);
    win.* = .{ .platform = w, .window = undefined, .root = undefined };
    win.window.init(&w.display, title, @intCast(width), @intCast(height));
    win.root = .{ .platform = w, .wl = &win.window.root, .owned = false };
    return win;
}

// ── swapchains ──

pub const Swapchain = struct {
    platform: *Wayland,
    ctx: *const gpu.Context,
    sc: pres.Swapchain,

    pub fn orphan(s: *Swapchain) void {
        s.sc.orphan();
    }
    pub fn released(s: *Swapchain) bool {
        return s.sc.released(s.ctx);
    }
    pub fn destroyReleased(s: *Swapchain) void {
        s.sc.destroyReleased(s.ctx);
        s.platform.gpa.destroy(s);
    }
    pub fn extent(s: *Swapchain) vk.Extent2D {
        return s.sc.extent;
    }
    pub fn images(s: *Swapchain) [platform.slots]*gpu.Image {
        return s.sc.images;
    }
    pub fn ready(s: *Swapchain) bool {
        return s.sc.ready();
    }
    pub fn next(s: *Swapchain, cmd: vk.CommandBufferProxy, family: u32) !platform.Frame {
        const f = try s.sc.next(s.ctx, cmd, family);
        return .{ .slot = f.slot, .image = f.image, .wait = f.wait, .signal = f.signal };
    }
    pub fn finish(s: *Swapchain, f: platform.Frame, cmd: vk.CommandBufferProxy, family: u32) void {
        s.sc.finish(.{ .slot = f.slot, .image = f.image, .wait = f.wait, .signal = f.signal.? }, cmd, family);
    }
    pub fn present(s: *Swapchain, f: platform.Frame, timeline: *const gpu.Timeline, submitted: u64) !void {
        try s.sc.present(s.ctx, .{ .slot = f.slot, .image = f.image, .wait = f.wait, .signal = f.signal.? }, timeline, submitted);
    }
};

comptime {
    std.debug.assert(pres.Swapchain.slots == platform.slots);
    std.debug.assert(pres.Swapchain.format == platform.format);
}

pub fn createSwapchain(w: *Wayland, ctx: *const gpu.Context, drm: sys.drm.Device, surface: *Surface, ext: vk.Extent2D) !*Swapchain {
    const s = try w.gpa.create(Swapchain);
    errdefer w.gpa.destroy(s);
    s.* = .{ .platform = w, .ctx = ctx, .sc = undefined };
    try s.sc.init(w.gpa, ctx, &w.display, w.loop, drm, surface.wl, ext);
    return s;
}
