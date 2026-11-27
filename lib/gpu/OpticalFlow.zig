//! The hardware Optical Flow Accelerator (VK_NV_optical_flow): motion vectors
//! between two frames, computed off the shader cores on its own queue.
//!
//! A session owns two luma frames (R8_UNORM, written by the caller's compute as
//! storage images — `frameSlot`) that alternate roles, and the outputs of one run:
//! forward flow (where each block of the input frame went in the reference frame)
//! and backward flow, with costs (higher = less reliable), one vector per grid
//! cell. Vectors are R16G16_SFIXED5 (pixels × 32); shaders read them through an
//! R16G16_SINT view (`forwardSlot` / `backwardSlot`, divide by 32) and the costs as
//! R8_UINT.
//!
//! Images are shared by the main queue (compute writes the frames, reads the
//! flow) and the optical flow queue: concurrent sharing, no ownership transfers;
//! the queues order through timeline semaphores (`run` waits on the frame being
//! written, returns the point after which the flow is ready).
const OpticalFlow = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Heap = @import("Heap.zig");
const Recorder = @import("Recorder.zig");
const Resources = @import("Resources.zig");
const Image = @import("Image.zig");
const root = @import("root.zig");

pub const Grid = enum(u8) { @"1x1" = 1, @"2x2" = 2, @"4x4" = 4, @"8x8" = 8 };
pub const Level = enum { slow, medium, fast };

pub const Options = struct {
    width: u32,
    height: u32,
    grid: Grid = .@"4x4",
    level: Level = .medium,
};

/// Pipeline scope of the accelerator's reads / writes (for barriers / waits).
pub const read_scope: root.Scope = .{ .stage = .{ .optical_flow_nv = true }, .access = .{ .optical_flow_read_nv = true } };
pub const write_scope: root.Scope = .{ .stage = .{ .optical_flow_nv = true }, .access = .{ .optical_flow_write_nv = true } };

const Target = struct { id: Resources.ImageId, image: *Image, view: vk.ImageView, slot: Heap.Index };

/// Where a run writes: forward and backward flow (sampled R16G16_SINT views:
/// pixels × 32) and their costs (R8_UINT). A session has its own; callers that
/// keep flow per frame (a decode slot each) make more with `createOutputs`.
pub const Outputs = struct {
    forward: Target,
    backward: Target,
    forward_cost: Target,
    backward_cost: Target,

    pub fn forwardSlot(o: *const Outputs) Heap.Index {
        return o.forward.slot;
    }
    pub fn backwardSlot(o: *const Outputs) Heap.Index {
        return o.backward.slot;
    }
    pub fn forwardCostSlot(o: *const Outputs) Heap.Index {
        return o.forward_cost.slot;
    }
    pub fn backwardCostSlot(o: *const Outputs) Heap.Index {
        return o.backward_cost.slot;
    }
    fn all(o: *const Outputs) [4]Target {
        return .{ o.forward, o.backward, o.forward_cost, o.backward_cost };
    }
};

ctx: *const Context,
heap: *Heap,
session: vk.OpticalFlowSessionNV,
rec: Recorder,
size: [2]u32,
/// Flow / cost map size (frame size / grid, rounded up).
grid_size: [2]u32,
grid: Grid,
frames: [2]Target,
/// The session's own outputs (runs without explicit ones).
outputs: Outputs,
/// Which frame is the newest (the next run's input); the other is the reference.
newest: u1 = 0,
/// Runs so far.
runs: u64 = 0,
/// A frame of the current sequence exists (the next one can be compared).
primed: bool = false,
/// The next run starts a sequence (no temporal hints from the previous one).
fresh: bool = true,

pub fn init(ctx: *const Context, gpa: std.mem.Allocator, heap: *Heap, o: Options) !OpticalFlow {
    // The device's limits: a size or grid outside them is a programming error.
    var props: vk.PhysicalDeviceOpticalFlowPropertiesNV = .{ .supported_output_grid_sizes = .{}, .supported_hint_grid_sizes = .{}, .hint_supported = .false, .cost_supported = .false, .bidirectional_flow_supported = .false, .global_flow_supported = .false, .min_width = 0, .min_height = 0, .max_width = 0, .max_height = 0, .max_num_regions_of_interest = 0 };
    var p2: vk.PhysicalDeviceProperties2 = .{ .p_next = &props, .properties = undefined };
    ctx.instance.getPhysicalDeviceProperties2(ctx.physical, &p2);
    const grid = gridFlags(o.grid);
    if (grid.toInt() & props.supported_output_grid_sizes.toInt() == 0) return error.GridUnsupported;
    if (props.cost_supported != .true or props.bidirectional_flow_supported != .true) return error.OpticalFlowUnsupported;
    if (o.width < props.min_width or o.height < props.min_height or o.width > props.max_width or o.height > props.max_height) return error.SizeUnsupported;

    const session = try ctx.device.createOpticalFlowSessionNV(&.{
        .width = o.width,
        .height = o.height,
        .image_format = .r8_unorm,
        .flow_vector_format = .r16g16_sfixed5_nv,
        .cost_format = .r8_uint,
        .output_grid_size = grid,
        .hint_grid_size = .{},
        .performance_level = switch (o.level) {
            .slow => .slow_nv,
            .medium => .medium_nv,
            .fast => .fast_nv,
        },
        .flags = .{ .enable_cost_nv = true, .both_directions_nv = true },
    }, null);
    errdefer ctx.device.destroyOpticalFlowSessionNV(session, null);

    const g: u32 = @intFromEnum(o.grid);
    const gs: [2]u32 = .{ (o.width + g - 1) / g, (o.height + g - 1) / g };
    var self: OpticalFlow = .{
        .ctx = ctx,
        .heap = heap,
        .session = session,
        .rec = try Recorder.init(ctx, gpa, ctx.optical_flow),
        .size = .{ o.width, o.height },
        .grid_size = gs,
        .grid = o.grid,
        .frames = undefined,
        .outputs = undefined,
    };
    errdefer self.rec.deinit(ctx);
    self.frames[0] = try self.target("optical flow: frame A", .{ o.width, o.height }, .r8_unorm, .r8_unorm, .{ .input_nv = true }, .{ .storage = true });
    self.frames[1] = try self.target("optical flow: frame B", .{ o.width, o.height }, .r8_unorm, .r8_unorm, .{ .input_nv = true }, .{ .storage = true });
    self.outputs = try self.createOutputs(gpa);
    try self.initLayouts(gpa, &.{ self.frames[0], self.frames[1] });
    return self;
}

/// Another set of outputs for this session's size and grid (GENERAL already).
pub fn createOutputs(self: *OpticalFlow, gpa: std.mem.Allocator) !Outputs {
    const gs = self.grid_size;
    var o: Outputs = undefined;
    o.forward = try self.target("optical flow: forward", gs, .r16g16_sfixed5_nv, .r16g16_sint, .{ .output_nv = true }, .{ .sampled = true });
    o.backward = try self.target("optical flow: backward", gs, .r16g16_sfixed5_nv, .r16g16_sint, .{ .output_nv = true }, .{ .sampled = true });
    o.forward_cost = try self.target("optical flow: forward cost", gs, .r8_uint, .r8_uint, .{ .cost_nv = true }, .{ .sampled = true });
    o.backward_cost = try self.target("optical flow: backward cost", gs, .r8_uint, .r8_uint, .{ .cost_nv = true }, .{ .sampled = true });
    const all = o.all();
    try self.initLayouts(gpa, &all);
    return o;
}

pub fn destroyOutputs(self: *OpticalFlow, o: *const Outputs) void {
    for (o.all()) |t| self.freeTarget(t);
}

/// GENERAL from the start (unified layouts), once, on the main queue.
fn initLayouts(self: *OpticalFlow, gpa: std.mem.Allocator, ts: []const Target) !void {
    var init_rec = try Recorder.init(self.ctx, gpa, self.ctx.main);
    defer init_rec.deinit(self.ctx);
    const cmd = try init_rec.begin(self.ctx);
    for (ts) |t| t.image.initBarrier(cmd, root.Scope.compute_write);
    try init_rec.wait(self.ctx, try init_rec.submit(self.ctx, &.{}, &.{}));
}

fn freeTarget(self: *OpticalFlow, t: Target) void {
    self.heap.release(t.slot);
    self.ctx.device.destroyImageView(t.view, null);
    self.ctx.resources.destroy(self.ctx, .image, t.id);
}

pub fn deinit(self: *OpticalFlow) void {
    self.rec.deinit(self.ctx); // waits for its runs
    for (self.frames) |t| self.freeTarget(t);
    self.destroyOutputs(&self.outputs);
    self.ctx.device.destroyOpticalFlowSessionNV(self.session, null);
}

/// The storage slot to write the next frame's luma into (R8_UNORM, `size`): it
/// becomes the newest frame at the next `run`, the previous newest its reference.
pub fn frameSlot(self: *const OpticalFlow) Heap.Index {
    return self.frames[self.newest ^ 1].slot;
}

/// The frame image `frameSlot` writes (tests upload into it).
pub fn frameImage(self: *const OpticalFlow) *const Image {
    return self.frames[self.newest ^ 1].image;
}


/// Flow between the frame just written (`frameSlot`, the input) and the one before
/// (the reference): forward = where the newest frame's blocks are in the previous
/// one; backward = the reverse. `wait`: the frame's write (e.g. the main queue's
/// timeline point). `cut`: the frame doesn't follow the previous one (scene cut,
/// seek): it only starts a new sequence. Returns the point on `timeline()` after
/// which the flow and costs are written — null when there's no flow yet (a
/// sequence's first frame: nothing to compare against; running the accelerator
/// then would compare with a stale frame, and its vectors would seed the next run
/// as temporal hints).
pub fn run(self: *OpticalFlow, wait: ?vk.SemaphoreSubmitInfo, cut: bool, out: ?*const Outputs) !?u64 {
    self.newest ^= 1;
    if (cut or !self.primed) {
        self.primed = true;
        self.fresh = true;
        return null;
    }
    try self.bind(.input_nv, self.frames[self.newest]);
    try self.bind(.reference_nv, self.frames[self.newest ^ 1]);
    const o = out orelse &self.outputs;
    try self.bind(.flow_vector_nv, o.forward);
    try self.bind(.backward_flow_vector_nv, o.backward);
    try self.bind(.cost_nv, o.forward_cost);
    try self.bind(.backward_cost_nv, o.backward_cost);
    const cmd = try self.rec.begin(self.ctx);
    // The first pair of a sequence has no previous vectors to use as hints.
    cmd.opticalFlowExecuteNV(self.session, &.{ .flags = .{ .disable_temporal_hints_nv = self.fresh }, .region_count = 0, .p_regions = null });
    self.fresh = false;
    var waits: [1]vk.SemaphoreSubmitInfo = undefined;
    var nw: usize = 0;
    if (wait) |w| {
        waits[0] = w;
        waits[0].stage_mask = .{ .optical_flow_nv = true };
        nw = 1;
    }
    self.runs += 1;
    return try self.rec.submit(self.ctx, waits[0..nw], &.{});
}

pub fn timeline(self: *const OpticalFlow) *const @import("Timeline.zig") {
    return &self.rec.timeline;
}

/// GPU time of the latest completed run (ns).
pub fn gpuTimeNs(self: *const OpticalFlow) u64 {
    return self.rec.gpuTimeNs();
}

fn bind(self: *OpticalFlow, point: vk.OpticalFlowSessionBindingPointNV, t: Target) !void {
    try self.ctx.device.bindOpticalFlowSessionImageNV(self.session, point, t.view, .general);
}

fn gridFlags(g: Grid) vk.OpticalFlowGridSizeFlagsNV {
    return switch (g) {
        .@"1x1" => .{ .@"1x1_nv" = true },
        .@"2x2" => .{ .@"2x2_nv" = true },
        .@"4x4" => .{ .@"4x4_nv" = true },
        .@"8x8" => .{ .@"8x8_nv" = true },
    };
}

/// An image the session uses (`of_usage`) and shaders see (`usage`, through a
/// view of `shader_format`), shared by the main and optical flow queues.
fn target(self: *OpticalFlow, label: []const u8, size: [2]u32, format: vk.Format, shader_format: vk.Format, of_usage: vk.OpticalFlowUsageFlagsNV, usage: vk.ImageUsageFlags) !Target {
    const ctx = self.ctx;
    const info: vk.OpticalFlowImageFormatInfoNV = .{ .usage = of_usage };
    const mutable = shader_format != format;
    const id = try ctx.resources.createImage(ctx, label, .{
        .format = format,
        .extent = .{ .width = size[0], .height = size[1] },
        .usage = usage,
        .tiling = .host, // host-transferable too (tests upload frames, read flow)
        .flags = .{ .mutable_format = mutable },
        .p_next = &info,
        .queue_families = &.{ ctx.main.family, ctx.optical_flow.family },
    });
    errdefer ctx.resources.destroy(ctx, .image, id);
    const img = ctx.resources.get(.image, id);
    // The session's view: the image's own format.
    const view = try ctx.device.createImageView(&.{
        .image = img.handle,
        .view_type = .@"2d",
        .format = format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = Image.range(),
    }, null);
    errdefer ctx.device.destroyImageView(view, null);
    const kind: Heap.Kind = if (usage.storage) .storage else .sampled;
    return .{ .id = id, .image = img, .view = view, .slot = try self.heap.image(ctx, kind, img.handle, shader_format) };
}

test "optical flow: a shifted frame's motion, forward and backward; GPU time" {
    const gpa = std.testing.allocator;
    var single: root.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    const n = 256;
    var of = try OpticalFlow.init(ctx, gpa, &heap, .{ .width = n, .height = n });
    defer of.deinit();
    // Smooth multi-scale texture (what video looks like: the accelerator searches
    // coarse to fine, so pure high-frequency noise would leave it nothing at the
    // coarse levels), then the same moved (+6, +4).
    var a: [n * n]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(3);
    var noise: [n * n]f32 = undefined;
    for (&noise) |*v| v.* = rng.random().float(f32);
    var acc: [n * n]f32 = @splat(0);
    for ([_]usize{ 2, 5, 11, 23 }) |r| {
        // Box blur of radius r (separable, wrapping), added with weight r.
        var tmp: [n * n]f32 = undefined;
        for (0..n) |y| for (0..n) |x| {
            var sum: f32 = 0;
            for (0..2 * r + 1) |k| sum += noise[y * n + (x + n + k - r) % n];
            tmp[y * n + x] = sum / @as(f32, @floatFromInt(2 * r + 1));
        };
        for (0..n) |y| for (0..n) |x| {
            var sum: f32 = 0;
            for (0..2 * r + 1) |k| sum += tmp[((y + n + k - r) % n) * n + x];
            acc[y * n + x] += sum / @as(f32, @floatFromInt(2 * r + 1)) * @as(f32, @floatFromInt(r));
        };
    }
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    for (acc) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    for (&a, acc) |*o, v| o.* = @intFromFloat((v - lo) / (hi - lo) * 255);
    var b: [n * n]u8 = undefined;
    for (0..n) |y| for (0..n) |x| {
        const sx = @as(i32, @intCast(x)) - 6;
        const sy = @as(i32, @intCast(y)) - 4;
        b[y * n + x] = if (sx >= 0 and sy >= 0) a[@as(usize, @intCast(sy)) * n + @as(usize, @intCast(sx))] else 0;
    };
    try of.frameImage().upload(ctx, &a);
    try std.testing.expectEqual(@as(?u64, null), try of.run(null, true, null)); // a sequence's first frame
    try of.frameImage().upload(ctx, &b);
    try of.rec.wait(ctx, (try of.run(null, false, null)).?);
    const g = of.grid_size;
    const flow = try gpa.alloc([2]i16, g[0] * g[1]);
    defer gpa.free(flow);
    const Avg = struct {
        fn interior(f: []const [2]i16, gs: [2]u32) [2]f32 {
            var sum: [2]f64 = .{ 0, 0 };
            var cnt: f64 = 0;
            for (8..gs[1] - 8) |y| for (8..gs[0] - 8) |x| {
                const v = f[y * gs[0] + x];
                sum[0] += @as(f64, @floatFromInt(v[0])) / 32;
                sum[1] += @as(f64, @floatFromInt(v[1])) / 32;
                cnt += 1;
            };
            return .{ @floatCast(sum[0] / cnt), @floatCast(sum[1] / cnt) };
        }
    };
    try of.outputs.forward.image.readback(ctx, std.mem.sliceAsBytes(flow));
    const fw = Avg.interior(flow, g);

    try of.outputs.backward.image.readback(ctx, std.mem.sliceAsBytes(flow));
    const bw = Avg.interior(flow, g);
    std.debug.print("optical flow 256²: forward ({d:.2}, {d:.2}) backward ({d:.2}, {d:.2}), {d:.3} ms\n", .{ fw[0], fw[1], bw[0], bw[1], @as(f64, @floatFromInt(of.gpuTimeNs())) / 1e6 });
    // The newest frame (b) moved +6,+4 from a: its blocks are at −6,−4 in a.
    try std.testing.expectApproxEqAbs(@as(f32, -6), fw[0], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, -4), fw[1], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 6), bw[0], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 4), bw[1], 0.5);

    // Cost at 1080p (the accelerator's time for one bidirectional run, 4×4 medium).
    var hd = try OpticalFlow.init(ctx, gpa, &heap, .{ .width = 1920, .height = 1080 });
    defer hd.deinit();
    var best: u64 = std.math.maxInt(u64);
    for (0..8) |i| {
        if (try hd.run(null, false, null)) |v| {
            try hd.rec.wait(ctx, v);
            if (i > 1) best = @min(best, hd.gpuTimeNs());
        }
    }
    std.debug.print("optical flow 1080p 4x4 medium, both directions: {d:.3} ms\n", .{@as(f64, @floatFromInt(best)) / 1e6});
}
