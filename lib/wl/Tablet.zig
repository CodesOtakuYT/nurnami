//! A seat's drawing tablets (tablet-v2): pens and erasers with pressure, tilt and
//! hover distance — separate from wl_pointer (the compositor stops emulating the
//! pointer for a tool once a client binds the tablet seat). Each tool's events
//! arrive in groups closed by `frame`; this accumulates a group and queues one
//! `pen` event on the seat (Input.Event.pen). Tablets and pads are listed by the
//! compositor too; what we draw with is the tool.
const Tablet = @This();
const std = @import("std");
const c = @import("c");
const listener = @import("listener.zig");

/// One tool's state as of its last frame (Input.Event.pen carries a copy).
pub const Pen = struct {
    surface: *c.struct_wl_surface,
    /// Surface-local logical units.
    x: f32,
    y: f32,
    /// 0 … 1 (no pressure axis: 1 while down).
    pressure: f32,
    /// Degrees from the surface normal, toward +x / +y.
    tilt: [2]f32 = .{ 0, 0 },
    /// 0 … 1 hover distance (0 when the tool has no distance axis).
    distance: f32 = 0,
    /// Touching the surface.
    down: bool,
    /// Within detection range of the tablet (false once: the tool left).
    near: bool,
    /// This tool erases (the pen's other end, or an eraser tool).
    eraser: bool,
    /// Stylus buttons held: bit 0 the lower (BTN_STYLUS), bit 1 the upper (BTN_STYLUS2).
    buttons: u2 = 0,
    /// While down: the serial of the tip-down (a window move/resize names it).
    down_serial: ?u32 = null,
};

pub const Sink = struct {
    ctx: *anyopaque,
    pen: *const fn (ctx: *anyopaque, p: Pen) void,
};

const Tool = struct {
    owner: *Tablet,
    tool: *c.struct_zwp_tablet_tool_v2,
    eraser: bool = false,
    has_pressure: bool = false,
    surface: ?*c.struct_wl_surface = null,
    x: f32 = 0,
    y: f32 = 0,
    pressure: f32 = 0,
    tilt: [2]f32 = .{ 0, 0 },
    distance: f32 = 0,
    down: bool = false,
    down_serial: u32 = 0,
    buttons: u2 = 0,
    /// Left proximity in this frame: the frame's event says so (near = false).
    leaving: bool = false,
};

gpa: std.mem.Allocator,
seat: *c.struct_zwp_tablet_seat_v2,
sink: Sink,
tools: std.ArrayList(*Tool) = .empty,

pub fn create(gpa: std.mem.Allocator, mgr: *c.struct_zwp_tablet_manager_v2, seat: *c.struct_wl_seat, sink: Sink) !*Tablet {
    const self = try gpa.create(Tablet);
    self.* = .{ .gpa = gpa, .seat = c.zwp_tablet_manager_v2_get_tablet_seat(mgr, seat).?, .sink = sink };
    _ = c.zwp_tablet_seat_v2_add_listener(self.seat, &seat_l, self);
    return self;
}

pub fn destroy(self: *Tablet) void {
    for (self.tools.items) |t| {
        c.zwp_tablet_tool_v2_destroy(t.tool);
        self.gpa.destroy(t);
    }
    self.tools.deinit(self.gpa);
    c.zwp_tablet_seat_v2_destroy(self.seat);
    self.gpa.destroy(self);
}

fn removeTool(self: *Tablet, t: *Tool) void {
    for (self.tools.items, 0..) |x, i| if (x == t) {
        _ = self.tools.swapRemove(i);
        break;
    };
    c.zwp_tablet_tool_v2_destroy(t.tool);
    self.gpa.destroy(t);
}

const seat_l = listener.fill(c.struct_zwp_tablet_seat_v2_listener, struct {
    pub fn tool_added(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_seat_v2, tool: ?*c.struct_zwp_tablet_tool_v2) callconv(.c) void {
        const self: *Tablet = @ptrCast(@alignCast(data));
        const t = self.gpa.create(Tool) catch @panic("oom");
        t.* = .{ .owner = self, .tool = tool.? };
        self.tools.append(self.gpa, t) catch @panic("oom");
        _ = c.zwp_tablet_tool_v2_add_listener(tool, &tool_l, t);
    }
});

fn fixed(v: c.wl_fixed_t) f32 {
    return @floatCast(c.wl_fixed_to_double(v));
}

const tool_l = listener.fill(c.struct_zwp_tablet_tool_v2_listener, struct {
    fn of(data: ?*anyopaque) *Tool {
        return @ptrCast(@alignCast(data));
    }
    pub fn @"type"(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, kind: u32) callconv(.c) void {
        of(data).eraser = kind == c.ZWP_TABLET_TOOL_V2_TYPE_ERASER;
    }
    pub fn capability(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, cap: u32) callconv(.c) void {
        if (cap == c.ZWP_TABLET_TOOL_V2_CAPABILITY_PRESSURE) of(data).has_pressure = true;
    }
    pub fn removed(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2) callconv(.c) void {
        const t = of(data);
        t.owner.removeTool(t);
    }
    pub fn proximity_in(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, _: u32, _: ?*c.struct_zwp_tablet_v2, surface: ?*c.struct_wl_surface) callconv(.c) void {
        const t = of(data);
        t.surface = surface;
        t.leaving = false;
    }
    pub fn proximity_out(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2) callconv(.c) void {
        of(data).leaving = true;
    }
    pub fn down(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, serial: u32) callconv(.c) void {
        const t = of(data);
        t.down = true;
        t.down_serial = serial;
    }
    pub fn up(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2) callconv(.c) void {
        of(data).down = false;
    }
    pub fn motion(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const t = of(data);
        t.x = fixed(x);
        t.y = fixed(y);
    }
    pub fn pressure(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, p: u32) callconv(.c) void {
        of(data).pressure = @as(f32, @floatFromInt(p)) / 65535.0;
    }
    pub fn distance(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, d: u32) callconv(.c) void {
        of(data).distance = @as(f32, @floatFromInt(d)) / 65535.0;
    }
    pub fn tilt(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, tx: c.wl_fixed_t, ty: c.wl_fixed_t) callconv(.c) void {
        of(data).tilt = .{ fixed(tx), fixed(ty) };
    }
    pub fn button(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, _: u32, b: u32, state: u32) callconv(.c) void {
        const t = of(data);
        const bit: u2 = switch (b) {
            0x14b => 1, // BTN_STYLUS
            0x14c => 2, // BTN_STYLUS2
            else => return,
        };
        if (state == c.ZWP_TABLET_TOOL_V2_BUTTON_STATE_PRESSED) t.buttons |= bit else t.buttons &= ~bit;
    }
    pub fn frame(data: ?*anyopaque, _: ?*c.struct_zwp_tablet_tool_v2, _: u32) callconv(.c) void {
        const t = of(data);
        const surface = t.surface orelse return;
        t.owner.sink.pen(t.owner.sink.ctx, .{
            .surface = surface,
            .x = t.x,
            .y = t.y,
            .pressure = if (t.has_pressure) t.pressure else if (t.down) 1 else 0,
            .tilt = t.tilt,
            .distance = t.distance,
            .down = t.down and !t.leaving,
            .near = !t.leaving,
            .eraser = t.eraser,
            .buttons = t.buttons,
            .down_serial = if (t.down and !t.leaving) t.down_serial else null,
        });
        if (t.leaving) {
            t.surface = null;
            t.down = false;
            t.leaving = false;
        }
    }
});
