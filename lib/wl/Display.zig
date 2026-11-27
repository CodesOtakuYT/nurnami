//! Wayland connection, required globals, io_uring-driven event pump.
//! Every global listed in `Globals` is required; init panics naming the missing one.
const Display = @This();
const std = @import("std");
const sys = @import("sys");
const c = @import("c");
const Input = @import("Input.zig");
const Dmabuf = @import("Dmabuf.zig");
const Output = @import("Output.zig");
const Color = @import("Color.zig");
const Surface = @import("Surface.zig");

pub const Globals = struct {
    wl_compositor: *c.struct_wl_compositor,
    wl_subcompositor: *c.struct_wl_subcompositor,
    xdg_wm_base: *c.struct_xdg_wm_base,
    wp_viewporter: *c.struct_wp_viewporter,
    zwp_linux_dmabuf_v1: *c.struct_zwp_linux_dmabuf_v1,
    wp_linux_drm_syncobj_manager_v1: *c.struct_wp_linux_drm_syncobj_manager_v1,
    wp_presentation: *c.struct_wp_presentation,
    wp_fifo_manager_v1: *c.struct_wp_fifo_manager_v1,
    wp_fractional_scale_manager_v1: *c.struct_wp_fractional_scale_manager_v1,
    wp_cursor_shape_manager_v1: *c.struct_wp_cursor_shape_manager_v1,
    wp_tearing_control_manager_v1: *c.struct_wp_tearing_control_manager_v1,
    wp_color_manager_v1: *c.struct_wp_color_manager_v1,
    wp_single_pixel_buffer_manager_v1: *c.struct_wp_single_pixel_buffer_manager_v1,
    zwp_relative_pointer_manager_v1: *c.struct_zwp_relative_pointer_manager_v1,
    zwp_pointer_constraints_v1: *c.struct_zwp_pointer_constraints_v1,
    zwp_text_input_manager_v3: *c.struct_zwp_text_input_manager_v3,
    wl_data_device_manager: *c.struct_wl_data_device_manager,
    zwp_tablet_manager_v2: *c.struct_zwp_tablet_manager_v2,
};

/// Bound version per global. Capped at what our pinned XML knows and what we use.
const versions = .{
    .wl_compositor = 6,
    .wl_subcompositor = 1,
    .xdg_wm_base = 6,
    .wp_viewporter = 1,
    .zwp_linux_dmabuf_v1 = 5,
    .wp_linux_drm_syncobj_manager_v1 = 1,
    .wp_presentation = 2,
    .wp_fifo_manager_v1 = 1,
    .wp_fractional_scale_manager_v1 = 1,
    .wp_cursor_shape_manager_v1 = 1,
    .wl_data_device_manager = 3,
    .wp_tearing_control_manager_v1 = 1,
    .wp_color_manager_v1 = 1,
    .wp_single_pixel_buffer_manager_v1 = 1,
    .zwp_relative_pointer_manager_v1 = 1,
    .zwp_pointer_constraints_v1 = 1,
    .zwp_text_input_manager_v3 = 1,
    .zwp_tablet_manager_v2 = 1,
};

display: *c.struct_wl_display,
registry: *c.struct_wl_registry,
globals: Globals,
/// Live seats (hotplug-aware; zero is a valid session).
seats: std.ArrayList(*Input) = .empty,
dmabuf: Dmabuf,
gpa: std.mem.Allocator,
/// Live outputs (hotplug-aware).
outputs: std.ArrayList(*Output) = .empty,
/// Live surfaces (they track the outputs they're on; a removed output leaves them).
surfaces: std.ArrayList(*Surface) = .empty,
/// What the compositor's color management supports (wp_color_manager_v1 events).
color: ColorCaps = .{},
/// Image descriptions (created once per distinct color space).
descriptions: Color = undefined,
/// Clock of wp_presentation timestamps (CLOCK_MONOTONIC on KDE).
presentation_clock: u32 = 0,
seen: [global_names.len]bool = @splat(false),
poll_op: sys.Op = .{ .callback = onReadable },
/// The socket was full: armed for POLLOUT, the flush retried when writable.
out_op: sys.Op = .{ .callback = onWritable },
out_polling: bool = false,
loop: ?*sys.Loop = null,
/// We hold libwayland's read intent (prepare_read) between `flush` and the fd
/// becoming readable. Never across user code: roundtrips would deadlock on it.
prepared: bool = false,
polling: bool = false,

/// In place: listeners keep a pointer to `self`.
pub fn init(self: *Display, gpa: std.mem.Allocator) !void {
    self.* = .{
        .display = c.wl_display_connect(null) orelse return error.NoWaylandDisplay,
        .registry = undefined,
        .globals = undefined,
        .dmabuf = undefined,
        .gpa = gpa,
    };
    self.registry = c.wl_display_get_registry(self.display).?;
    // The registry stays live for hotplug, so its data is `self`, never a stack value.
    _ = c.wl_registry_add_listener(self.registry, &registry_listener, self);
    roundtrip(self);
    inline for (global_names, self.seen) |name, seen| {
        if (!seen) std.debug.panic("wl: compositor lacks required global {s}", .{name});
    }
    _ = c.xdg_wm_base_add_listener(self.globals.xdg_wm_base, &wm_base_listener, null);
    _ = c.wp_presentation_add_listener(self.globals.wp_presentation, &presentation_l, self);
    _ = c.wp_color_manager_v1_add_listener(self.globals.wp_color_manager_v1, &color_l, &self.color);
    try self.dmabuf.init(gpa, self.globals.zwp_linux_dmabuf_v1);
    roundtrip(self); // seat capabilities, keymap, dmabuf default feedback, outputs
    roundtrip(self);
    Color.require(self.color);
    self.descriptions = .{ .mgr = self.globals.wp_color_manager_v1 };
}

pub fn deinit(self: *Display, gpa: std.mem.Allocator) void {
    self.descriptions.deinit(gpa);
    for (self.outputs.items) |o| o.destroy(gpa);
    self.outputs.deinit(gpa);
    std.debug.assert(self.surfaces.items.len == 0);
    self.surfaces.deinit(gpa);
    self.dmabuf.deinit(gpa);
    for (self.seats.items) |i| i.destroy(gpa);
    self.seats.deinit(gpa);
    c.wl_display_disconnect(self.display);
}

pub fn roundtrip(self: *Display) void {
    if (self.prepared) {
        c.wl_display_cancel_read(self.display);
        self.prepared = false;
    }
    if (c.wl_display_roundtrip(self.display) < 0) std.debug.panic("wl: roundtrip failed (protocol error?)", .{});
}

/// Hook the display fd into the io_uring loop. Call `flush` right before each `loop.run`.
pub fn attach(self: *Display, loop: *sys.Loop) void {
    self.loop = loop;
    for (self.seats.items) |s| self.startSeat(s, loop);
}

/// A seat's devices that need the globals and the loop: drag-and-drop, tablets.
fn startSeat(self: *Display, s: *Input, loop: *sys.Loop) void {
    s.startDataDevice(self.globals.wl_data_device_manager, self.display, loop) catch @panic("oom");
    s.startTablet(self.globals.zwp_tablet_manager_v2) catch @panic("oom");
}

/// Dispatch queued events, take the read intent, flush requests, ensure the fd poll is armed.
pub fn flush(self: *Display) void {
    if (!self.prepared) {
        while (c.wl_display_prepare_read(self.display) != 0) {
            if (c.wl_display_dispatch_pending(self.display) < 0) std.debug.panic("wl: dispatch failed (protocol error?)", .{});
        }
        self.prepared = true;
    }
    self.send();
    if (!self.polling) {
        self.loop.?.poll(&self.poll_op, c.wl_display_get_fd(self.display), std.os.linux.POLL.IN);
        self.polling = true;
    }
}

/// Write queued requests. A full socket (EAGAIN: a burst of requests — many layers,
/// a restack, a resize storm) is normal: the rest goes when the fd is writable
/// (POLLOUT through the loop). Any other error is a dead connection.
fn send(self: *Display) void {
    if (c.wl_display_flush(self.display) >= 0) return;
    const e: std.posix.E = @enumFromInt(std.c._errno().*);
    if (e != .AGAIN) std.debug.panic("wl: flush failed: {t}", .{e});
    if (!self.out_polling) {
        self.loop.?.poll(&self.out_op, c.wl_display_get_fd(self.display), std.os.linux.POLL.OUT);
        self.out_polling = true;
    }
}

fn onWritable(op: *sys.Op, res: i32) void {
    const self: *Display = @fieldParentPtr("out_op", op);
    self.out_polling = false;
    if (res < 0) std.debug.panic("wl: poll errno {d}", .{-res});
    self.send();
}

fn onReadable(op: *sys.Op, res: i32) void {
    const self: *Display = @fieldParentPtr("poll_op", op);
    self.polling = false;
    if (res < 0) std.debug.panic("wl: poll errno {d}", .{-res});
    if (self.prepared) {
        self.prepared = false;
        if (c.wl_display_read_events(self.display) < 0) std.debug.panic("wl: read_events failed", .{});
    }
    if (c.wl_display_dispatch_pending(self.display) < 0) std.debug.panic("wl: dispatch failed (protocol error?)", .{});
}

// ---- registry -------------------------------------------------------------

const global_names = @typeInfo(Globals).@"struct".field_names;

const registry_listener: c.struct_wl_registry_listener = .{ .global = onGlobal, .global_remove = onGlobalRemove };

fn onGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface: [*c]const u8, version: u32) callconv(.c) void {
    const self: *Display = @ptrCast(@alignCast(data));
    const iname = std.mem.span(iface);
    if (std.mem.eql(u8, iname, "wl_output")) {
        const o = Output.create(self.gpa, reg.?, name) catch @panic("oom");
        self.outputs.append(self.gpa, o) catch @panic("oom");
        return;
    }
    if (std.mem.eql(u8, iname, "wl_seat")) {
        if (version < 9) std.debug.panic("wl: wl_seat v{d} < required v9", .{version});
        const i = Input.create(self.gpa, reg.?, name) catch @panic("oom");
        self.seats.append(self.gpa, i) catch @panic("oom");
        // Hotplugged after startup: its drag-and-drop device starts now.
        if (self.loop) |loop| self.startSeat(i, loop);
        return;
    }
    inline for (global_names, 0..) |field, i| {
        if (std.mem.eql(u8, iname, field)) {
            const want: u32 = @field(versions, field);
            if (version < want) std.debug.panic("wl: {s} v{d} < required v{d}", .{ field, version, want });
            const interface = &@field(c, field ++ "_interface");
            @field(self.globals, field) = @ptrCast(c.wl_registry_bind(reg, name, interface, want).?);
            self.seen[i] = true;
        }
    }
}

fn onGlobalRemove(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
    const self: *Display = @ptrCast(@alignCast(data));
    for (self.outputs.items, 0..) |o, i| if (o.global == name) {
        for (self.surfaces.items) |s| s.outputGone(o.output);
        o.destroy(self.gpa);
        _ = self.outputs.swapRemove(i);
        return;
    };
    for (self.seats.items) |i| if (i.global == name) {
        i.gone = true; // the runtime drops its references, then reapSeats frees it
        return;
    };
    // Required globals never go away on a live session; if one did, every surface
    // using it is invalid — that is a crash, not a recoverable state.
}

/// Bit sets indexed by the protocol enums' values.
pub const ColorCaps = struct {
    intents: u32 = 0,
    features: u32 = 0,
    tfs: u32 = 0,
    primaries: u32 = 0,
    done: bool = false,

    pub fn has(set: u32, value: u32) bool {
        return set & (@as(u32, 1) << @intCast(value)) != 0;
    }
};

const color_l: c.struct_wp_color_manager_v1_listener = .{
    .supported_intent = struct {
        fn f(d: ?*anyopaque, _: ?*c.struct_wp_color_manager_v1, v: u32) callconv(.c) void {
            capsOf(d).intents |= @as(u32, 1) << @intCast(v);
        }
    }.f,
    .supported_feature = struct {
        fn f(d: ?*anyopaque, _: ?*c.struct_wp_color_manager_v1, v: u32) callconv(.c) void {
            capsOf(d).features |= @as(u32, 1) << @intCast(v);
        }
    }.f,
    .supported_tf_named = struct {
        fn f(d: ?*anyopaque, _: ?*c.struct_wp_color_manager_v1, v: u32) callconv(.c) void {
            capsOf(d).tfs |= @as(u32, 1) << @intCast(v);
        }
    }.f,
    .supported_primaries_named = struct {
        fn f(d: ?*anyopaque, _: ?*c.struct_wp_color_manager_v1, v: u32) callconv(.c) void {
            capsOf(d).primaries |= @as(u32, 1) << @intCast(v);
        }
    }.f,
    .done = struct {
        fn f(d: ?*anyopaque, _: ?*c.struct_wp_color_manager_v1) callconv(.c) void {
            capsOf(d).done = true;
        }
    }.f,
};

fn capsOf(d: ?*anyopaque) *ColorCaps {
    return @ptrCast(@alignCast(d));
}

const presentation_l: c.struct_wp_presentation_listener = .{ .clock_id = onClockId };

fn onClockId(data: ?*anyopaque, _: ?*c.struct_wp_presentation, clk: u32) callconv(.c) void {
    const self: *Display = @ptrCast(@alignCast(data));
    self.presentation_clock = clk;
}

/// The ready image description for `p` (see wl.Color).
pub fn description(self: *Display, p: Color.Params) !*c.struct_wp_image_description_v1 {
    return self.descriptions.description(self.gpa, self, p);
}

/// Free seats marked gone (after their users dropped references to them).
pub fn reapSeats(self: *Display) void {
    var i: usize = 0;
    while (i < self.seats.items.len) {
        const s = self.seats.items[i];
        if (s.gone) {
            s.destroy(self.gpa);
            _ = self.seats.swapRemove(i);
        } else i += 1;
    }
}

/// The Output for a wl_output proxy, if still live.
pub fn output(self: *const Display, o: *c.struct_wl_output) ?*Output {
    for (self.outputs.items) |x| if (x.output == o) return x;
    return null;
}

const wm_base_listener: c.struct_xdg_wm_base_listener = .{ .ping = onPing };

fn onPing(_: ?*anyopaque, base: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(base, serial);
}
