//! Text into a `gpu.Quads`: each glyph of a shaped run is a coverage quad sampling
//! the atlas (the device's texture of it). Positions are pixels relative to the draw
//! area, the run's baseline origin at (x, y). Colors are straight sRGB + alpha.
const std = @import("std");
const gpu = @import("gpu");
const Font = @import("Font.zig");
const Atlas = @import("Atlas.zig");
const Layout = @import("Layout.zig");

pub fn run(quads: *gpu.Quads, atlas: *Atlas, font: *const Font, r: Font.Run, x: f32, y: f32, color: [4]f32) !void {
    // Coverage blends in linear light: premultiplied linear color, × coverage.
    const a = color[3];
    const linear: [4]f32 = .{ gpu.color.srgbDecode(color[0]) * a, gpu.color.srgbDecode(color[1]) * a, gpu.color.srgbDecode(color[2]) * a, a };
    const tex = try atlas.texture(quads.ctx, quads.heap);
    const s: f32 = @floatFromInt(Atlas.size);
    for (r.glyphs) |g| {
        const e = try atlas.get(font, g.id);
        if (e.w == 0) continue;
        const u: f32 = @floatFromInt(e.x);
        const v: f32 = @floatFromInt(e.y);
        const w: f32 = @floatFromInt(e.w);
        const h: f32 = @floatFromInt(e.h);
        try quads.add(.{
            .rect = .{ @round(x + g.x) + @as(f32, @floatFromInt(e.left)), @round(y + g.y) - @as(f32, @floatFromInt(e.top)), w, h },
            .uv = .{ u / s, v / s, (u + w) / s, (v + h) / s },
            .color = linear,
            .texture = @intFromEnum(tex.index),
            .sampler = quads.heap.nearest, // glyphs are rasterized at size: pixel-exact
            .mode = .coverage,
        });
    }
    // Glyphs added during the run may be new: bring the device texture up to date.
    _ = try atlas.texture(quads.ctx, quads.heap);
}

/// A laid-out paragraph with its top-left at (x, y).
pub fn layout(quads: *gpu.Quads, atlas: *Atlas, font: *const Font, l: Layout, x: f32, y: f32, color: [4]f32) !void {
    for (l.lines) |line| {
        for (line.runs) |p| try run(quads, atlas, font, p.run, x + p.x, y + line.baseline, color);
    }
}
