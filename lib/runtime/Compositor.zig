//! A project's picture: one layer showing its video tracks composited on the GPU.
//!
//! Each track is a stream with an off-screen view (a lane: it plans and mixes its
//! frame for each vsync into its own canvas-sized image, transparent where the
//! track has nothing). Every vsync this layer plans all lanes, records the ones
//! with a new frame, then stacks them (media.Composite) bottom → top with each
//! clip's transform as of the frame shown — asked of the owner (`Transforms`), so
//! a transform being dragged shows on the next vsync (`invalidate`), no decoding
//! involved. The layer is letterboxed in its cell at the canvas's aspect.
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

pub const Transforms = struct {
    ctx: *anyopaque,
    /// The transform of lane `lane`'s clip at media time `t` (the frame it shows).
    at: *const fn (ctx: *anyopaque, lane: usize, t: i64) media.Composite.Transform,
};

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
held: ?struct { id: gpu.ImageId, image: *gpu.Image, storage: gpu.Heap.Index, sampled: gpu.Heap.Index } = null,
letterbox: flex.Node,
fit: [4]f32 = .{ 0, 0, 0, 0 },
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

/// Where the picture is, in the window's logical units (x, y, w, h).
pub fn placement(c: *const Compositor) ?[4]f32 {
    if (c.fit[2] < 1) return null;
    const r = c.letterbox.absolute();
    return .{ r.x, r.y, r.w, r.h };
}

/// Per tick: fit the picture into its cell (as Video does).
pub fn update(c: *Compositor) void {
    const cell = c.letterbox.parentRect() orelse return;
    if (cell.w < 1 or cell.h < 1) return;
    const fit = Video.fitBox(cell.w, cell.h, @as(f32, @floatFromInt(c.canvas[0])) / @as(f32, @floatFromInt(c.canvas[1])));
    if (std.meta.eql(fit, c.fit)) return;
    c.letterbox.setStyle(.{ .absolute = true, .inset = .{ .left = fit[0], .top = fit[1] }, .width = .{ .points = fit[2] }, .height = .{ .points = fit[3] } });
    c.fit = fit;
    c.dirty = true;
}

fn extentFn(ctx: *anyopaque) ?vk.Extent2D {
    const c: *Compositor = @ptrCast(@alignCast(ctx));
    return .{ .width = c.canvas[0], .height = c.canvas[1] };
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
    if (c.held == null) {
        const id = try gctx.resources.createImage(gctx, "compositor: held composite", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = c.canvas[0], .height = c.canvas[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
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
    if (c.consistent()) {
        var layers: [media.Composite.max_layers]media.Composite.Layer = undefined;
        var n: usize = 0;
        for (c.lanes.items, 0..) |v, i| if (v.last_drawn) |t| {
            layers[n] = .{ .image = v.target.?.sampled, .xf = c.transforms.at(c.transforms.ctx, i, t) };
            n += 1;
        };
        // (The held image's previous reader — the last draw's copy — comes first.)
        gpu.barrier(d.cmd, gpu.Scope.compute_sample, gpu.Scope.compute_write);
        c.composite.record(d.cmd, &d.device.heap, layers[0..n], held.storage, c.canvas);
        gpu.barrier(d.cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
        c.dirty = false;
    }
    // The held composite onto the layer (one untransformed layer).
    c.composite.record(d.cmd, &d.device.heap, &.{.{ .image = held.sampled }}, d.image_index, .{ d.extent.width, d.extent.height });
    // Described as the bottom lane's space (the mixers wrote linear light in it).
    if (c.lanes.items.len > 0) if (c.lanes.items[0].target) |t| c.layer.setSpace(t.space);
    return waits;
}

fn destroyFn(ctx: *anyopaque) void {
    const c: *Compositor = @ptrCast(@alignCast(ctx));
    if (c.on_destroy) |cb| cb.f(cb.ctx);
    if (c.held) |h| {
        c.device.heap.release(h.storage);
        c.device.heap.release(h.sampled);
        c.device.ctx.resources.destroy(&c.device.ctx, .image, h.id);
    }
    c.composite.deinit(&c.device.ctx);
    c.lanes.deinit(c.rt.gpa);
    c.letterbox.deinit();
    c.rt.gpa.destroy(c);
}
