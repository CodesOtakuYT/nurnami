//! Draws shaped runs as instanced glyph quads sampling this device's texture of the
//! (shared) atlas through the descriptor heap. One renderer per device. Pixel-aligned, nearest sampling (glyphs are rasterized at size).
//! Instances are collected on the CPU as runs are queued; each `draw` copies exactly
//! its instances into the device's upload ring (`ctx.upload`), tagged with the
//! submission that reads them — no private per-frame buffers.
const Renderer = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const vk = gpu.vk;
const Font = @import("Font.zig");
const Atlas = @import("Atlas.zig");

pub const max_glyphs = 16384;

pub const Instance = extern struct { pos: [2]f32, size: [2]f32, uv: [2]f32, color: [4]f32 };

ctx: *const gpu.Context,
heap: *gpu.Heap,
vs: vk.ShaderEXT,
fs: vk.ShaderEXT,
sampler: u32,
/// Instances queued this frame (CPU side until `draw` uploads them).
pending: std.ArrayList(Instance) = .empty,
gpa: std.mem.Allocator,
/// The submission this frame's command buffer becomes (set by `begin`).
timeline: *const gpu.Timeline = undefined,
/// Instances queued for the current frame.
count: u32 = 0,
/// Instances already covered by a `draw` this frame (several views may draw from
/// one renderer in one command buffer; each draws only what it queued).
drawn: u32 = 0,

pub fn init(ctx: *const gpu.Context, heap: *gpu.Heap) !Renderer {
    return .{
        .ctx = ctx,
        .heap = heap,
        .gpa = heap.gpa,
        .vs = try gpu.Shader.create(ctx, .vertex, spirv.@"glyph.vert"),
        .fs = try gpu.Shader.create(ctx, .fragment, spirv.@"glyph.frag"),
        .sampler = heap.nearest,
    };
}

pub fn deinit(self: *Renderer, ctx: *const gpu.Context) void {
    self.pending.deinit(self.gpa);
    gpu.Shader.destroy(ctx, self.vs);
    gpu.Shader.destroy(ctx, self.fs);
}

/// Start a frame: once per command buffer that uses this renderer, which is
/// submitted with `timeline`'s next value (scene.ViewTarget.timeline).
pub fn begin(self: *Renderer, timeline: *const gpu.Timeline) !void {
    self.timeline = timeline;
    self.pending.clearRetainingCapacity();
    self.count = 0;
    self.drawn = 0;
}

/// Queue a shaped run with its baseline origin at (x, y) in target pixels.
pub fn run(self: *Renderer, atlas: *Atlas, font: *const Font, r: Font.Run, x: f32, y: f32, color: [4]f32) !void {
    // `color` is straight sRGB + alpha; the target is linear (coverage blends there).
    const linear: [4]f32 = .{ gpu.color.srgbDecode(color[0]), gpu.color.srgbDecode(color[1]), gpu.color.srgbDecode(color[2]), color[3] };
    for (r.glyphs) |g| {
        const e = try atlas.get(font, g.id);
        if (e.w == 0) continue;
        std.debug.assert(self.count < max_glyphs);
        try self.pending.append(self.gpa, .{
            .pos = .{ @round(x + g.x) + @as(f32, @floatFromInt(e.left)), @round(y + g.y) - @as(f32, @floatFromInt(e.top)) },
            .size = .{ @floatFromInt(e.w), @floatFromInt(e.h) },
            .uv = .{ @floatFromInt(e.x), @floatFromInt(e.y) },
            .color = linear,
        });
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
    // This draw's instances into the upload ring, read by this frame's submission.
    const mine = self.pending.items[self.drawn..self.count];
    const chunk = try self.ctx.upload.alloc(self.ctx, mine.len * @sizeOf(Instance), 16, self.timeline, self.timeline.value + 1);
    @memcpy(chunk.mapped, std.mem.sliceAsBytes(mine));
    const Push = extern struct { glyphs: u64, target_size: [2]f32, atlas: u32, sampler_index: u32 };
    gpu.Heap.push(cmd, &Push{
        .glyphs = chunk.address,
        .target_size = .{ @floatFromInt(extent.width), @floatFromInt(extent.height) },
        .atlas = @intFromEnum(tex.index),
        .sampler_index = self.sampler,
    });
    cmd.draw(6, @intCast(mine.len), 0, 0);
}
