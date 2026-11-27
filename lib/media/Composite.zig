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

/// Layers per composite.
pub const max_layers = 64;

pub const Transform = struct {
    /// The layer is already drawn where it shows in this output (a vector
    /// drawing made for it: its transform, the camera and the view applied
    /// when it was drawn): taken pixel for pixel; its look still applies.
    baked: bool = false,
    /// Centre offset, canvas fractions.
    x: f32 = 0,
    y: f32 = 0,
    scale: f32 = 1,
    /// Width and height factors on top of `scale`.
    stretch_x: f32 = 1,
    stretch_y: f32 = 1,
    /// Degrees, clockwise.
    rotation: f32 = 0,
    opacity: f32 = 1,
    /// The look: exposure in stops, contrast about mid-grey, saturation, colour
    /// temperature (−1 cool … 1 warm).
    brightness: f32 = 0,
    contrast: f32 = 1,
    saturation: f32 = 1,
    temperature: f32 = 0,
    /// Blur radius, a fraction of the canvas height, in the scene (0: sharp): the
    /// same in every output — it grows with the camera's and the view's zoom,
    /// not with the layer's own scale or stretch.
    blur: f32 = 0,
    /// A focus region (canvas fractions about the centre; off while its width is
    /// 0): inside stays as is; outside is blurred by `focus_blur` and darkened
    /// by `focus_dim`, over a soft edge `focus_feather` wide; `focus_round` 0 is
    /// a rectangle, 1 an ellipse.
    focus_x: f32 = 0,
    focus_y: f32 = 0,
    focus_w: f32 = 0,
    focus_h: f32 = 0,
    focus_feather: f32 = 0.05,
    focus_round: f32 = 1,
    focus_dim: f32 = 0.6,
    focus_blur: f32 = 0.01,
};

pub const Layer = struct {
    image: gpu.Heap.Index,
    xf: Transform = .{},
};

/// How the canvas is seen: the canvas point at the output's centre, output pixels
/// per canvas pixel, and how much of a layer shows outside the canvas (0: none).
pub const View = struct {
    canvas: [2]u32,
    centre: [2]f32,
    zoom: f32 = 1,
    outside: f32 = 0,
    /// The virtual camera (in the frame: what it shows): where it looks (canvas
    /// fractions from the centre), its zoom and roll (degrees).
    camera: Camera = .{},

    /// The canvas exactly filling an output of its size (export, a held copy).
    pub fn identity(canvas: [2]u32) View {
        return .{ .canvas = canvas, .centre = .{ @as(f32, @floatFromInt(canvas[0])) / 2, @as(f32, @floatFromInt(canvas[1])) / 2 } };
    }
};

pub const Camera = struct { x: f32 = 0, y: f32 = 0, zoom: f32 = 1, roll: f32 = 0 };

// ── the maps, once (everything that places a picture composes these) ──

pub const Affine = @import("geom").Affine;

fn canvasSize(canvas: [2]u32) [2]f32 {
    return .{ @floatFromInt(canvas[0]), @floatFromInt(canvas[1]) };
}

/// Canvas pixels of a layer → the scene: scaled and rolled (clockwise) about the
/// canvas centre, then offset (canvas fractions).
pub fn layerMatrix(xf: Transform, canvas: [2]u32) Affine {
    const cs = canvasSize(canvas);
    const c: [2]f32 = .{ cs[0] / 2, cs[1] / 2 };
    return Affine.translate(c[0] + xf.x * cs[0], c[1] + xf.y * cs[1])
        .mul(Affine.rotate(xf.rotation * std.math.pi / 180))
        .mul(Affine.scale(xf.scale * xf.stretch_x, xf.scale * xf.stretch_y))
        .mul(Affine.translate(-c[0], -c[1]));
}

/// The scene → the frame: the virtual camera looks at its offset (canvas
/// fractions from the centre), zoomed, rolled.
pub fn cameraMatrix(cam: Camera, canvas: [2]u32) Affine {
    const cs = canvasSize(canvas);
    const c: [2]f32 = .{ cs[0] / 2, cs[1] / 2 };
    const z = @max(0.01, cam.zoom);
    return Affine.translate(c[0], c[1])
        .mul(Affine.scale(z, z))
        .mul(Affine.rotate(-cam.roll * std.math.pi / 180))
        .mul(Affine.translate(-c[0] - cam.x * cs[0], -c[1] - cam.y * cs[1]));
}

/// The frame → output pixels: the view's centre at the output's middle, zoomed.
pub fn viewMatrix(view: View, size: [2]u32) Affine {
    return Affine.translate(@as(f32, @floatFromInt(size[0])) / 2, @as(f32, @floatFromInt(size[1])) / 2)
        .mul(Affine.scale(view.zoom, view.zoom))
        .mul(Affine.translate(-view.centre[0], -view.centre[1]));
}

/// The scene → output pixels (the camera, then the view).
pub fn sceneToOutput(view: View, size: [2]u32) Affine {
    return viewMatrix(view, size).mul(cameraMatrix(view.camera, view.canvas));
}

test "maps: identity view, a layer scaled about the centre, the camera undone" {
    const v = View.identity(.{ 100, 50 });
    const p = sceneToOutput(v, .{ 100, 50 }).apply(.{ 10, 20 });
    try std.testing.expectApproxEqAbs(@as(f32, 10), p[0], 1e-4);
    const l = layerMatrix(.{ .scale = 2 }, .{ 100, 50 }).apply(.{ 60, 25 });
    try std.testing.expectApproxEqAbs(@as(f32, 70), l[0], 1e-4);
    var cv = v;
    cv.camera = .{ .x = 0.1, .zoom = 2, .roll = 30 };
    const m = cameraMatrix(cv.camera, cv.canvas);
    const q = m.invert().apply(m.apply(.{ 33, 17 }));
    try std.testing.expectApproxEqAbs(@as(f32, 33), q[0], 1e-3);
}

/// `blur`: the uv offsets (along the layer's u and v) of a blur one canvas
/// height across in the scene.
const L = extern struct { tex: u32, uv: [6]f32, blur_uv: [2]f32, opacity: f32, brightness: f32, contrast: f32, saturation: f32, temperature: f32, blur: f32, fx: f32, fy: f32, fw: f32, fh: f32, feather: f32, round: f32, dim: f32, fblur: f32 };

shader: gpu.Shader.Ref,

pub fn init(ctx: *const gpu.Context) !Composite {
    return .{ .shader = try gpu.Shader.create(ctx, spirv.@"composite.comp") };
}

pub fn deinit(c: *Composite, ctx: *const gpu.Context) void {
    gpu.Shader.destroy(ctx, c.shader);
}

/// The uv offsets (u, v) a blur of one canvas height in the scene spans in a
/// layer: a layer's uv covers the canvas scaled by its scale and stretch; a
/// baked one's covers the output, where the scene shows magnified by the camera
/// and the view.
fn blurUv(l: Layer, cs: [2]f32, size: [2]u32, scene_out: Affine) [2]f32 {
    if (l.xf.baked) {
        const k = scene_out.linearScale(); // output px per scene px
        return .{ cs[1] * k / @as(f32, @floatFromInt(size[0])), cs[1] * k / @as(f32, @floatFromInt(size[1])) };
    }
    return .{ cs[1] / (cs[0] * @max(0.001, l.xf.scale * l.xf.stretch_x)), 1 / @max(0.001, l.xf.scale * l.xf.stretch_y) };
}

/// Stack `layers` (bottom first, at most max_layers; their writes ordered before)
/// into the storage image `dst` of `size`, seen through `view`. Heap bound; the
/// layers' records go in `rec`'s upload ring (kept until this submission is done).
pub fn record(c: *Composite, ctx: *const gpu.Context, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, heap: *const gpu.Heap, layers: []const Layer, dst: gpu.Heap.Index, size: [2]u32, view: View) !void {
    std.debug.assert(layers.len <= max_layers);
    const chunk = try rec.upload(ctx, @max(1, layers.len) * @sizeOf(L), 16);
    const recs: [*]align(1) L = @ptrCast(chunk.mapped.ptr);
    const cs = canvasSize(view.canvas);
    const scene_out = sceneToOutput(view, size);
    for (layers, 0..) |l, i| {
        // Output pixel → the layer's uv: through the view, the camera and its own
        // transform, back — or, drawn for this output already, the pixel itself.
        const uv: Affine = if (l.xf.baked)
            Affine.scale(1 / @as(f32, @floatFromInt(size[0])), 1 / @as(f32, @floatFromInt(size[1])))
        else
            Affine.scale(1 / cs[0], 1 / cs[1]).mul(scene_out.mul(layerMatrix(l.xf, view.canvas)).invert());
        recs[i] = .{ .tex = l.image.slot(), .uv = uv.array(), .blur_uv = blurUv(l, cs, size, scene_out), .opacity = l.xf.opacity, .brightness = l.xf.brightness, .contrast = l.xf.contrast, .saturation = l.xf.saturation, .temperature = l.xf.temperature, .blur = l.xf.blur, .fx = l.xf.focus_x, .fy = l.xf.focus_y, .fw = l.xf.focus_w, .fh = l.xf.focus_h, .feather = @max(0.001, l.xf.focus_feather), .round = l.xf.focus_round, .dim = l.xf.focus_dim, .fblur = l.xf.focus_blur };
    }
    gpu.Shader.bindCompute(cmd, c.shader);
    gpu.Heap.push(cmd, &extern struct { layers: u64, size: [2]u32, canvas: [2]u32, scene: [6]f32, frame: [6]f32, outside: f32, dst: u32, smp: u32, count: u32 }{
        .layers = chunk.address,
        .size = size,
        .canvas = view.canvas,
        // Output pixel → the scene (focus regions) and → the frame (inside it?).
        .scene = scene_out.invert().array(),
        .frame = viewMatrix(view, size).invert().array(),
        .outside = view.outside,
        .dst = dst.slot(),
        .smp = heap.linear,
        .count = @intCast(layers.len),
    });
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
    try comp.record(ctx, &rec, cmd, &heap, &.{
        .{ .image = imgs[0].sampled },
        .{ .image = imgs[1].sampled, .xf = .{ .x = -0.25, .scale = 0.5, .rotation = 90, .opacity = 0.5 } },
    }, imgs[2].storage, .{ W, H }, View.identity(.{ W, H }));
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
        try comp.record(ctx, &rec, cmd, &heap, &.{.{ .image = imgs[0].sampled, .xf = cs.xf }}, imgs[1].storage, .{ W, H }, View.identity(.{ W, H }));
        try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
        try imgs[1].img.readback(ctx, std.mem.sliceAsBytes(&px));
        const got = px[4 * W + 4];
        for (0..3) |k| try std.testing.expectApproxEqAbs(cs.want[k], @as(f32, got[k]), 0.01);
    }
}

test "composite: a view — zoomed out, the canvas sits in a backdrop, outside dimmed" {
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
    const W = 32;
    const H = 32;
    const Img = struct { id: gpu.ImageId, img: *gpu.Image, sampled: gpu.Heap.Index, storage: gpu.Heap.Index };
    var imgs: [2]Img = undefined;
    for (&imgs) |*m| {
        m.id = try ctx.resources.createImage(ctx, "test: view", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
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
    for (&px) |*q| q.* = .{ 1, 1, 1, 1 };
    try imgs[0].img.upload(ctx, std.mem.sliceAsBytes(&px));
    // White layer moved right by half the canvas, seen at half zoom: the canvas
    // spans output x 8–24; the layer's right half sits outside it, dimmed.
    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    try comp.record(ctx, &rec, cmd, &heap, &.{.{ .image = imgs[0].sampled, .xf = .{ .x = 0.5 } }}, imgs[1].storage, .{ W, H }, .{ .canvas = .{ W, H }, .centre = .{ 16, 16 }, .zoom = 0.5, .outside = 0.4 });
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    try imgs[1].img.readback(ctx, std.mem.sliceAsBytes(&px));
    const at = struct {
        fn f(p: []const [4]f16, x: usize) f32 {
            return p[16 * W + x][0];
        }
    }.f;
    std.debug.print("view: left of canvas {d:.3}, canvas left half {d:.3}, canvas right half {d:.3}, right of canvas {d:.3}\n", .{ at(&px, 4), at(&px, 12), at(&px, 20), at(&px, 28) });
    try std.testing.expect(at(&px, 4) < 0.05); // backdrop
    try std.testing.expectApproxEqAbs(@as(f32, 0), at(&px, 12), 0.01); // canvas, nothing there (black)
    try std.testing.expectApproxEqAbs(@as(f32, 1), at(&px, 20), 0.01); // the layer, in the canvas
    try std.testing.expect(at(&px, 28) > 0.35 and at(&px, 28) < 0.45); // the layer outside it, dimmed
}

test "composite: blur spreads an edge; a focus region darkens outside it" {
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
    const H = 64;
    const Img = struct { id: gpu.ImageId, img: *gpu.Image, sampled: gpu.Heap.Index, storage: gpu.Heap.Index };
    var imgs: [2]Img = undefined;
    for (&imgs) |*m| {
        m.id = try ctx.resources.createImage(ctx, "test: blur", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
        m.img = ctx.resources.get(.image, m.id);
        m.sampled = try heap.image(ctx, .sampled, m.img.handle, m.img.format);
        m.storage = try heap.image(ctx, .storage, m.img.handle, m.img.format);
    }
    defer for (imgs) |m| {
        heap.release(m.sampled);
        heap.release(m.storage);
        ctx.resources.destroy(ctx, .image, m.id);
    };
    // Left half white, right half black (opaque).
    var px: [W * H][4]f16 = undefined;
    for (&px, 0..) |*q, i| {
        const v: f16 = if (i % W < W / 2) 1 else 0;
        q.* = .{ v, v, v, 1 };
    }
    try imgs[0].img.upload(ctx, std.mem.sliceAsBytes(&px));
    const run = struct {
        fn f(c: *Composite, cx: *const gpu.Context, r: *gpu.Recorder, h: *gpu.Heap, im: []Img, xf: Transform, out: *[W * H][4]f16) !void {
            const cmd = try r.begin(cx);
            h.bind(cmd);
            try c.record(cx, r, cmd, h, &.{.{ .image = im[0].sampled, .xf = xf }}, im[1].storage, .{ W, H }, View.identity(.{ W, H }));
            try r.wait(cx, try r.submit(cx, &.{}, &.{}));
            try im[1].img.readback(cx, std.mem.sliceAsBytes(out));
        }
    }.f;
    try run(&comp, ctx, &rec, &heap, &imgs, .{ .blur = 0.1 }, &px);
    const row = 32 * W;
    std.debug.print("blur: x=24 {d:.3}, x=31 {d:.3}, x=32 {d:.3}, x=40 {d:.3}\n", .{ px[row + 24][0], px[row + 31][0], px[row + 32][0], px[row + 40][0] });
    try std.testing.expect(px[row + 31][0] > 0.35 and px[row + 31][0] < 0.65); // the edge, spread
    try std.testing.expect(px[row + 32][0] > 0.35 and px[row + 32][0] < 0.65);
    try std.testing.expect(px[row + 24][0] > px[row + 31][0]);
    try std.testing.expect(px[row + 40][0] < px[row + 32][0]);
    // A sharp-edged ellipse round the centre, outside darkened fully (no blur).
    try run(&comp, ctx, &rec, &heap, &imgs, .{ .focus_w = 0.5, .focus_h = 0.5, .focus_feather = 0.001, .focus_dim = 1, .focus_blur = 0 }, &px);
    std.debug.print("focus: inside x=28 {d:.3}, outside x=4 {d:.3}\n", .{ px[row + 28][0], px[row + 4][0] });
    try std.testing.expectApproxEqAbs(@as(f32, 1), px[row + 28][0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), px[row + 4][0], 0.01);
    // A blur is in scene units: a layer stretched 3× wide blurs as wide as an
    // unstretched one, and a baked layer (drawn for the output) the same.
    for (&px, 0..) |*q, i| {
        const v: f16 = if (i % W < W / 2) 1 else 0;
        q.* = .{ v, v, v, 1 };
    }
    try imgs[0].img.upload(ctx, std.mem.sliceAsBytes(&px));
    var plain: [W * H][4]f16 = undefined;
    try run(&comp, ctx, &rec, &heap, &imgs, .{ .blur = 0.1, .baked = true }, &plain);
    var stretched: [W * H][4]f16 = undefined;
    try run(&comp, ctx, &rec, &heap, &imgs, .{ .blur = 0.1, .stretch_x = 3 }, &stretched);
    // The edge's spread (pixels between 10 % and 90 %), along x.
    const spread = struct {
        fn f(p: *const [W * H][4]f16) usize {
            var n: usize = 0;
            for (0..W) |x| {
                const v: f32 = p[32 * W + x][0];
                if (v > 0.1 and v < 0.9) n += 1;
            }
            return n;
        }
    }.f;
    std.debug.print("blur spread: baked {d} px, stretched {d} px\n", .{ spread(&plain), spread(&stretched) });
    try std.testing.expect(spread(&plain) >= 4);
    try std.testing.expect(@abs(@as(i64, @intCast(spread(&plain))) - @as(i64, @intCast(spread(&stretched)))) <= 2);
}

test "composite: the virtual camera zooms into where it looks" {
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
    const W = 32;
    const H = 32;
    const Img = struct { id: gpu.ImageId, img: *gpu.Image, sampled: gpu.Heap.Index, storage: gpu.Heap.Index };
    var imgs: [2]Img = undefined;
    for (&imgs) |*m| {
        m.id = try ctx.resources.createImage(ctx, "test: camera", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
        m.img = ctx.resources.get(.image, m.id);
        m.sampled = try heap.image(ctx, .sampled, m.img.handle, m.img.format);
        m.storage = try heap.image(ctx, .storage, m.img.handle, m.img.format);
    }
    defer for (imgs) |m| {
        heap.release(m.sampled);
        heap.release(m.storage);
        ctx.resources.destroy(ctx, .image, m.id);
    };
    // A white quarter (top-left), the rest black.
    var px: [W * H][4]f16 = undefined;
    for (&px, 0..) |*q, i| {
        const v: f16 = if (i % W < W / 2 and i / W < H / 2) 1 else 0;
        q.* = .{ v, v, v, 1 };
    }
    try imgs[0].img.upload(ctx, std.mem.sliceAsBytes(&px));
    // Looking at the top-left quarter's centre, zoomed ×2: it fills the frame.
    var view = View.identity(.{ W, H });
    view.camera = .{ .x = -0.25, .y = -0.25, .zoom = 2 };
    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    try comp.record(ctx, &rec, cmd, &heap, &.{.{ .image = imgs[0].sampled }}, imgs[1].storage, .{ W, H }, view);
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    try imgs[1].img.readback(ctx, std.mem.sliceAsBytes(&px));
    std.debug.print("camera: corners {d:.2} {d:.2} {d:.2} {d:.2}\n", .{ @as(f32, px[1 * W + 1][0]), @as(f32, px[1 * W + 30][0]), @as(f32, px[30 * W + 1][0]), @as(f32, px[30 * W + 30][0]) });
    for ([_]usize{ 1 * W + 1, 1 * W + 30, 30 * W + 1, 30 * W + 30 }) |i| try std.testing.expectApproxEqAbs(@as(f32, 1), px[i][0], 0.01);
}
