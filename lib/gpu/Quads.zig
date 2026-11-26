//! Batched quads — the one 2D drawing primitive: solid and rounded rectangles,
//! images, coverage masks (glyphs), in any mix, drawn in submission order in one
//! instanced draw. Text (glyphs from the atlas), scene's Painter (rects, panels,
//! graphs) and anything 2D emit into a Quads; the owner draws it once per pass.
//!
//! Coordinates are pixels relative to the draw area (viewport = area); colors are
//! linear premultiplied (helpers take sRGB API colors). Instances live on the CPU
//! until `draw` copies them into the recorder's upload ring.
const Quads = @This();
const std = @import("std");
const vk = @import("vulkan");
const spirv = @import("spirv");
const Context = @import("Context.zig");
const Heap = @import("Heap.zig");
const Shader = @import("Shader.zig");
const Recorder = @import("Recorder.zig");
const color = @import("color.zig");

pub const Mode = enum(u32) { solid = 0, image = 1, coverage = 2 };

pub const Quad = extern struct {
    /// x, y, w, h in pixels.
    rect: [4]f32,
    /// u0, v0, u1, v1 (normalized) for image/coverage.
    uv: [4]f32 = .{ 0, 0, 1, 1 },
    /// Linear, premultiplied.
    color: [4]f32,
    /// Corner radius in pixels (0 = square).
    radius: f32 = 0,
    texture: u32 = 0,
    sampler: u32 = 0,
    mode: Mode = .solid,
};

ctx: *const Context,
heap: *Heap,
vs: vk.ShaderEXT,
fs: vk.ShaderEXT,
gpa: std.mem.Allocator,
pending: std.ArrayList(Quad) = .empty,

pub fn init(ctx: *const Context, heap: *Heap) !Quads {
    return .{
        .ctx = ctx,
        .heap = heap,
        .gpa = heap.gpa,
        .vs = try Shader.create(ctx, .vertex, spirv.@"quad.vert"),
        .fs = try Shader.create(ctx, .fragment, spirv.@"quad.frag"),
    };
}

pub fn deinit(self: *Quads) void {
    self.pending.deinit(self.gpa);
    Shader.destroy(self.ctx, self.vs);
    Shader.destroy(self.ctx, self.fs);
}

pub fn add(self: *Quads, q: Quad) !void {
    try self.pending.append(self.gpa, q);
}

/// A rectangle in an sRGB-encoded premultiplied API color, optionally rounded.
pub fn rect(self: *Quads, x: f32, y: f32, w: f32, h: f32, srgb: [4]f32, radius: f32) !void {
    if (w <= 0 or h <= 0) return;
    try self.add(.{ .rect = .{ x, y, w, h }, .color = color.srgbToLinear(srgb), .radius = radius });
}

/// Draw everything added since the last draw, in order, into `area` of the current
/// render pass (heap bound), with data from `rec`'s upload ring.
pub fn draw(self: *Quads, cmd: vk.CommandBufferProxy, rec: *Recorder, area: vk.Rect2D) !void {
    const n = self.pending.items.len;
    if (n == 0) return;
    defer self.pending.clearRetainingCapacity();
    const chunk = try rec.upload(self.ctx, n * @sizeOf(Quad), 16);
    @memcpy(chunk.mapped, std.mem.sliceAsBytes(self.pending.items));
    Shader.defaultGraphicsState(cmd, area);
    cmd.setColorBlendEnableEXT(0, &.{.true});
    Shader.bindGraphics(cmd, self.vs, self.fs);
    const Push = extern struct { quads: u64, target_size: [2]f32 };
    Heap.push(cmd, &Push{ .quads = chunk.address, .target_size = .{ @floatFromInt(area.extent.width), @floatFromInt(area.extent.height) } });
    cmd.draw(6, @intCast(n), 0, 0);
}
