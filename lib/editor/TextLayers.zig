//! Text clips' pictures: each text source drawn once (GPU: glyph quads from the
//! atlas, into a canvas-sized image of premultiplied linear light, transparent
//! around the words) and composited like a decoded frame. Lines are centred, the
//! block centred in the canvas; its place, look and fades are the clip's
//! transform.
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const txt = rtm.text;
const vk = gpu.vk;
const Project = @import("timeline").Project;

const TextLayers = @This();

const Img = struct { id: gpu.ImageId, sampled: gpu.Heap.Index, extent: [2]f32 };

gpa: std.mem.Allocator,
lib: txt.Font.Library,
font_bytes: []const u8,
/// Fonts by pixel size (heap: the atlas knows them by id).
fonts: std.AutoHashMapUnmanaged(u32, *txt.Font) = .empty,
atlas: txt.Atlas,
quads: ?gpu.Quads = null,
/// Drawn pictures by text source.
images: std.AutoHashMapUnmanaged(Project.SourceId, Img) = .empty,
canvas: [2]u32,

pub fn init(gpa: std.mem.Allocator, font_bytes: []const u8, canvas: [2]u32) !TextLayers {
    return .{ .gpa = gpa, .lib = .init(), .font_bytes = font_bytes, .atlas = try .init(gpa), .canvas = canvas };
}

pub fn deinit(t: *TextLayers, ctx: *const gpu.Context, heap: *gpu.Heap) void {
    var it = t.images.valueIterator();
    while (it.next()) |m| {
        heap.release(m.sampled);
        ctx.resources.destroy(ctx, .image, m.id);
    }
    t.images.deinit(t.gpa);
    if (t.quads) |*q| q.deinit();
    t.atlas.deinit();
    var f = t.fonts.valueIterator();
    while (f.next()) |x| {
        x.*.deinit();
        t.gpa.destroy(x.*);
    }
    t.fonts.deinit(t.gpa);
    t.lib.deinit();
}

/// The size (canvas pixels) of source `src`'s words, box included, centred in
/// the canvas; null until drawn.
pub fn extent(t: *const TextLayers, src: Project.SourceId) ?[2]f32 {
    return if (t.images.get(src)) |m| m.extent else null;
}

/// Source `src`'s picture, if drawn.
pub fn image(t: *const TextLayers, src: Project.SourceId) ?gpu.Heap.Index {
    return if (t.images.get(src)) |m| m.sampled else null;
}

fn font(t: *TextLayers, size: u32) !*txt.Font {
    if (t.fonts.get(size)) |f| return f;
    const f = try t.gpa.create(txt.Font);
    errdefer t.gpa.destroy(f);
    f.* = txt.Font.init(&t.lib, t.font_bytes, size);
    try t.fonts.put(t.gpa, size, f);
    return f;
}

/// Draw text source `src` of `p` (once) on `cmd` (heap bound after). Its image is
/// readable by compute shaders once this returns.
pub fn ensure(t: *TextLayers, ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, p: *const Project, src: Project.SourceId) !void {
    if (t.images.contains(src)) return;
    const s = p.sources.items[src];
    const style = s.text.?;
    const W = t.canvas[0];
    const H = t.canvas[1];
    const id = try ctx.resources.createImage(ctx, "editor: text clip", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .color_attachment = true, .sampled = true }, .tiling = .device });
    errdefer ctx.resources.destroy(ctx, .image, id);
    const img = ctx.resources.get(.image, id);
    const sampled = try heap.image(ctx, .sampled, img.handle, img.format);
    errdefer heap.release(sampled);
    if (t.quads == null) t.quads = try gpu.Quads.init(ctx, heap);
    const q = &t.quads.?;
    const size: u32 = @intFromFloat(@max(4, @round(style.size * @as(f32, @floatFromInt(H)))));
    const f = try t.font(size);
    const lay = try txt.Layout.init(t.gpa, f, s.path, @as(f32, @floatFromInt(W)) * 0.9);
    defer lay.deinit(t.gpa);
    const wf: f32 = @floatFromInt(W);
    const top = (@as(f32, @floatFromInt(H)) - lay.height) / 2;
    var bw: f32 = 0;
    for (lay.lines) |l| bw = @max(bw, l.width);
    const pad = @as(f32, @floatFromInt(size)) * 0.4;
    if (style.box > 0) {
        try q.rect((wf - bw) / 2 - pad, top - pad, bw + 2 * pad, lay.height + 2 * pad, .{ 0, 0, 0, style.box }, pad * 0.5);
    }
    for (lay.lines) |l| {
        const x = (wf - l.width) / 2;
        for (l.runs) |r| try txt.draw.run(q, &t.atlas, f, r.run, x + r.x, top + l.baseline, style.color);
    }
    img.initBarrier(cmd, gpu.Scope.attachment_write);
    gpu.beginRendering(cmd, img.view, .{ .width = W, .height = H }, .{ 0, 0, 0, 0 });
    heap.bind(cmd);
    try q.draw(cmd, rec, .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = W, .height = H } });
    cmd.endRendering();
    gpu.barrier(cmd, gpu.Scope.attachment_write, gpu.Scope.compute_sample);
    try t.images.put(t.gpa, src, .{ .id = id, .sampled = sampled, .extent = .{ bw + 2 * pad, lay.height + 2 * pad } });
}

test "text layers: a title drawn centred, transparent around it" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var p = Project.init(gpa);
    defer p.deinit();
    const src = try p.addText("Hello", .{ .size = 0.25 });
    const W = 128;
    const H = 64;
    var tl = try TextLayers.init(gpa, @import("test_fonts").inter_regular, .{ W, H });
    defer tl.deinit(ctx, &heap);
    // Draw it, then copy it into a host-readable image through a composite.
    var comp = try rtm.media.Composite.init(ctx);
    defer comp.deinit(ctx);
    const out_id = try ctx.resources.createImage(ctx, "test: text out", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, out_id);
    const out = ctx.resources.get(.image, out_id);
    const storage = try heap.image(ctx, .storage, out.handle, out.format);
    defer heap.release(storage);
    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    try tl.ensure(ctx, &heap, &rec, cmd, &p, src);
    heap.bind(cmd);
    comp.record(ctx, cmd, &heap, &.{.{ .image = tl.image(src).? }}, storage, .{ W, H }, rtm.media.Composite.View.identity(.{ W, H }));
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    var px: [W * H][4]f16 = undefined;
    try out.readback(ctx, std.mem.sliceAsBytes(&px));
    // Ink in the middle band, none in the corners; centred left/right.
    var ink: f32 = 0;
    var left: f32 = 0;
    var right: f32 = 0;
    for (px, 0..) |q, i| {
        const v: f32 = q[0];
        ink += v;
        if (i % W < W / 2) left += v else right += v;
    }
    std.debug.print("text: ink {d:.1}, left {d:.1} right {d:.1}, corner {d:.3}\n", .{ ink, left, right, @as(f32, px[0][0]) });
    try std.testing.expect(ink > 50);
    try std.testing.expectApproxEqAbs(@as(f32, 0), px[0][0], 0.001);
    try std.testing.expect(@abs(left - right) / ink < 0.25);
}

test "text layers: the backing box is drawn behind the words" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var p = Project.init(gpa);
    defer p.deinit();
    const src = try p.addText("Hi", .{ .size = 0.25, .color = .{ 0, 0, 0, 0 }, .box = 0.6 });
    const W = 128;
    const H = 64;
    var tl = try TextLayers.init(gpa, @import("test_fonts").inter_regular, .{ W, H });
    defer tl.deinit(ctx, &heap);
    var comp = try rtm.media.Composite.init(ctx);
    defer comp.deinit(ctx);
    const out_id = try ctx.resources.createImage(ctx, "test: box out", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, out_id);
    const out = ctx.resources.get(.image, out_id);
    const storage = try heap.image(ctx, .storage, out.handle, out.format);
    defer heap.release(storage);
    // A white layer below, the (black, opaque) box over it: dark in the middle.
    const white_id = try ctx.resources.createImage(ctx, "test: white", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .sampled = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, white_id);
    const white = ctx.resources.get(.image, white_id);
    var px: [W * H][4]f16 = undefined;
    for (&px) |*q| q.* = .{ 1, 1, 1, 1 };
    try white.upload(ctx, std.mem.sliceAsBytes(&px));
    const ws = try heap.image(ctx, .sampled, white.handle, white.format);
    defer heap.release(ws);
    // Another title drawn first in the same commands (as the editor does).
    const other = try p.addText("Other", .{ .size = 0.1 });
    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    try tl.ensure(ctx, &heap, &rec, cmd, &p, other);
    try tl.ensure(ctx, &heap, &rec, cmd, &p, src);
    heap.bind(cmd);
    comp.record(ctx, cmd, &heap, &.{ .{ .image = ws }, .{ .image = tl.image(src).? } }, storage, .{ W, H }, rtm.media.Composite.View.identity(.{ W, H }));
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    try out.readback(ctx, std.mem.sliceAsBytes(&px));
    std.debug.print("box: centre {d:.3}, corner {d:.3}\n", .{ @as(f32, px[32 * W + 64][0]), @as(f32, px[0][0]) });
    try std.testing.expect(px[32 * W + 64][0] < 0.5);
    try std.testing.expect(px[0][0] > 0.9);
}
