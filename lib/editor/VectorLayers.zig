//! Shape clips, drawn as vectors: each frame, for the output being composited
//! (the monitor at its own size, zoom and pan; an export at the canvas's), every
//! shape on screen is drawn where it shows there — its geometry through the
//! clip's transform at that moment, the camera, and the view — by the GPU vector
//! renderer, into an image the output's size. Nothing is drawn ahead of time or
//! at another resolution: zoomed, scaled or rolled, an edge stays an edge. The
//! compositor takes these layers pixel for pixel (Composite.Transform.baked);
//! the clip's look (opacity, fades, colour, blur) still applies there.
//!
//! An image is drawn again only when what it shows changed (cache key: the
//! shape, its transform, the camera, the view, the size).
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const vector = rtm.vector;
const media = rtm.media;
const Project = @import("timeline").Project;

const VectorLayers = @This();

const Img = struct {
    id: gpu.ImageId,
    storage: gpu.Heap.Index,
    sampled: gpu.Heap.Index,
    size: [2]u32,
    /// What it shows (drawn again when this changes).
    key: Key = .{},
};

/// Everything a drawing depends on.
const Key = struct {
    shape: ?Project.ShapeStyle = null,
    xf: [4]f32 = .{ 0, 0, 0, 0 },
    camera: media.Composite.Camera = .{},
    view: [3]f32 = .{ 0, 0, 0 },
};

gpa: std.mem.Allocator,
renderer: ?vector.Renderer = null,
/// One image per lane.
images: std.AutoHashMapUnmanaged(usize, Img) = .empty,

pub fn init(gpa: std.mem.Allocator) VectorLayers {
    return .{ .gpa = gpa };
}

/// After the GPU is idle.
pub fn deinit(v: *VectorLayers, ctx: *const gpu.Context, heap: *gpu.Heap) void {
    var it = v.images.valueIterator();
    while (it.next()) |m| free(ctx, heap, m.*);
    v.images.deinit(v.gpa);
    if (v.renderer) |*r| r.deinit(ctx);
}

fn free(ctx: *const gpu.Context, heap: *gpu.Heap, m: Img) void {
    heap.release(m.storage);
    heap.release(m.sampled);
    ctx.resources.destroy(ctx, .image, m.id);
}

/// Lane `lane`'s drawing (if it shows a shape now).
pub fn image(v: *const VectorLayers, lane: usize) ?gpu.Heap.Index {
    return if (v.images.get(lane)) |m| m.sampled else null;
}

/// Draw `shape` for lane `lane` as it shows at transform `xf` through `view`
/// into an output of `size` (recorded on `cmd`; readable by compute shaders
/// after). Skipped when nothing changed since its last drawing.
pub fn draw(v: *VectorLayers, ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder, cmd: gpu.vk.CommandBufferProxy, lane: usize, shape: Project.ShapeStyle, xf: Project.Transform, view: media.Composite.View, size: [2]u32) !void {
    const key: Key = .{ .shape = shape, .xf = .{ xf.x, xf.y, xf.scale, xf.rotation }, .camera = view.camera, .view = .{ view.centre[0], view.centre[1], view.zoom } };
    if (v.images.getPtr(lane)) |m| {
        if (std.meta.eql(m.size, size) and std.meta.eql(m.key, key)) return; // as it is
        if (!std.meta.eql(m.size, size)) {
            free(ctx, heap, m.*);
            _ = v.images.remove(lane);
        }
    }
    if (!v.images.contains(lane)) {
        const id = try ctx.resources.createImage(ctx, "editor: vector layer", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = size[0], .height = size[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
        errdefer ctx.resources.destroy(ctx, .image, id);
        const img = ctx.resources.get(.image, id);
        img.initBarrier(cmd, gpu.Scope.compute_write);
        try v.images.put(v.gpa, lane, .{
            .id = id,
            .storage = try heap.image(ctx, .storage, img.handle, img.format),
            .sampled = try heap.image(ctx, .sampled, img.handle, img.format),
            .size = size,
        });
    }
    const m = v.images.getPtr(lane).?;
    if (v.renderer == null) v.renderer = try vector.Renderer.init(ctx);
    var sc = vector.Scene.init(v.gpa);
    defer sc.deinit();
    const map: Map = .{ .xf = xf, .view = view, .size = size };
    try build(&sc, shape, map);
    heap.bind(cmd);
    try v.renderer.?.record(ctx, rec, cmd, &sc, m.storage, size, .{ .scale = .{ 1, 1 }, .offset = .{ 0, 0 } }, null);
    gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
    m.key = key;
}

/// Canvas point → output pixel: the clip's transform (about the canvas centre:
/// scale, roll clockwise, offset), the camera (the inverse of the composite's
/// frame → scene map), the view.
const Map = struct {
    xf: Project.Transform,
    view: media.Composite.View,
    size: [2]u32,

    fn canvas(m: Map) [2]f32 {
        return .{ @floatFromInt(m.view.canvas[0]), @floatFromInt(m.view.canvas[1]) };
    }

    fn apply(m: Map, q: [2]f32) [2]f32 {
        const cs = m.canvas();
        const c: [2]f32 = .{ cs[0] / 2, cs[1] / 2 };
        // The clip: q is in canvas pixels about the centre.
        const r = m.xf.rotation * std.math.pi / 180;
        const d: [2]f32 = .{ (q[0] - c[0]) * m.xf.scale, (q[1] - c[1]) * m.xf.scale };
        const scene: [2]f32 = .{ c[0] + @cos(r) * d[0] - @sin(r) * d[1] + m.xf.x * cs[0], c[1] + @sin(r) * d[0] + @cos(r) * d[1] + m.xf.y * cs[1] };
        // The camera: scene = c + cam·cs + R(roll)·(frame − c)/zoom.
        const cam = m.view.camera;
        const rr = cam.roll * std.math.pi / 180;
        const e: [2]f32 = .{ scene[0] - c[0] - cam.x * cs[0], scene[1] - c[1] - cam.y * cs[1] };
        const frame: [2]f32 = .{ c[0] + (@cos(rr) * e[0] + @sin(rr) * e[1]) * cam.zoom, c[1] + (-@sin(rr) * e[0] + @cos(rr) * e[1]) * cam.zoom };
        // The view: output pixel = (frame − centre)·zoom + size/2.
        return .{ (frame[0] - m.view.centre[0]) * m.view.zoom + @as(f32, @floatFromInt(m.size[0])) / 2, (frame[1] - m.view.centre[1]) * m.view.zoom + @as(f32, @floatFromInt(m.size[1])) / 2 };
    }

    /// Output pixels per canvas pixel of the clip (stroke widths scale by it).
    fn scale(m: Map) f32 {
        return m.xf.scale * m.view.camera.zoom * m.view.zoom;
    }
};

/// The shape's outline in canvas pixels (centred in the canvas), mapped.
fn build(sc: *vector.Scene, shape: Project.ShapeStyle, map: Map) !void {
    const cs = map.canvas();
    const c: [2]f32 = .{ cs[0] / 2, cs[1] / 2 };
    const w = shape.w * cs[0];
    const h = shape.h * cs[1];
    var pts: std.ArrayList([2]f32) = .empty;
    defer pts.deinit(sc.gpa);
    const stroke_px = shape.stroke_w * cs[1] * map.scale();
    switch (shape.kind) {
        .rect => {
            const rad = shape.radius * @min(w, h);
            if (rad <= 0) {
                for ([_][2]f32{ .{ -w / 2, -h / 2 }, .{ w / 2, -h / 2 }, .{ w / 2, h / 2 }, .{ -w / 2, h / 2 } }) |q| try pts.append(sc.gpa, map.apply(.{ c[0] + q[0], c[1] + q[1] }));
            } else {
                // Each corner an arc (8 steps).
                const corners = [_][3]f32{ .{ w / 2 - rad, -h / 2 + rad, -0.5 }, .{ w / 2 - rad, h / 2 - rad, 0 }, .{ -w / 2 + rad, h / 2 - rad, 0.5 }, .{ -w / 2 + rad, -h / 2 + rad, 1 } };
                for (corners) |k| for (0..9) |i| {
                    const a = (k[2] + @as(f32, @floatFromInt(i)) / 16) * std.math.pi;
                    try pts.append(sc.gpa, map.apply(.{ c[0] + k[0] + @cos(a) * rad, c[1] + k[1] + @sin(a) * rad }));
                };
            }
            try closed(sc, pts.items, shape, stroke_px);
        },
        .ellipse => {
            // Enough steps for a smooth edge at the size it shows.
            const steps: usize = @intFromFloat(std.math.clamp(@max(w, h) * map.scale() / 3, 32, 512));
            for (0..steps) |i| {
                const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps)) * 2 * std.math.pi;
                try pts.append(sc.gpa, map.apply(.{ c[0] + @cos(a) * w / 2, c[1] + @sin(a) * h / 2 }));
            }
            try closed(sc, pts.items, shape, stroke_px);
        },
        .line, .arrow => {
            // Across its width; drawn with the stroke colour (at least 2 px).
            const sw = @max(2, if (stroke_px > 0) stroke_px else shape.h * cs[1] * 0.1 * map.scale());
            const tip: [2]f32 = .{ c[0] + w / 2, c[1] };
            const head = @min(w * 0.3, sw / map.scale() * 4);
            const end: [2]f32 = if (shape.kind == .arrow) .{ tip[0] - head * 0.8, tip[1] } else tip;
            try sc.stroke(&.{ map.apply(.{ c[0] - w / 2, c[1] }), map.apply(end) }, .{ .width = sw, .color = shape.stroke });
            if (shape.kind == .arrow) try sc.fill(&.{ map.apply(tip), map.apply(.{ tip[0] - head, tip[1] - head * 0.6 }), map.apply(.{ tip[0] - head, tip[1] + head * 0.6 }) }, shape.stroke);
        },
    }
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

test "map: the identity places the canvas on an output of its size" {
    const m: Map = .{ .xf = .{}, .view = media.Composite.View.identity(.{ 100, 50 }), .size = .{ 100, 50 } };
    const p = m.apply(.{ 10, 20 });
    try std.testing.expectApproxEqAbs(@as(f32, 10), p[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 20), p[1], 1e-3);
    // Scaled ×2 about the centre: a point 10 px right of it goes 20 px right.
    const s2: Map = .{ .xf = .{ .scale = 2 }, .view = media.Composite.View.identity(.{ 100, 50 }), .size = .{ 100, 50 } };
    try std.testing.expectApproxEqAbs(@as(f32, 70), s2.apply(.{ 60, 25 })[0], 1e-3);
}
