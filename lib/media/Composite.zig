//! Tracks stacked into one picture on the GPU (composite.comp): each layer a
//! canvas-sized image of premultiplied linear light (an off-screen view's mix,
//! transparent where its track has nothing) with a clip transform — offset,
//! scale, rotation about the canvas centre, opacity — drawn bottom → top, "over",
//! on black. The preview and export both composite through this.
const Composite = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const vk = gpu.vk;

/// Layers per pass (the push block holds them).
pub const max_layers = 5;

pub const Transform = struct {
    /// Centre offset, canvas fractions.
    x: f32 = 0,
    y: f32 = 0,
    scale: f32 = 1,
    /// Degrees, clockwise.
    rotation: f32 = 0,
    opacity: f32 = 1,
    /// The look: exposure in stops, contrast about mid-grey, saturation, colour
    /// temperature (−1 cool … 1 warm).
    brightness: f32 = 0,
    contrast: f32 = 1,
    saturation: f32 = 1,
    temperature: f32 = 0,
};

pub const Layer = struct {
    image: gpu.Heap.Index,
    xf: Transform = .{},
};

shader: gpu.Shader.Ref,

pub fn init(ctx: *const gpu.Context) !Composite {
    return .{ .shader = try gpu.Shader.create(ctx, spirv.@"composite.comp") };
}

pub fn deinit(c: *Composite, ctx: *const gpu.Context) void {
    gpu.Shader.destroy(ctx, c.shader);
}

/// Stack `layers` (bottom first, at most max_layers; their writes ordered before)
/// into the storage image `dst` of `size`. Heap bound.
pub fn record(c: *const Composite, cmd: vk.CommandBufferProxy, heap: *const gpu.Heap, layers: []const Layer, dst: gpu.Heap.Index, size: [2]u32) void {
    std.debug.assert(layers.len <= max_layers);
    const L = extern struct { tex: u32, x: f32, y: f32, scale: f32, cos_r: f32, sin_r: f32, opacity: f32, brightness: f32, contrast: f32, saturation: f32, temperature: f32 };
    var push: extern struct { size: [2]u32, dst: u32, smp: u32, count: u32, layers: [max_layers]L } = .{ .size = size, .dst = dst.slot(), .smp = heap.linear, .count = @intCast(layers.len), .layers = undefined };
    for (layers, 0..) |l, i| {
        const r = l.xf.rotation * std.math.pi / 180;
        push.layers[i] = .{ .tex = l.image.slot(), .x = l.xf.x, .y = l.xf.y, .scale = @max(0.001, l.xf.scale), .cos_r = @cos(r), .sin_r = @sin(r), .opacity = l.xf.opacity, .brightness = l.xf.brightness, .contrast = l.xf.contrast, .saturation = l.xf.saturation, .temperature = l.xf.temperature };
    }
    gpu.Shader.bindCompute(cmd, c.shader);
    gpu.Heap.push(cmd, &push);
    cmd.dispatch((size[0] + 15) / 16, (size[1] + 7) / 8, 1);
}

test "composite: a layer scaled, moved, rotated and faded over another" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var comp = try init(ctx);
    defer comp.deinit(ctx);
    const W = 64;
    const H = 32;
    // Bottom: solid red (opaque, premultiplied). Top: solid white, half size, a
    // quarter left, rotated 90°, half opaque.
    const Img = struct { id: gpu.ImageId, img: *gpu.Image, sampled: gpu.Heap.Index, storage: gpu.Heap.Index };
    var imgs: [3]Img = undefined;
    for (&imgs) |*m| {
        m.id = try ctx.resources.createImage(ctx, "test: composite", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
        m.img = ctx.resources.get(.image, m.id);
        m.sampled = try heap.image(ctx, .sampled, m.img.handle, m.img.format);
        m.storage = try heap.image(ctx, .storage, m.img.handle, m.img.format);
    }
    defer for (imgs) |m| {
        heap.release(m.sampled);
        heap.release(m.storage);
        ctx.resources.destroy(ctx, .image, m.id);
    };
    var px: [W * H][4]f16 = undefined;
    for (&px) |*q| q.* = .{ 1, 0, 0, 1 };
    try imgs[0].img.upload(ctx, std.mem.sliceAsBytes(&px));
    for (&px) |*q| q.* = .{ 1, 1, 1, 1 };
    try imgs[1].img.upload(ctx, std.mem.sliceAsBytes(&px));
    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    comp.record(cmd, &heap, &.{
        .{ .image = imgs[0].sampled },
        .{ .image = imgs[1].sampled, .xf = .{ .x = -0.25, .scale = 0.5, .rotation = 90, .opacity = 0.5 } },
    }, imgs[2].storage, .{ W, H });
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    try imgs[2].img.readback(ctx, std.mem.sliceAsBytes(&px));
    // The white layer, half size and rotated a quarter turn, covers a 16×32 box
    // centred a quarter left (x 8–24, y 0–32): white over red at half there.
    const at = struct {
        fn f(p: []const [4]f16, x: usize, y: usize) [3]f32 {
            const q = p[y * W + x];
            return .{ q[0], q[1], q[2] };
        }
    }.f;
    const inside = at(&px, 16, 16);
    const beside = at(&px, 40, 16);
    std.debug.print("composite: inside {any}, beside {any}\n", .{ inside, beside });
    try std.testing.expectApproxEqAbs(@as(f32, 1), inside[0], 0.01); // 0.5 white + 0.5 red
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), inside[1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1), beside[0], 0.01); // red only
    try std.testing.expectApproxEqAbs(@as(f32, 0), beside[1], 0.01);
}

test "composite: the look — saturation 0 is luma grey, +1 stop doubles" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var comp = try init(ctx);
    defer comp.deinit(ctx);
    const W = 8;
    const H = 8;
    const Img = struct { id: gpu.ImageId, img: *gpu.Image, sampled: gpu.Heap.Index, storage: gpu.Heap.Index };
    var imgs: [2]Img = undefined;
    for (&imgs) |*m| {
        m.id = try ctx.resources.createImage(ctx, "test: look", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
        m.img = ctx.resources.get(.image, m.id);
        m.sampled = try heap.image(ctx, .sampled, m.img.handle, m.img.format);
        m.storage = try heap.image(ctx, .storage, m.img.handle, m.img.format);
    }
    defer for (imgs) |m| {
        heap.release(m.sampled);
        heap.release(m.storage);
        ctx.resources.destroy(ctx, .image, m.id);
    };
    var px: [W * H][4]f16 = undefined;
    const Case = struct { in: [4]f16, xf: Transform, want: [3]f32 };
    for ([_]Case{
        .{ .in = .{ 1, 0, 0, 1 }, .xf = .{ .saturation = 0 }, .want = .{ 0.2126, 0.2126, 0.2126 } },
        .{ .in = .{ 0.25, 0.25, 0.25, 1 }, .xf = .{ .brightness = 1 }, .want = .{ 0.5, 0.5, 0.5 } },
    }) |cs| {
        for (&px) |*q| q.* = cs.in;
        try imgs[0].img.upload(ctx, std.mem.sliceAsBytes(&px));
        const cmd = try rec.begin(ctx);
        heap.bind(cmd);
        comp.record(cmd, &heap, &.{.{ .image = imgs[0].sampled, .xf = cs.xf }}, imgs[1].storage, .{ W, H });
        try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
        try imgs[1].img.readback(ctx, std.mem.sliceAsBytes(&px));
        const got = px[4 * W + 4];
        for (0..3) |k| try std.testing.expectApproxEqAbs(cs.want[k], @as(f32, got[k]), 0.01);
    }
}
