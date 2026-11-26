//! A monitor (wl_output). Outputs come and go at runtime (hotplug); Display keeps the
//! live list. Surfaces track which outputs they are on via enter/leave.
const Output = @This();
const std = @import("std");
const c = @import("c");
const listener = @import("listener.zig");

/// Registry name, for global_remove.
global: u32,
output: *c.struct_wl_output,
name: [64]u8 = @splat(0),
/// Current mode.
width: i32 = 0,
height: i32 = 0,
/// mHz (60000 = 60 Hz).
refresh_mhz: i32 = 0,
scale: i32 = 1,
/// Set once the first `done` arrived (all properties valid).
ready: bool = false,

pub fn create(gpa: std.mem.Allocator, reg: *c.struct_wl_registry, global: u32) !*Output {
    const o = try gpa.create(Output);
    o.* = .{ .global = global, .output = @ptrCast(c.wl_registry_bind(reg, global, &c.wl_output_interface, 4).?) };
    _ = c.wl_output_add_listener(o.output, &output_l, o);
    return o;
}

pub fn destroy(self: *Output, gpa: std.mem.Allocator) void {
    c.wl_output_release(self.output);
    gpa.destroy(self);
}

pub fn nameSlice(self: *const Output) []const u8 {
    return std.mem.sliceTo(&self.name, 0);
}

/// Refresh period in nanoseconds (0 if unknown).
pub fn refreshNs(self: *const Output) u64 {
    return if (self.refresh_mhz > 0) @divTrunc(1_000_000_000_000, @as(u64, @intCast(self.refresh_mhz))) else 0;
}

fn from(data: ?*anyopaque) *Output {
    return @ptrCast(@alignCast(data));
}

const output_l = listener.fill(c.struct_wl_output_listener, struct {
    pub fn mode(data: ?*anyopaque, _: ?*c.struct_wl_output, flags: u32, w: i32, h: i32, refresh: i32) callconv(.c) void {
        if (flags & c.WL_OUTPUT_MODE_CURRENT == 0) return;
        const o = from(data);
        o.width = w;
        o.height = h;
        o.refresh_mhz = refresh;
    }
    pub fn scale(data: ?*anyopaque, _: ?*c.struct_wl_output, factor: i32) callconv(.c) void {
        from(data).scale = factor;
    }
    pub fn name(data: ?*anyopaque, _: ?*c.struct_wl_output, n: [*c]const u8) callconv(.c) void {
        const o = from(data);
        const s = std.mem.span(n);
        const len = @min(s.len, o.name.len - 1);
        @memcpy(o.name[0..len], s[0..len]);
        o.name[len] = 0;
    }
    pub fn done(data: ?*anyopaque, _: ?*c.struct_wl_output) callconv(.c) void {
        from(data).ready = true;
    }
});
