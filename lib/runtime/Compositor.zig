//! A project's picture: one layer showing its video tracks composited on the GPU.
//!
//! Each track is a stream with an off-screen view (a lane: it plans and mixes its
//! frame for each vsync into its own canvas-sized image, transparent where the
//! track has nothing). Every vsync this layer plans all lanes, records the ones
//! with a new frame, then stacks them (media.Composite) bottom → top with each
//! clip's transform as of the frame shown — asked of the owner (`Transforms`), so
//! a transform being dragged shows on the next vsync (`invalidate`), no decoding
//! involved. The layer is letterboxed in its cell at the canvas's aspect.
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
    if (!any and !c.dirty) return null;
    // Nothing drawn yet anywhere: nothing to show.
    if (c.lanes.items.len == 0 or c.lanes.items[0].last_drawn == null) return null;
    c.dirty = false;
    return tag orelse c.lanes.items[0].last_drawn.?;
}

fn recordFn(ctx: *anyopaque, d: rt_mod.Draw) !rt_mod.Waits {
    const c: *Compositor = @ptrCast(@alignCast(ctx));
    var waits: rt_mod.Waits = .{};
    for (c.lanes.items, 0..) |v, i| if (c.fresh[i]) {
        const w = try v.record(c.device, d.cmd);
        for (w.items[0..w.len]) |x| if (waits.len < waits.items.len) {
            waits.items[waits.len] = x;
            waits.len += 1;
        };
    };
    gpu.barrier(d.cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
    var layers: [media.Composite.max_layers]media.Composite.Layer = undefined;
    var n: usize = 0;
    for (c.lanes.items, 0..) |v, i| if (v.last_drawn) |t| {
        layers[n] = .{ .image = v.target.?.sampled, .xf = c.transforms.at(c.transforms.ctx, i, t) };
        n += 1;
    };
    d.device.heap.bind(d.cmd);
    c.composite.record(d.cmd, &d.device.heap, layers[0..n], d.image_index, .{ d.extent.width, d.extent.height });
    // Described as the bottom lane's space (the mixers wrote linear light in it).
    if (c.lanes.items.len > 0) if (c.lanes.items[0].target) |t| c.layer.setSpace(t.space);
    return waits;
}

fn destroyFn(ctx: *anyopaque) void {
    const c: *Compositor = @ptrCast(@alignCast(ctx));
    if (c.on_destroy) |cb| cb.f(cb.ctx);
    c.composite.deinit(&c.device.ctx);
    c.lanes.deinit(c.rt.gpa);
    c.letterbox.deinit();
    c.rt.gpa.destroy(c);
}
