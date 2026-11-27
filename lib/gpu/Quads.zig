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

/// solid: `color`; image: texture × color; coverage: color × texture.r;
/// gradient: `color` at the top edge easing to `color_end` at the bottom (smooth,
/// dithered against banding).
/// line: a segment from (rect.x, rect.y) to (rect.z, rect.w), `radius` = half its
/// width, round caps, antialiased at any angle.
/// shadow: a soft-edged rounded box (blur `uv[0]` px) — drop shadows.
pub const Mode = enum(u32) { solid = 0, image = 1, coverage = 2, gradient = 3, line = 4, shadow = 5 };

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
    /// Gradient end color (bottom edge), linear premultiplied.
    color_end: [4]f32 = .{ 0, 0, 0, 0 },
    /// Clip: x, y, w, h in pixels, rounded by `clip_radius` (set from the batch's
    /// current clip by `add`).
    clip: [4]f32 = no_clip,
    clip_radius: f32 = 0,
};

pub const no_clip: [4]f32 = .{ -1e9, -1e9, 2e9, 2e9 };

/// The clip quads get stamped with (see pushClip).
pub const Clip = struct { rect: [4]f32 = no_clip, radius: f32 = 0 };

ctx: *const Context,
heap: *Heap,
vs: Shader.Ref,
fs: Shader.Ref,
gpa: std.mem.Allocator,
pending: std.ArrayList(Quad) = .empty,
clip: Clip = .{},

pub fn init(ctx: *const Context, heap: *Heap) !Quads {
    const g = try Shader.createGraphics(ctx, spirv.@"quad.vert", spirv.@"quad.frag");
    return .{ .ctx = ctx, .heap = heap, .gpa = heap.gpa, .vs = g.vs, .fs = g.fs };
}

pub fn deinit(self: *Quads) void {
    self.pending.deinit(self.gpa);
    Shader.destroy(self.ctx, self.vs);
    Shader.destroy(self.ctx, self.fs);
}

pub fn add(self: *Quads, q: Quad) !void {
    var c = q;
    c.clip = self.clip.rect;
    c.clip_radius = self.clip.radius;
    try self.pending.append(self.gpa, c);
}

/// Clip everything added from now on to `rect` (pixels), intersected with the
/// current clip, with rounded corners; returns the previous clip for `popClip`.
pub fn pushClip(self: *Quads, r: [4]f32, radius: f32) Clip {
    const prev = self.clip;
    const a = prev.rect;
    const x0 = @max(a[0], r[0]);
    const y0 = @max(a[1], r[1]);
    const x1 = @min(a[0] + a[2], r[0] + r[2]);
    const y1 = @min(a[1] + a[3], r[1] + r[3]);
    self.clip = .{ .rect = .{ x0, y0, @max(0, x1 - x0), @max(0, y1 - y0) }, .radius = radius };
    return prev;
}

pub fn popClip(self: *Quads, prev: Clip) void {
    self.clip = prev;
}

/// A rectangle in an sRGB-encoded premultiplied API color, optionally rounded.
pub fn rect(self: *Quads, x: f32, y: f32, w: f32, h: f32, srgb: [4]f32, radius: f32) !void {
    if (w <= 0 or h <= 0) return;
    try self.add(.{ .rect = .{ x, y, w, h }, .color = color.srgbToLinear(srgb), .radius = radius });
}

/// A drop shadow of the rounded box (x, y, w, h, `radius`), its edge softened over
/// `blur` pixels (the quad grows by `blur` on every side).
pub fn shadow(self: *Quads, x: f32, y: f32, w: f32, h: f32, radius: f32, blur: f32, srgb: [4]f32) !void {
    try self.add(.{ .rect = .{ x - blur, y - blur, w + 2 * blur, h + 2 * blur }, .uv = .{ blur, 0, blur, 0 }, .color = color.srgbToLinear(srgb), .radius = radius, .mode = .shadow });
}

/// A line segment `width` pixels wide with round caps (color as for `rect`).
pub fn line(self: *Quads, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, srgb: [4]f32) !void {
    try self.add(.{ .rect = .{ x0, y0, x1, y1 }, .color = color.srgbToLinear(srgb), .radius = width / 2, .mode = .line });
}

/// A vertical gradient (colors as for `rect`): `top` at the top edge easing to
/// `bottom` at the bottom edge.
pub fn gradient(self: *Quads, x: f32, y: f32, w: f32, h: f32, top: [4]f32, bottom: [4]f32) !void {
    try self.add(.{ .rect = .{ x, y, w, h }, .color = color.srgbToLinear(top), .color_end = color.srgbToLinear(bottom), .mode = .gradient });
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
    Shader.bindGraphics(cmd, .{ .vs = self.vs, .fs = self.fs });
    const Push = extern struct { quads: u64, target_size: [2]f32, origin: [2]f32 };
    Heap.push(cmd, &Push{ .quads = chunk.address, .target_size = .{ @floatFromInt(area.extent.width), @floatFromInt(area.extent.height) }, .origin = .{ @floatFromInt(area.offset.x), @floatFromInt(area.offset.y) } });
    cmd.draw(6, @intCast(n), 0, 0);
}
