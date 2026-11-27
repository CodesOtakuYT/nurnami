//! A project's picture: one layer showing its video tracks composited on the GPU.
//!
//! Each track is a stream with an off-screen view (a lane: it plans and mixes its
//! frame for each vsync into its own canvas-sized image, transparent where the
//! track has nothing). Every vsync this layer plans all lanes, records the ones
//! with a new frame, then stacks them (media.Composite) bottom → top with each
//! clip's transform as of the frame shown — asked of the owner (`Transforms`), so
//! a transform being dragged shows on the next vsync (`invalidate`), no decoding
//! involved. The layer fills its cell: an infinite canvas — the project frame
//! seen through a view (centre and zoom: fitted until zoomed or panned), what
//! lies outside the frame dimmed around it.
//!
//! Only consistent sets are composited: while any lane is still landing a seek
//! (its frame for the new position not drawn yet), the last composite stays on
//! screen — else tracks at different positions (or a stale gap) would show
//! stacked together and seem to swap while scrubbing. The composite goes to an
//! image kept for that (`held`), copied to the layer each draw.
const Compositor = @This();
const std = @import("std");
const rt_mod = @import("root.zig");
const gpu = @import("gpu");
const media = @import("media");
const flex = @import("flex");
const Video = @import("Video.zig");
const vk = gpu.vk;

const Held = struct { id: gpu.ImageId, image: *gpu.Image, storage: gpu.Heap.Index, sampled: gpu.Heap.Index };

pub const Transforms = struct {
    ctx: *anyopaque,
    /// The transform of lane `lane`'s clip at media time `t` (the frame it shows).
    at: *const fn (ctx: *anyopaque, lane: usize, t: i64) media.Composite.Transform,
    /// A picture the host draws itself (a title) shown on lane `lane` at `t` in
    /// place of its decoded frame; null: the frame.
    image: ?*const fn (ctx: *anyopaque, lane: usize, t: i64) ?gpu.Heap.Index = null,
    /// Before compositing: the host records what it draws (its images readable by
    /// compute shaders after).
    prepare: ?*const fn (ctx: *anyopaque, p: Prepare) anyerror!void = null,
    /// The virtual camera at media time `t`.
    camera: ?*const fn (ctx: *anyopaque, t: i64) media.Composite.Camera = null,
};

/// What the host draws for, before compositing: the media time composited, each
/// lane's own (the time its layer's image and transform are asked for: null, a
/// lane with nothing drawn yet), the view the output sees the canvas through,
/// the output's size.
pub const Prepare = struct { ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder, cmd: gpu.vk.CommandBufferProxy, t: i64 = 0, times: []const ?i64 = &.{}, view: media.Composite.View, size: [2]u32 };

rt: *rt_mod.Runtime,
device: *rt_mod.Device,
layer: *rt_mod.Layer,
/// Bottom → top.
lanes: std.ArrayList(*Video) = .empty,
fresh: [media.Composite.max_layers]bool = @splat(false),
canvas: [2]u32,
composite: media.Composite,
transforms: Transforms,
/// Recomposite on the next vsync even without new frames.
dirty: bool = true,
/// The last consistent composite (canvas-sized, linear premultiplied).
held: ?Held = null,
/// The cell the layer fills (its layout node).
letterbox: flex.Node,
fit: [4]f32 = .{ 0, 0, 0, 0 },
/// The view: the canvas point at the centre, output pixels per canvas pixel;
/// `fitted`: follow the cell (the whole frame, with a margin).
view_centre: [2]f32 = .{ 0, 0 },
view_zoom: f32 = 1,
fitted: bool = true,
/// The held image's size (it follows the output's).
held_size: [2]u32 = .{ 0, 0 },
/// Called when the layer goes (its owner tears the lanes down).
on_destroy: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void } = null,

pub fn create(rt: *rt_mod.Runtime, parent: *rt_mod.Layer, cell: flex.Node, canvas: [2]u32, transforms: Transforms) !*Compositor {
    const c = try rt.gpa.create(Compositor);
    errdefer rt.gpa.destroy(c);
    const n = flex.Node.init(.{ .absolute = true, .hidden = true });
    cell.add(n);
    errdefer n.deinit();
    c.* = .{ .rt = rt, .device = parent.device, .layer = undefined, .canvas = canvas, .composite = try media.Composite.init(&parent.device.ctx), .transforms = transforms, .letterbox = n };
    errdefer c.composite.deinit(&parent.device.ctx);
    c.layer = try parent.addChild(.{ .width = canvas[0], .height = canvas[1], .node = n, .content = .{ .custom = .{
        .ctx = c,
        .extent = extentFn,
        .plan = planFn,
        .record = recordFn,
        .destroy = destroyFn,
    } } });
    return c;
}

/// Destroys the layer (and through `on_destroy`, the lanes' owner tears them down).
pub fn destroy(c: *Compositor) void {
    c.layer.destroy();
}

pub fn addLane(c: *Compositor, v: *Video) !void {
    std.debug.assert(c.lanes.items.len < media.Composite.max_layers);
    try c.lanes.append(c.rt.gpa, v);
    c.dirty = true;
}

/// The top lane goes (the caller destroys its view after).
pub fn popLane(c: *Compositor) ?*Video {
    c.dirty = true;
    return c.lanes.pop();
}

/// Transforms changed: composite again on the next vsync.
pub fn invalidate(c: *Compositor) void {
    c.dirty = true;
}

/// Output pixels per logical unit (the surface's scale).
fn scale(c: *const Compositor) f32 {
    return @as(f32, @floatFromInt(c.layer.surface.scale120())) / 120.0;
}

/// The output's size in pixels.
fn outSize(c: *const Compositor) [2]f32 {
    const k = c.scale();
    return .{ @max(1, @round(c.fit[2] * k)), @max(1, @round(c.fit[3] * k)) };
}

/// Where the project frame is, in the window's logical units (x, y, w, h).
pub fn placement(c: *const Compositor) ?[4]f32 {
    if (c.fit[2] < 1) return null;
    const r = c.letterbox.absolute();
    const k = c.scale();
    const out = c.outSize();
    const z = c.view_zoom / k; // logical units per canvas pixel
    const cw = @as(f32, @floatFromInt(c.canvas[0]));
    const ch = @as(f32, @floatFromInt(c.canvas[1]));
    return .{ r.x + out[0] / k / 2 - c.view_centre[0] * z, r.y + out[1] / k / 2 - c.view_centre[1] * z, cw * z, ch * z };
}

/// Back to the whole frame, fitted.
pub fn fitView(c: *Compositor) void {
    c.fitted = true;
    c.refit();
}

/// Zoom by `factor` keeping the canvas point under window point `at` (logical) put.
pub fn zoomAt(c: *Compositor, at: [2]f32, factor: f32) void {
    const pl = c.placement() orelse return;
    const z0 = pl[2] / @as(f32, @floatFromInt(c.canvas[0])); // logical per canvas px
    const p: [2]f32 = .{ (at[0] - pl[0]) / z0, (at[1] - pl[1]) / z0 }; // canvas point
    const nz = std.math.clamp(c.view_zoom * factor, 0.02, 64);
    // Keep p under `at`: centre moves so (p - centre)·zoom stays the same offset.
    const f = c.view_zoom / nz;
    c.view_centre = .{ p[0] + (c.view_centre[0] - p[0]) * f, p[1] + (c.view_centre[1] - p[1]) * f };
    c.view_zoom = nz;
    c.fitted = false;
    c.dirty = true;
}

/// Pan by `d` logical units (the picture moves with the pointer).
pub fn pan(c: *Compositor, d: [2]f32) void {
    const k = c.scale();
    c.view_centre = .{ c.view_centre[0] - d[0] * k / c.view_zoom, c.view_centre[1] - d[1] * k / c.view_zoom };
    c.fitted = false;
    c.dirty = true;
}

fn refit(c: *Compositor) void {
    const out = c.outSize();
    const cw = @as(f32, @floatFromInt(c.canvas[0]));
    const ch = @as(f32, @floatFromInt(c.canvas[1]));
    c.view_zoom = @min(out[0] / cw, out[1] / ch) * 0.94;
    c.view_centre = .{ cw / 2, ch / 2 };
    c.dirty = true;
}

/// Per tick: the layer fills its cell (as laid out last tick).
pub fn update(c: *Compositor) void {
    const cell = c.letterbox.parentRect() orelse return;
    if (cell.w < 1 or cell.h < 1) return;
    const fit: [4]f32 = .{ 0, 0, @round(cell.w), @round(cell.h) };
    if (std.meta.eql(fit, c.fit)) return;
    c.letterbox.setStyle(.{ .absolute = true, .inset = .{ .left = 0, .top = 0 }, .width = .{ .points = fit[2] }, .height = .{ .points = fit[3] } });
    c.fit = fit;
    if (c.fitted) c.refit();
    c.dirty = true;
}

fn extentFn(ctx: *anyopaque) ?vk.Extent2D {
    const c: *Compositor = @ptrCast(@alignCast(ctx));
    if (c.fit[2] < 1) return null;
    const o = c.outSize();
    return .{ .width = @intFromFloat(o[0]), .height = @intFromFloat(o[1]) };
}

/// Every lane shows a frame for its stream's current position (none is landing a
/// seek still).
fn consistent(c: *const Compositor) bool {
    for (c.lanes.items) |v| {
        const s = v.stream;
        if (s.awaiting != null or v.last_drawn == null) return false;
        if (s.mode == .hold and s.landed == null) return false;
    }
    return true;
}

fn planFn(ctx: *anyopaque, scanout_ns: i64) !?i64 {
    const c: *Compositor = @ptrCast(@alignCast(ctx));
    var any = false;
    var tag: ?i64 = null;
    for (c.lanes.items, 0..) |v, i| {
        const t = try v.plan(scanout_ns);
        c.fresh[i] = t != null;
        if (t) |x| {
            any = true;
            if (tag == null) tag = x;
        }
    }
    // Lanes with a new frame are recorded (their images stay current); the
    // composite itself waits for a consistent set (recordFn).
    if (!any and !c.dirty) return null;
    // Nothing drawn yet anywhere: nothing to show.
    if (c.lanes.items.len == 0 or c.lanes.items[0].last_drawn == null) return null;
    return tag orelse c.lanes.items[0].last_drawn.?;
}

fn recordFn(ctx: *anyopaque, d: rt_mod.Draw) !rt_mod.Waits {
    const c: *Compositor = @ptrCast(@alignCast(ctx));
    const gctx = &d.device.ctx;
    const size: [2]u32 = .{ d.extent.width, d.extent.height };
    if (c.held != null and !std.meta.eql(c.held_size, size)) {
        c.freeHeld(c.held.?); // after the frames that read it
        c.held = null;
        c.dirty = true;
    }
    if (c.held == null) {
        c.held_size = size;
        const id = try gctx.resources.createImage(gctx, "compositor: held composite", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = size[0], .height = size[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
        const img = gctx.resources.get(.image, id);
        img.initBarrier(d.cmd, gpu.Scope.compute_write);
        c.held = .{ .id = id, .image = img, .storage = try d.device.heap.image(gctx, .storage, img.handle, img.format), .sampled = try d.device.heap.image(gctx, .sampled, img.handle, img.format) };
    }
    const held = c.held.?;
    var waits: rt_mod.Waits = .{};
    for (c.lanes.items, 0..) |v, i| if (c.fresh[i]) {
        const w = try v.record(c.device, d.cmd);
        for (w.items[0..w.len]) |x| if (waits.len < waits.items.len) {
            waits.items[waits.len] = x;
            waits.len += 1;
        };
    };
    gpu.barrier(d.cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
    d.device.heap.bind(d.cmd);
    if (c.consistent() or c.dirty) {
        const cam0: media.Composite.Camera = if (c.transforms.camera) |f| (if (c.lanes.items.len > 0) (if (c.lanes.items[0].last_drawn) |t| f(c.transforms.ctx, t) else .{}) else .{}) else .{};
        const view0: media.Composite.View = .{ .canvas = c.canvas, .centre = c.view_centre, .zoom = c.view_zoom, .outside = 0.35, .camera = cam0 };
        if (c.transforms.prepare) |prep| {
            const t0: i64 = if (c.lanes.items.len > 0) c.lanes.items[0].last_drawn orelse 0 else 0;
            var times: [media.Composite.max_layers]?i64 = undefined;
            for (c.lanes.items, 0..) |v, i| times[i] = v.last_drawn;
            try prep(c.transforms.ctx, .{ .ctx = gctx, .heap = &d.device.heap, .rec = &d.device.rec, .cmd = d.cmd, .t = t0, .times = times[0..c.lanes.items.len], .view = view0, .size = size });
            d.device.heap.bind(d.cmd);
        }
        var layers: [media.Composite.max_layers]media.Composite.Layer = undefined;
        var n: usize = 0;
        for (c.lanes.items, 0..) |v, i| if (v.last_drawn) |t| {
            const own = if (c.transforms.image) |f| f(c.transforms.ctx, i, t) else null;
            layers[n] = .{ .image = own orelse v.target.?.sampled, .xf = c.transforms.at(c.transforms.ctx, i, t) };
            n += 1;
        };
        // (The held image's previous reader — the last draw's copy — comes first.)
        gpu.barrier(d.cmd, gpu.Scope.compute_sample, gpu.Scope.compute_write);
        try c.composite.record(gctx, &d.device.rec, d.cmd, &d.device.heap, layers[0..n], held.storage, size, view0);
        gpu.barrier(d.cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
        c.dirty = false;
    }
    // The held composite onto the layer (one untransformed layer).
    try c.composite.record(gctx, &d.device.rec, d.cmd, &d.device.heap, &.{.{ .image = held.sampled }}, d.image_index, size, media.Composite.View.identity(size));
    // Described as the bottom lane's space (the mixers wrote linear light in it).
    if (c.lanes.items.len > 0) if (c.lanes.items[0].target) |t| c.layer.setSpace(t.space);
    return waits;
}

/// Frames that read it may still be in flight: through the retire queue.
fn freeHeld(c: *Compositor, h: Held) void {
    const d = c.device;
    d.retire(.{ .heap_slot = .{ .heap = &d.heap, .index = h.storage } });
    d.retire(.{ .heap_slot = .{ .heap = &d.heap, .index = h.sampled } });
    d.retire(.{ .image = h.id });
}

fn destroyFn(ctx: *anyopaque) void {
    const c: *Compositor = @ptrCast(@alignCast(ctx));
    if (c.on_destroy) |cb| cb.f(cb.ctx);
    if (c.held) |h| c.freeHeld(h);
    c.device.retire(.{ .shader = c.composite.shader.id });
    c.device.retire(.{ .buffer = c.composite.layers });
    c.lanes.deinit(c.rt.gpa);
    c.letterbox.deinit();
    c.rt.gpa.destroy(c);
}
