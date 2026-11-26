//! Draws shaped runs as instanced glyph quads sampling this device's texture of the
//! (shared) atlas through the descriptor heap. One renderer per device. Pixel-aligned, nearest sampling (glyphs are rasterized at size).
//! Instance data lives in `frames` ring buffers (device-local, host-visible); each
//! remembers the timeline value of the submission that last read it, and `begin`
//! waits for exactly that before rewriting it (no assumption about how many command
//! buffers the recorder keeps in flight).
const Renderer = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const vk = gpu.vk;
const Font = @import("Font.zig");
const Atlas = @import("Atlas.zig");

pub const frames = 3;
pub const max_glyphs = 16384;

pub const Instance = extern struct { pos: [2]f32, size: [2]f32, uv: [2]f32, color: [4]f32 };

ctx: *const gpu.Context,
heap: *gpu.Heap,
vs: vk.ShaderEXT,
fs: vk.ShaderEXT,
sampler: u32,
ring: [frames]gpu.Buffer,
frame: usize = 0,
/// Timeline value of the submission that last used each ring buffer.
used_at: [frames]u64 = @splat(0),
/// Instances queued for the current frame.
count: u32 = 0,
/// Instances already covered by a `draw` this frame (several views may draw from
/// one renderer in one command buffer; each draws only what it queued).
drawn: u32 = 0,

pub fn init(ctx: *const gpu.Context, heap: *gpu.Heap) !Renderer {
    var self: Renderer = .{
        .ctx = ctx,
        .heap = heap,
        .vs = try gpu.Shader.create(ctx, .vertex, spirv.@"glyph.vert"),
        .fs = try gpu.Shader.create(ctx, .fragment, spirv.@"glyph.frag"),
        .sampler = heap.nearest,
        .ring = undefined,
    };
    for (&self.ring) |*b| b.* = try gpu.Buffer.init(ctx, max_glyphs * @sizeOf(Instance), .{ .storage_buffer = true });
    return self;
}

pub fn deinit(self: *Renderer, ctx: *const gpu.Context) void {
    for (&self.ring) |*b| b.deinit(ctx);
    gpu.Shader.destroy(ctx, self.vs);
    gpu.Shader.destroy(ctx, self.fs);
}

/// Start a frame: once per command buffer that uses this renderer, which is
/// submitted with `timeline`'s next value (scene.ViewTarget.timeline).
pub fn begin(self: *Renderer, timeline: *const gpu.Timeline) !void {
    self.frame = (self.frame + 1) % frames;
    try timeline.wait(self.ctx, self.used_at[self.frame]);
    self.used_at[self.frame] = timeline.value + 1;
    self.count = 0;
    self.drawn = 0;
}

/// Queue a shaped run with its baseline origin at (x, y) in target pixels.
pub fn run(self: *Renderer, atlas: *Atlas, font: *const Font, r: Font.Run, x: f32, y: f32, color: [4]f32) !void {
    const out = self.ring[self.frame].slice(Instance);
    // `color` is straight sRGB + alpha; the target is linear (coverage blends there).
    const linear: [4]f32 = .{ gpu.color.srgbDecode(color[0]), gpu.color.srgbDecode(color[1]), gpu.color.srgbDecode(color[2]), color[3] };
    for (r.glyphs) |g| {
        const e = try atlas.get(font, g.id);
        if (e.w == 0) continue;
        std.debug.assert(self.count < max_glyphs);
        out[self.count] = .{
            .pos = .{ @round(x + g.x) + @as(f32, @floatFromInt(e.left)), @round(y + g.y) - @as(f32, @floatFromInt(e.top)) },
            .size = .{ @floatFromInt(e.w), @floatFromInt(e.h) },
            .uv = .{ @floatFromInt(e.x), @floatFromInt(e.y) },
            .color = linear,
        };
        self.count += 1;
    }
}

/// Queue a laid-out paragraph with its top-left at (x, y).
pub fn layout(self: *Renderer, atlas: *Atlas, font: *const Font, l: @import("Layout.zig"), x: f32, y: f32, color: [4]f32) !void {
    for (l.lines) |line| {
        for (line.runs) |p| try self.run(atlas, font, p.run, x + p.x, y + line.baseline, color);
    }
}

/// Record the draw for everything queued, in `area` of the render target (glyph
/// positions are relative to the area's top-left). Must be inside dynamic rendering
/// with the heap bound.
pub fn draw(self: *Renderer, cmd: vk.CommandBufferProxy, atlas: *Atlas, area: vk.Rect2D) !void {
    if (self.count == self.drawn) return;
    const tex = try atlas.texture(self.ctx, self.heap);
    defer self.drawn = self.count;
    const extent = area.extent;
    gpu.Shader.defaultGraphicsState(cmd, area);
    cmd.setColorBlendEnableEXT(0, &.{.true});
    gpu.Shader.bindGraphics(cmd, self.vs, self.fs);
    const Push = extern struct { glyphs: u64, target_size: [2]f32, atlas: u32, sampler_index: u32 };
    gpu.Heap.push(cmd, &Push{
        .glyphs = self.ring[self.frame].address,
        .target_size = .{ @floatFromInt(extent.width), @floatFromInt(extent.height) },
        .atlas = @intFromEnum(tex.index),
        .sampler_index = self.sampler,
    });
    cmd.draw(6, self.count - self.drawn, 0, self.drawn);
}
