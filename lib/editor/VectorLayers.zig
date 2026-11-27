//! The pictures the editor draws itself — shapes and titles —, as vectors: each
//! frame, for the output being composited (the monitor at its own size, zoom and
//! pan; an export at the canvas's), every drawn clip on screen is drawn where it
//! shows there — its geometry (a shape's outline, a title's glyph outlines and
//! backing box) through the clip's transform at that moment, the camera and the
//! view — by the GPU vector renderer, into its lane's image the output's size.
//! Nothing is drawn ahead of time or at another resolution: zoomed, scaled or
//! rolled, an edge stays an edge, a letter stays sharp. The compositor takes these
//! layers pixel for pixel (Composite.Transform.baked); the clip's look (opacity,
//! fades, colour, blur) still applies there.
//!
//! A lane's image is drawn again only when what it shows changed (its key: the
//! drawing, its transform, the camera, the view, the canvas, the size). Images go
//! through ctx.retire (frames in flight may still sample them): when a lane's
//! output size changes, or a lane shows nothing drawn (`end`).
//!
//! A title's outline (laid out in canvas pixels: lines centred, the block centred
//! in the canvas, the box behind it) is made once per words, style and canvas
//! and kept while it's used (a few: typing makes new ones, the old ones go).
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const vector = rtm.vector;
const media = rtm.media;
const txt = rtm.text;
const Project = @import("timeline").Project;
const Scene = @import("Scene.zig");

const VectorLayers = @This();

const Img = struct {
    id: gpu.ImageId,
    storage: gpu.Heap.Index,
    sampled: gpu.Heap.Index,
    size: [2]u32,
    /// What it shows (drawn again when this changes).
    key: Key = .{},
    /// Drawn (or kept) in this frame's pass.
    used: bool = true,
};

/// Everything a drawing depends on.
const Key = struct {
    drawing: u64 = 0,
    xf: [6]f32 = .{ 0, 0, 0, 0, 0, 0 },
    camera: media.Composite.Camera = .{},
    view: [3]f32 = .{ 0, 0, 0 },
    canvas: [2]u32 = .{ 0, 0 },
};

/// A title as outlines in canvas pixels (centred in the canvas).
const Title = struct {
    words: []u8,
    style: Project.TextStyle,
    canvas: [2]u32,
    glyphs: txt.Outline,
    /// The backing box (x, y, w, h, corner radius), if it has one.
    box: ?[5]f32,
    /// The words' box, the backing box's padding included (canvas pixels).
    extent: [2]f32,
    last_used: u64,

    fn deinit(t: *Title, gpa: std.mem.Allocator) void {
        gpa.free(t.words);
        t.glyphs.deinit();
    }
};

gpa: std.mem.Allocator,
renderer: ?vector.Renderer = null,
/// One image per lane.
images: std.AutoHashMapUnmanaged(usize, Img) = .empty,
/// The face titles are set in (the caller owns the bytes).
font_bytes: []const u8,
lib: ?txt.Font.Library = null,
/// Fonts by pixel size.
fonts: std.AutoHashMapUnmanaged(u32, *txt.Font) = .empty,
titles: std.ArrayList(Title) = .empty,
uses: u64 = 0,

/// Titles laid out and kept at most (the least recently used go first).
const max_titles = 16;

pub fn init(gpa: std.mem.Allocator, font_bytes: []const u8) VectorLayers {
    return .{ .gpa = gpa, .font_bytes = font_bytes };
}

/// After the GPU is idle.
pub fn deinit(v: *VectorLayers, ctx: *const gpu.Context, heap: *gpu.Heap) void {
    var it = v.images.valueIterator();
    while (it.next()) |m| {
        heap.release(m.storage);
        heap.release(m.sampled);
        ctx.resources.destroy(ctx, .image, m.id);
    }
    v.images.deinit(v.gpa);
    if (v.renderer) |*r| r.deinit(ctx);
    for (v.titles.items) |*t| t.deinit(v.gpa);
    v.titles.deinit(v.gpa);
    var f = v.fonts.valueIterator();
    while (f.next()) |x| {
        x.*.deinit();
        v.gpa.destroy(x.*);
    }
    v.fonts.deinit(v.gpa);
    if (v.lib) |l| l.deinit();
}

/// Into the retire queue: frames recorded before (and the one open) may still
/// sample it.
fn retire(ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder, m: Img) void {
    const after = rec.open orelse (rec.timeline.value + 1);
    ctx.retire.after(&rec.timeline, after, .{ .image = m.id });
    ctx.retire.after(&rec.timeline, after, .{ .heap_slot = .{ .heap = heap, .index = m.storage } });
    ctx.retire.after(&rec.timeline, after, .{ .heap_slot = .{ .heap = heap, .index = m.sampled } });
}

/// Lane `lane`'s drawing (if it shows one now).
pub fn image(v: *const VectorLayers, lane: usize) ?gpu.Heap.Index {
    return if (v.images.get(lane)) |m| m.sampled else null;
}

/// A frame's drawing pass begins: `draw` each lane that shows a drawing, then
/// `end`.
pub fn begin(v: *VectorLayers) void {
    var it = v.images.valueIterator();
    while (it.next()) |m| m.used = false;
}

/// The pass is over: the images of lanes that drew nothing go (retired).
pub fn end(v: *VectorLayers, ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder) void {
    var it = v.images.iterator();
    var gone: [64]usize = undefined;
    var n: usize = 0;
    while (it.next()) |e| if (!e.value_ptr.used and n < gone.len) {
        gone[n] = e.key_ptr.*;
        n += 1;
    };
    for (gone[0..n]) |lane| {
        retire(ctx, heap, rec, v.images.get(lane).?);
        _ = v.images.remove(lane);
    }
}

/// Draw `drawing` for lane `lane` as it shows at transform `xf` through `view`
/// into an output of `size` (recorded on `cmd`; readable by compute shaders
/// after). Skipped when nothing changed since its last drawing.
pub fn draw(v: *VectorLayers, ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder, cmd: gpu.vk.CommandBufferProxy, lane: usize, drawing: Scene.Drawing, xf: Project.Transform, view: media.Composite.View, size: [2]u32) !void {
    const key: Key = .{ .drawing = drawingHash(drawing), .xf = .{ xf.x, xf.y, xf.scale, xf.rotation, xf.stretch_x, xf.stretch_y }, .camera = view.camera, .view = .{ view.centre[0], view.centre[1], view.zoom }, .canvas = view.canvas };
    if (v.images.getPtr(lane)) |m| {
        m.used = true;
        if (std.meta.eql(m.size, size) and std.meta.eql(m.key, key)) return; // as it is
        if (!std.meta.eql(m.size, size)) {
            retire(ctx, heap, rec, m.*);
            _ = v.images.remove(lane);
        }
    }
    if (!v.images.contains(lane)) {
        const id = try ctx.resources.createImage(ctx, "editor: vector layer", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = size[0], .height = size[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
        errdefer ctx.resources.destroy(ctx, .image, id);
        const img = ctx.resources.get(.image, id);
        img.initBarrier(cmd, gpu.Scope.compute_write);
        const storage = try heap.image(ctx, .storage, img.handle, img.format);
        errdefer heap.release(storage);
        const sampled = try heap.image(ctx, .sampled, img.handle, img.format);
        errdefer heap.release(sampled);
        try v.images.put(v.gpa, lane, .{ .id = id, .storage = storage, .sampled = sampled, .size = size });
    } else {
        // Frames before may still sample it: their reads come first.
        gpu.barrier(cmd, gpu.Scope.compute_sample, gpu.Scope.compute_write);
    }
    const m = v.images.getPtr(lane).?;
    if (v.renderer == null) v.renderer = try vector.Renderer.init(ctx);
    var sc = vector.Scene.init(v.gpa);
    defer sc.deinit();
    const map: Map = .{ .xf = xf, .view = view, .size = size };
    switch (drawing) {
        .shape => |sh| try buildShape(&sc, sh, map),
        .text => |t| try v.buildTitle(&sc, try v.title(t.words, t.style, view.canvas), map),
    }
    heap.bind(cmd);
    try v.renderer.?.record(ctx, rec, cmd, &sc, m.storage, size, .{ .scale = .{ 1, 1 }, .offset = .{ 0, 0 } }, null);
    gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
    m.key = key;
}

fn drawingHash(d: Scene.Drawing) u64 {
    var h = std.hash.Wyhash.init(0);
    switch (d) {
        .shape => |sh| {
            h.update("shape");
            h.update(std.mem.asBytes(&sh));
        },
        .text => |t| {
            h.update("text");
            h.update(std.mem.asBytes(&t.style));
            h.update(t.words);
        },
    }
    return h.final();
}

/// The size (canvas pixels) of a title's words, its box included, centred in
/// the canvas.
pub fn titleExtent(v: *VectorLayers, words: []const u8, style: Project.TextStyle, canvas: [2]u32) ![2]f32 {
    return (try v.title(words, style, canvas)).extent;
}

/// Where a caret after byte `cursor` of a title's words stands (canvas pixels,
/// its top and bottom, before the clip's transform): after the words before it
/// on their line, as laid out.
pub fn caret(v: *VectorLayers, words: []const u8, cursor: usize, style: Project.TextStyle, canvas: [2]u32) ![2][2]f32 {
    const W: f32 = @floatFromInt(canvas[0]);
    const H: f32 = @floatFromInt(canvas[1]);
    const px: u32 = @intFromFloat(@max(4, @round(style.size * H)));
    const f = try v.font(px);
    const all = try txt.Layout.init(v.gpa, f, if (words.len > 0) words else " ", W * 0.9);
    defer all.deinit(v.gpa);
    const top = (H - all.height) / 2;
    const lh = f.lineHeight();
    if (cursor == 0 or words.len == 0) {
        const x0 = (W - all.lines[0].width) / 2;
        return .{ .{ x0, top }, .{ x0, top + lh } };
    }
    // The words up to the cursor wrap as the whole does (a prefix of it).
    const before = try txt.Layout.init(v.gpa, f, words[0..@min(cursor, words.len)], W * 0.9);
    defer before.deinit(v.gpa);
    const li = @min(before.lines.len, all.lines.len) - 1;
    const x = (W - all.lines[li].width) / 2 + before.lines[li].width;
    const y = top + all.lines[li].baseline - f.ascent();
    return .{ .{ x, y }, .{ x, y + lh } };
}

fn font(v: *VectorLayers, size: u32) !*txt.Font {
    if (v.fonts.get(size)) |f| return f;
    if (v.lib == null) v.lib = txt.Font.Library.init();
    const f = try v.gpa.create(txt.Font);
    errdefer v.gpa.destroy(f);
    f.* = txt.Font.init(&v.lib.?, v.font_bytes, size);
    try v.fonts.put(v.gpa, size, f);
    return f;
}

/// The title's outlines for these words, style and canvas (laid out once).
fn title(v: *VectorLayers, words: []const u8, style: Project.TextStyle, canvas: [2]u32) !*Title {
    v.uses += 1;
    for (v.titles.items) |*t| if (std.mem.eql(u8, t.words, words) and std.meta.eql(t.style, style) and std.meta.eql(t.canvas, canvas)) {
        t.last_used = v.uses;
        return t;
    };
    if (v.titles.items.len >= max_titles) {
        var oldest: usize = 0;
        for (v.titles.items, 0..) |t, i| if (t.last_used < v.titles.items[oldest].last_used) {
            oldest = i;
        };
        v.titles.items[oldest].deinit(v.gpa);
        _ = v.titles.swapRemove(oldest);
    }
    const W: f32 = @floatFromInt(canvas[0]);
    const H: f32 = @floatFromInt(canvas[1]);
    const px: u32 = @intFromFloat(@max(4, @round(style.size * H)));
    const f = try v.font(px);
    const lay = try txt.Layout.init(v.gpa, f, words, W * 0.9);
    defer lay.deinit(v.gpa);
    // Lines centred, the block centred in the canvas.
    const top = (H - lay.height) / 2;
    var bw: f32 = 0;
    for (lay.lines) |l| bw = @max(bw, l.width);
    const line_x = try v.gpa.alloc(f32, lay.lines.len);
    defer v.gpa.free(line_x);
    for (line_x, lay.lines) |*x, l| x.* = (W - l.width) / 2;
    var glyphs = txt.Outline.init(v.gpa);
    errdefer glyphs.deinit();
    try glyphs.layout(f, lay, 0, top, line_x);
    const pad = @as(f32, @floatFromInt(px)) * 0.4;
    const owned = try v.gpa.dupe(u8, words);
    errdefer v.gpa.free(owned);
    try v.titles.append(v.gpa, .{
        .words = owned,
        .style = style,
        .canvas = canvas,
        .glyphs = glyphs,
        .box = if (style.box > 0) .{ (W - bw) / 2 - pad, top - pad, bw + 2 * pad, lay.height + 2 * pad, pad * 0.5 } else null,
        .extent = .{ bw + 2 * pad, lay.height + 2 * pad },
        .last_used = v.uses,
    });
    return &v.titles.items[v.titles.items.len - 1];
}

/// Canvas point → output pixel: the clip's transform (about the canvas centre:
/// scale, roll clockwise, offset), the camera (the inverse of the composite's
/// frame → scene map), the view. `stretched`: with the clip's stretch (a title;
/// a shape takes its stretch as its size instead, so its corners and outline
/// keep their shape).
const Map = struct {
    xf: Project.Transform,
    view: media.Composite.View,
    size: [2]u32,

    fn canvas(m: Map) [2]f32 {
        return .{ @floatFromInt(m.view.canvas[0]), @floatFromInt(m.view.canvas[1]) };
    }

    /// The compositor's maps (media.Composite): the clip's, the camera's, the
    /// view's.
    fn matrix(m: Map, stretched: bool) media.Composite.Affine {
        return media.Composite.sceneToOutput(m.view, m.size).mul(media.Composite.layerMatrix(.{ .x = m.xf.x, .y = m.xf.y, .scale = m.xf.scale, .stretch_x = if (stretched) m.xf.stretch_x else 1, .stretch_y = if (stretched) m.xf.stretch_y else 1, .rotation = m.xf.rotation }, m.view.canvas));
    }
};

/// The shape's outline in canvas pixels (centred in the canvas, its size its
/// stretch), mapped.
fn buildShape(sc: *vector.Scene, shape: Project.ShapeStyle, map: Map) !void {
    const cs = map.canvas();
    const c: [2]f32 = .{ cs[0] / 2, cs[1] / 2 };
    const w = map.xf.stretch_x * cs[0];
    const h = map.xf.stretch_y * cs[1];
    const mx = map.matrix(false);
    // Output pixels per canvas pixel of the clip (stroke widths scale by it).
    const k = mx.linearScale();
    var pts: std.ArrayList([2]f32) = .empty;
    defer pts.deinit(sc.gpa);
    const stroke_px = shape.stroke_w * cs[1] * k;
    switch (shape.kind) {
        .rect => {
            try roundRect(&pts, sc.gpa, mx, .{ c[0] - w / 2, c[1] - h / 2, w, h, shape.radius * @min(w, h) });
            try closed(sc, pts.items, shape, stroke_px);
        },
        .ellipse => {
            // Enough steps for a smooth edge at the size it shows.
            const steps: usize = @intFromFloat(std.math.clamp(@max(w, h) * k / 3, 32, 512));
            for (0..steps) |i| {
                const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps)) * 2 * std.math.pi;
                try pts.append(sc.gpa, mx.apply(.{ c[0] + @cos(a) * w / 2, c[1] + @sin(a) * h / 2 }));
            }
            try closed(sc, pts.items, shape, stroke_px);
        },
        .line, .arrow => {
            // Across its width; drawn with the stroke colour (at least 2 px).
            const sw = @max(2, if (stroke_px > 0) stroke_px else h * 0.1 * k);
            const tip: [2]f32 = .{ c[0] + w / 2, c[1] };
            const head = @min(w * 0.3, sw / k * 4);
            const end_: [2]f32 = if (shape.kind == .arrow) .{ tip[0] - head * 0.8, tip[1] } else tip;
            try sc.stroke(&.{ mx.apply(.{ c[0] - w / 2, c[1] }), mx.apply(end_) }, .{ .width = sw, .color = shape.stroke });
            if (shape.kind == .arrow) try sc.fill(&.{ mx.apply(tip), mx.apply(.{ tip[0] - head, tip[1] - head * 0.6 }), mx.apply(.{ tip[0] - head, tip[1] + head * 0.6 }) }, shape.stroke);
        },
    }
}

/// A rectangle (x, y, w, h, corner radius) as a polygon, each corner an arc,
/// mapped by `mx`.
fn roundRect(pts: *std.ArrayList([2]f32), gpa: std.mem.Allocator, mx: media.Composite.Affine, r: [5]f32) !void {
    const x = r[0];
    const y = r[1];
    const w = r[2];
    const h = r[3];
    const rad = @min(r[4], @min(w, h) / 2);
    if (rad <= 0) {
        for ([_][2]f32{ .{ x, y }, .{ x + w, y }, .{ x + w, y + h }, .{ x, y + h } }) |q| try pts.append(gpa, mx.apply(q));
        return;
    }
    // Each corner an arc (8 steps): top-right, bottom-right, bottom-left, top-left.
    const corners = [_][3]f32{ .{ x + w - rad, y + rad, -0.5 }, .{ x + w - rad, y + h - rad, 0 }, .{ x + rad, y + h - rad, 0.5 }, .{ x + rad, y + rad, 1 } };
    for (corners) |k| for (0..9) |i| {
        const a = (k[2] + @as(f32, @floatFromInt(i)) / 16) * std.math.pi;
        try pts.append(gpa, mx.apply(.{ k[0] + @cos(a) * rad, k[1] + @sin(a) * rad }));
    };
}

fn closed(sc: *vector.Scene, pts: []const [2]f32, shape: Project.ShapeStyle, stroke_px: f32) !void {
    if (shape.fill[3] > 0) try sc.fill(pts, shape.fill);
    if (shape.stroke_w > 0 and shape.stroke[3] > 0) {
        var ring = try sc.gpa.alloc([2]f32, pts.len + 1);
        defer sc.gpa.free(ring);
        @memcpy(ring[0..pts.len], pts);
        ring[pts.len] = pts[0];
        try sc.stroke(ring, .{ .width = stroke_px, .color = shape.stroke, .join = .miter });
    }
}

/// The title's box and glyphs, mapped (its stretch included).
fn buildTitle(v: *VectorLayers, sc: *vector.Scene, t: *const Title, map: Map) !void {
    const mx = map.matrix(true);
    if (t.box) |b| {
        var pts: std.ArrayList([2]f32) = .empty;
        defer pts.deinit(v.gpa);
        try roundRect(&pts, v.gpa, mx, b);
        try sc.fill(pts.items, .{ 0, 0, 0, t.style.box });
    }
    if (t.glyphs.cmds.items.len == 0) return;
    const pts = try v.gpa.alloc([2]f32, t.glyphs.pts.items.len);
    defer v.gpa.free(pts);
    for (pts, t.glyphs.pts.items) |*o, q| o.* = mx.apply(q);
    try sc.path(t.glyphs.cmds.items, pts, t.style.color);
}

test "map: the identity places the canvas on an output of its size" {
    const m: Map = .{ .xf = .{}, .view = media.Composite.View.identity(.{ 100, 50 }), .size = .{ 100, 50 } };
    const p = m.matrix(true).apply(.{ 10, 20 });
    try std.testing.expectApproxEqAbs(@as(f32, 10), p[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 20), p[1], 1e-3);
    // Scaled ×2 about the centre: a point 10 px right of it goes 20 px right.
    const s2: Map = .{ .xf = .{ .scale = 2 }, .view = media.Composite.View.identity(.{ 100, 50 }), .size = .{ 100, 50 } };
    try std.testing.expectApproxEqAbs(@as(f32, 70), s2.matrix(true).apply(.{ 60, 25 })[0], 1e-3);
}

/// A drawing composited on its own into a host image (W × H, the canvas's size),
/// read back: for the tests below.
fn renderAlone(comptime W: u32, comptime H: u32, drawing: Scene.Drawing, xf: Project.Transform, under: ?[4]f16) ![W * H][4]f16 {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var vl = VectorLayers.init(gpa, @import("test_fonts").inter_regular);
    defer vl.deinit(ctx, &heap);
    var comp = try media.Composite.init(ctx);
    defer comp.deinit(ctx);
    const out_id = try ctx.resources.createImage(ctx, "test: drawn out", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, out_id);
    const out = ctx.resources.get(.image, out_id);
    const storage = try heap.image(ctx, .storage, out.handle, out.format);
    defer heap.release(storage);
    var px: [W * H][4]f16 = undefined;
    const base_id = try ctx.resources.createImage(ctx, "test: under", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .sampled = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, base_id);
    const base = ctx.resources.get(.image, base_id);
    for (&px) |*q| q.* = under orelse .{ 0, 0, 0, 0 };
    try base.upload(ctx, std.mem.sliceAsBytes(&px));
    const bs = try heap.image(ctx, .sampled, base.handle, base.format);
    defer heap.release(bs);
    const view = media.Composite.View.identity(.{ W, H });
    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    vl.begin();
    try vl.draw(ctx, &heap, &rec, cmd, 0, drawing, xf, view, .{ W, H });
    vl.end(ctx, &heap, &rec);
    heap.bind(cmd);
    try comp.record(ctx, &rec, cmd, &heap, &.{ .{ .image = bs }, .{ .image = vl.image(0).?, .xf = .{ .baked = true } } }, storage, .{ W, H }, view);
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    try out.readback(ctx, std.mem.sliceAsBytes(&px));
    return px;
}

test "vector layers: a title drawn centred as outlines, transparent around it" {
    const W = 128;
    const H = 64;
    const px = try renderAlone(W, H, .{ .text = .{ .words = "Hello", .style = .{ .size = 0.25 } } }, .{}, null);
    // Ink in the middle band, none in the corners; centred left/right.
    var ink: f32 = 0;
    var left: f32 = 0;
    var right: f32 = 0;
    for (px, 0..) |q, i| {
        const v: f32 = q[0];
        ink += v;
        if (i % W < W / 2) left += v else right += v;
    }
    std.debug.print("title: ink {d:.1}, left {d:.1} right {d:.1}, corner {d:.3}\n", .{ ink, left, right, @as(f32, px[0][0]) });
    try std.testing.expect(ink > 50);
    try std.testing.expectApproxEqAbs(@as(f32, 0), px[0][0], 0.001);
    try std.testing.expect(@abs(left - right) / ink < 0.25);
}

test "vector layers: a title's backing box is drawn behind its words" {
    const W = 128;
    const H = 64;
    // A white picture below, the (black, opaque) box over it: dark in the middle.
    const px = try renderAlone(W, H, .{ .text = .{ .words = "Hi", .style = .{ .size = 0.25, .color = .{ 0, 0, 0, 0 }, .box = 0.6 } } }, .{}, .{ 1, 1, 1, 1 });
    std.debug.print("box: centre {d:.3}, corner {d:.3}\n", .{ @as(f32, px[32 * W + 64][0]), @as(f32, px[0][0]) });
    try std.testing.expect(px[32 * W + 64][0] < 0.5);
    try std.testing.expect(px[0][0] > 0.9);
}

test "vector layers: a shape's size is its stretch" {
    const W = 128;
    const H = 64;
    // Half the canvas wide, a quarter high, centred.
    const px = try renderAlone(W, H, .{ .shape = .{ .fill = .{ 1, 1, 1, 1 } } }, .{ .stretch_x = 0.5, .stretch_y = 0.25 }, null);
    try std.testing.expect(px[32 * W + 64][0] > 0.9); // the middle
    try std.testing.expect(px[32 * W + 34][0] > 0.9); // just inside its left edge (32)
    try std.testing.expect(px[32 * W + 28][0] < 0.1); // outside
    try std.testing.expect(px[22 * W + 64][0] < 0.1); // above its top (24)
}
