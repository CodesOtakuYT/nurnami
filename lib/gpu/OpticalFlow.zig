//! The hardware Optical Flow Accelerator (VK_NV_optical_flow): motion vectors
//! between two frames, computed off the shader cores on its own queue.
//!
//! Two passes per pair, as codotaka2's Flow.zig measured best: a coarse pass at
//! half resolution (forward only) whose 4×4-grid vectors line up 1:1 with the full
//! pass's 8×8 hint grid, so they're copied in as hints (an image can't be both an
//! output and a hint) — the full pass searches around them, roughly doubling the
//! reach; then the full pass: bidirectional 4×4-grid vectors, costs and a global
//! (camera) vector, at the slow (best) level. Each pass is its own session, so the
//! accelerator's temporal hints come from the previous pair of the same sequence.
//!
//! The caller writes each frame's luma (R8_UNORM storage images, `frameSlot` and
//! `coarseSlot`: the estimation size and half of it — the size must be a multiple
//! of 16 so the grids line up). Results are copied into caller-owned `Outputs`
//! in plain shader formats: vectors R16G16_SINT (S10.5: pixels × 32), costs
//! R8_UINT, the global vector a 1×1 R16G16_SINT. Shaders never read the
//! accelerator's formats (sampling R16G16_SFIXED5 returns unscaled values on
//! NVIDIA, and alias views of its outputs are garbage — codotaka2's findings).
//!
//! Images are shared concurrently by the main and optical flow queues; the
//! frames' writes are waited on (`run`), the copies finish before its returned
//! timeline point.
const OpticalFlow = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Heap = @import("Heap.zig");
const Recorder = @import("Recorder.zig");
const Resources = @import("Resources.zig");
const Image = @import("Image.zig");
const root = @import("root.zig");
const SpinLock = @import("sys").SpinLock;

/// NVIDIA's driver crashes recording optical flow on several sessions from
/// several threads at once (segfault in vkCmdOpticalFlowExecuteNV — reproduced
/// with concurrent tracking jobs), internally synchronized queue or not. Every
/// run's bind → record → submit holds this; the accelerator still runs what's
/// queued back to back. (Process-wide: one accelerator per GPU, one GPU here.)
var record_lock: SpinLock = .{};

pub const Grid = enum(u8) { @"1x1" = 1, @"2x2" = 2, @"4x4" = 4, @"8x8" = 8 };
pub const Level = enum { slow, medium, fast };

/// Output grid (4×4), and the hint grid the coarse pass feeds (8×8).
pub const grid: u32 = 4;

pub const Options = struct {
    /// Estimation size (luma frames): a multiple of 16.
    width: u32,
    height: u32,
    level: Level = .slow,
};

const Target = struct { id: Resources.ImageId, image: *Image, view: vk.ImageView, slot: ?Heap.Index };

/// Where a run's results go, in shader formats: forward (newest → previous) and
/// backward vectors, their costs, the global vector.
pub const Outputs = struct {
    forward: Target,
    backward: Target,
    forward_cost: Target,
    backward_cost: Target,
    global: Target,

    pub fn forwardSlot(o: *const Outputs) Heap.Index {
        return o.forward.slot.?;
    }
    pub fn backwardSlot(o: *const Outputs) Heap.Index {
        return o.backward.slot.?;
    }
    pub fn forwardCostSlot(o: *const Outputs) Heap.Index {
        return o.forward_cost.slot.?;
    }
    pub fn backwardCostSlot(o: *const Outputs) Heap.Index {
        return o.backward_cost.slot.?;
    }
    pub fn globalSlot(o: *const Outputs) Heap.Index {
        return o.global.slot.?;
    }
    fn all(o: *const Outputs) [5]Target {
        return .{ o.forward, o.backward, o.forward_cost, o.backward_cost, o.global };
    }
};

ctx: *const Context,
heap: *Heap,
coarse: vk.OpticalFlowSessionNV,
full: vk.OpticalFlowSessionNV,
rec: Recorder,
size: [2]u32,
/// Vector / cost map size (estimation size / 4).
grid_size: [2]u32,
frames: [2]Target,
coarse_frames: [2]Target,
/// The coarse pass's output, the full pass's hints (a copy of it), and the full
/// pass's own outputs (copied into the caller's Outputs).
coarse_out: Target,
hints: Target,
out_forward: Target,
out_backward: Target,
out_cost: Target,
out_back_cost: Target,
out_global: Target,
/// The session's own result images (runs without explicit outputs; tests).
outputs: Outputs,
/// Which frame is the newest (the next run's input); the other is the reference.
newest: u1 = 0,
runs: u64 = 0,
/// A frame of the current sequence exists (the next one can be compared).
primed: bool = false,
/// The next run starts a sequence (no temporal hints from the previous one).
fresh: bool = true,

pub fn init(ctx: *const Context, gpa: std.mem.Allocator, heap: *Heap, o: Options) !OpticalFlow {
    if (o.width % 16 != 0 or o.height % 16 != 0) return error.SizeNotMultipleOf16;
    var props: vk.PhysicalDeviceOpticalFlowPropertiesNV = .{ .supported_output_grid_sizes = .{}, .supported_hint_grid_sizes = .{}, .hint_supported = .false, .cost_supported = .false, .bidirectional_flow_supported = .false, .global_flow_supported = .false, .min_width = 0, .min_height = 0, .max_width = 0, .max_height = 0, .max_num_regions_of_interest = 0 };
    var p2: vk.PhysicalDeviceProperties2 = .{ .p_next = &props, .properties = undefined };
    ctx.instance.getPhysicalDeviceProperties2(ctx.physical, &p2);
    if (!props.supported_output_grid_sizes.@"4x4_nv" or !props.supported_hint_grid_sizes.@"8x8_nv") return error.GridUnsupported;
    if (props.hint_supported != .true or props.cost_supported != .true or props.bidirectional_flow_supported != .true or props.global_flow_supported != .true) return error.OpticalFlowUnsupported;
    if (o.width / 2 < props.min_width or o.height / 2 < props.min_height or o.width > props.max_width or o.height > props.max_height) return error.SizeUnsupported;

    const coarse = try ctx.device.createOpticalFlowSessionNV(&.{
        .width = o.width / 2,
        .height = o.height / 2,
        .image_format = .r8_unorm,
        .flow_vector_format = .r16g16_sfixed5_nv,
        .cost_format = .undefined,
        .output_grid_size = .{ .@"4x4_nv" = true },
        .hint_grid_size = .{},
        .performance_level = .medium_nv,
        .flags = .{},
    }, null);
    errdefer ctx.device.destroyOpticalFlowSessionNV(coarse, null);
    const full = try ctx.device.createOpticalFlowSessionNV(&.{
        .width = o.width,
        .height = o.height,
        .image_format = .r8_unorm,
        .flow_vector_format = .r16g16_sfixed5_nv,
        .cost_format = .r8_uint,
        .output_grid_size = .{ .@"4x4_nv" = true },
        .hint_grid_size = .{ .@"8x8_nv" = true },
        .performance_level = switch (o.level) {
            .slow => .slow_nv,
            .medium => .medium_nv,
            .fast => .fast_nv,
        },
        .flags = .{ .enable_hint_nv = true, .enable_cost_nv = true, .both_directions_nv = true, .enable_global_flow_nv = true },
    }, null);
    errdefer ctx.device.destroyOpticalFlowSessionNV(full, null);

    const gs: [2]u32 = .{ o.width / grid, o.height / grid };
    var self: OpticalFlow = undefined;
    self = .{
        .ctx = ctx,
        .heap = heap,
        .coarse = coarse,
        .full = full,
        .rec = try Recorder.init(ctx, gpa, ctx.optical_flow),
        .size = .{ o.width, o.height },
        .grid_size = gs,
        .frames = undefined,
        .coarse_frames = undefined,
        .coarse_out = undefined,
        .hints = undefined,
        .out_forward = undefined,
        .out_backward = undefined,
        .out_cost = undefined,
        .out_back_cost = undefined,
        .out_global = undefined,
        .outputs = undefined,
    };
    errdefer self.rec.deinit(ctx);
    const sf: vk.Format = .r16g16_sfixed5_nv;
    const half: [2]u32 = .{ o.width / 2, o.height / 2 };
    for (0..2) |i| {
        self.frames[i] = try self.target("optical flow: frame", .{ o.width, o.height }, .r8_unorm, .{ .input_nv = true }, .{ .storage = true }, .storage);
        self.coarse_frames[i] = try self.target("optical flow: coarse frame", half, .r8_unorm, .{ .input_nv = true }, .{ .storage = true }, .storage);
    }
    self.coarse_out = try self.target("optical flow: coarse vectors", .{ half[0] / grid, half[1] / grid }, sf, .{ .output_nv = true }, .{ .transfer_src = true, .sampled = true }, null);
    self.hints = try self.target("optical flow: hints", .{ o.width / 8, o.height / 8 }, sf, .{ .hint_nv = true }, .{ .transfer_dst = true, .sampled = true }, null);
    self.out_forward = try self.target("optical flow: forward", gs, sf, .{ .output_nv = true }, .{ .transfer_src = true, .sampled = true }, null);
    self.out_backward = try self.target("optical flow: backward", gs, sf, .{ .output_nv = true }, .{ .transfer_src = true, .sampled = true }, null);
    self.out_cost = try self.target("optical flow: cost", gs, .r8_uint, .{ .cost_nv = true }, .{ .transfer_src = true, .sampled = true }, null);
    self.out_back_cost = try self.target("optical flow: backward cost", gs, .r8_uint, .{ .cost_nv = true }, .{ .transfer_src = true, .sampled = true }, null);
    self.out_global = try self.target("optical flow: global", .{ 1, 1 }, sf, .{ .global_flow_nv = true }, .{ .transfer_src = true, .sampled = true }, null);
    const internal = [_]Target{ self.frames[0], self.frames[1], self.coarse_frames[0], self.coarse_frames[1], self.coarse_out, self.hints, self.out_forward, self.out_backward, self.out_cost, self.out_back_cost, self.out_global };
    try self.initLayouts(gpa, &internal);
    self.outputs = try self.createOutputs(gpa);

    try self.bind(coarse, .flow_vector_nv, self.coarse_out);
    try self.bind(full, .hint_nv, self.hints);
    try self.bind(full, .flow_vector_nv, self.out_forward);
    try self.bind(full, .backward_flow_vector_nv, self.out_backward);
    try self.bind(full, .cost_nv, self.out_cost);
    try self.bind(full, .backward_cost_nv, self.out_back_cost);
    try self.bind(full, .global_flow_nv, self.out_global);
    return self;
}

pub fn deinit(self: *OpticalFlow) void {
    self.rec.deinit(self.ctx); // waits for its runs
    for ([_]Target{ self.frames[0], self.frames[1], self.coarse_frames[0], self.coarse_frames[1], self.coarse_out, self.hints, self.out_forward, self.out_backward, self.out_cost, self.out_back_cost, self.out_global }) |t| self.freeTarget(t);
    self.destroyOutputs(&self.outputs);
    self.ctx.device.destroyOpticalFlowSessionNV(self.coarse, null);
    self.ctx.device.destroyOpticalFlowSessionNV(self.full, null);
}

/// A set of results for this session's size (shader formats; GENERAL already).
pub fn createOutputs(self: *OpticalFlow, gpa: std.mem.Allocator) !Outputs {
    const gs = self.grid_size;
    const u: vk.ImageUsageFlags = .{ .transfer_dst = true, .sampled = true };
    var o: Outputs = undefined;
    o.forward = try self.target("optical flow: forward (shader)", gs, .r16g16_sint, null, u, .sampled);
    o.backward = try self.target("optical flow: backward (shader)", gs, .r16g16_sint, null, u, .sampled);
    o.forward_cost = try self.target("optical flow: cost (shader)", gs, .r8_uint, null, u, .sampled);
    o.backward_cost = try self.target("optical flow: backward cost (shader)", gs, .r8_uint, null, u, .sampled);
    o.global = try self.target("optical flow: global (shader)", .{ 1, 1 }, .r16g16_sint, null, u, .sampled);
    const all = o.all();
    try self.initLayouts(gpa, &all);
    return o;
}

pub fn destroyOutputs(self: *OpticalFlow, o: *const Outputs) void {
    for (o.all()) |t| self.freeTarget(t);
}

/// Storage slots for the next frame's luma: the estimation size and half of it.
pub fn frameSlot(self: *const OpticalFlow) Heap.Index {
    return self.frames[self.newest ^ 1].slot.?;
}
pub fn coarseSlot(self: *const OpticalFlow) Heap.Index {
    return self.coarse_frames[self.newest ^ 1].slot.?;
}
/// The frame images `frameSlot` / `coarseSlot` write (tests upload into them).
pub fn frameImage(self: *const OpticalFlow) *const Image {
    return self.frames[self.newest ^ 1].image;
}
pub fn coarseImage(self: *const OpticalFlow) *const Image {
    return self.coarse_frames[self.newest ^ 1].image;
}

/// Flow between the frame just written (the input) and the one before (the
/// reference) into `out` (default: the session's own): forward = where the newest
/// frame's blocks are in the previous one, backward = the reverse. `wait`: the
/// frames' writes. `cut`: the frame doesn't follow the previous one (scene cut,
/// seek): it only starts a new sequence. Returns the point on `timeline()` after
/// which `out` is written — null for a sequence's first frame (nothing to
/// compare against; running then would compare a stale frame and seed the next
/// run's temporal hints with garbage).
pub fn run(self: *OpticalFlow, wait: ?vk.SemaphoreSubmitInfo, cut: bool, out: ?*const Outputs) !?u64 {
    self.newest ^= 1;
    if (cut or !self.primed) {
        self.primed = true;
        self.fresh = true;
        return null;
    }
    const n = self.newest;
    record_lock.lock();
    defer record_lock.unlock();
    try self.bind(self.coarse, .input_nv, self.coarse_frames[n]);
    try self.bind(self.coarse, .reference_nv, self.coarse_frames[n ^ 1]);
    try self.bind(self.full, .input_nv, self.frames[n]);
    try self.bind(self.full, .reference_nv, self.frames[n ^ 1]);
    const o = out orelse &self.outputs;
    const cmd = try self.rec.begin(self.ctx);
    const exec: vk.OpticalFlowExecuteInfoNV = .{ .flags = .{ .disable_temporal_hints_nv = self.fresh }, .region_count = 0, .p_regions = null };
    const of_w: root.Scope = .{ .stage = .{ .optical_flow_nv = true }, .access = .{ .optical_flow_write_nv = true } };
    const of_r: root.Scope = .{ .stage = .{ .optical_flow_nv = true }, .access = .{ .optical_flow_read_nv = true } };
    const tr: root.Scope = .{ .stage = .{ .copy = true }, .access = .{ .transfer_read = true } };
    const tw: root.Scope = .{ .stage = .{ .copy = true }, .access = .{ .transfer_write = true } };
    // Coarse pass, then its vectors become the full pass's hints.
    cmd.opticalFlowExecuteNV(self.coarse, &exec);
    root.barrier(cmd, of_w, tr);
    copy(cmd, self.coarse_out, self.hints, .{ self.size[0] / 8, self.size[1] / 8 });
    root.barrier(cmd, tw, of_r);
    cmd.opticalFlowExecuteNV(self.full, &exec);
    root.barrier(cmd, of_w, tr);
    const g = self.grid_size;
    copy(cmd, self.out_forward, o.forward, g);
    copy(cmd, self.out_backward, o.backward, g);
    copy(cmd, self.out_cost, o.forward_cost, g);
    copy(cmd, self.out_back_cost, o.backward_cost, g);
    copy(cmd, self.out_global, o.global, .{ 1, 1 });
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

fn copy(cmd: vk.CommandBufferProxy, src: Target, dst: Target, size: [2]u32) void {
    const layers: vk.ImageSubresourceLayers = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
    cmd.copyImage(src.image.handle, .general, dst.image.handle, .general, &.{.{ .src_subresource = layers, .src_offset = .{ .x = 0, .y = 0, .z = 0 }, .dst_subresource = layers, .dst_offset = .{ .x = 0, .y = 0, .z = 0 }, .extent = .{ .width = size[0], .height = size[1], .depth = 1 } }});
}

fn bind(self: *OpticalFlow, session: vk.OpticalFlowSessionNV, point: vk.OpticalFlowSessionBindingPointNV, t: Target) !void {
    try self.ctx.device.bindOpticalFlowSessionImageNV(session, point, t.view, .general);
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
    if (t.slot) |sl| self.heap.release(sl);
    self.ctx.device.destroyImageView(t.view, null);
    self.ctx.resources.destroy(self.ctx, .image, t.id);
}

/// An image shared by the main and optical flow queues: `of_usage` for the
/// session (null: shader-only), `usage` otherwise, a heap slot of `kind`. (The
/// accelerator's own images carry SAMPLED only so their views are valid.)
fn target(self: *OpticalFlow, label: []const u8, size: [2]u32, format: vk.Format, of_usage: ?vk.OpticalFlowUsageFlagsNV, usage: vk.ImageUsageFlags, kind: ?Heap.Kind) !Target {
    const ctx = self.ctx;
    const info: vk.OpticalFlowImageFormatInfoNV = .{ .usage = of_usage orelse .{} };
    const id = try ctx.resources.createImage(ctx, label, .{
        .format = format,
        .extent = .{ .width = size[0], .height = size[1] },
        .usage = usage,
        .tiling = .host, // host-transferable too (tests upload frames, read results)
        .p_next = if (of_usage != null) &info else null,
        .queue_families = &.{ ctx.main.family, ctx.optical_flow.family },
    });
    errdefer ctx.resources.destroy(ctx, .image, id);
    const img = ctx.resources.get(.image, id);
    const view = try ctx.device.createImageView(&.{
        .image = img.handle,
        .view_type = .@"2d",
        .format = format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = Image.range(),
    }, null);
    errdefer ctx.device.destroyImageView(view, null);
    return .{ .id = id, .image = img, .view = view, .slot = if (kind) |k| try self.heap.image(ctx, k, img.handle, format) else null };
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
    const Half = struct {
        fn down(src: []const u8, dst: []u8) void {
            for (0..n / 2) |y| for (0..n / 2) |x| {
                var s: u32 = 0;
                for (0..2) |dy| for (0..2) |dx| {
                    s += src[(2 * y + dy) * n + 2 * x + dx];
                };
                dst[y * (n / 2) + x] = @intCast(s / 4);
            };
        }
    };
    var ha: [n * n / 4]u8 = undefined;
    var hb: [n * n / 4]u8 = undefined;
    Half.down(&a, &ha);
    Half.down(&b, &hb);
    try of.frameImage().upload(ctx, &a);
    try of.coarseImage().upload(ctx, &ha);
    try std.testing.expectEqual(@as(?u64, null), try of.run(null, true, null)); // a sequence's first frame
    try of.frameImage().upload(ctx, &b);
    try of.coarseImage().upload(ctx, &hb);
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
    var gl: [2]i16 = undefined;
    try of.outputs.global.image.readback(ctx, std.mem.sliceAsBytes(&gl));
    std.debug.print("global ({d:.2}, {d:.2})\n", .{ @as(f32, @floatFromInt(gl[0])) / 32, @as(f32, @floatFromInt(gl[1])) / 32 });
    std.debug.print("optical flow 256²: forward ({d:.2}, {d:.2}) backward ({d:.2}, {d:.2}), {d:.3} ms\n", .{ fw[0], fw[1], bw[0], bw[1], @as(f64, @floatFromInt(of.gpuTimeNs())) / 1e6 });
    // The newest frame (b) moved +6,+4 from a: its blocks are at −6,−4 in a.
    try std.testing.expectApproxEqAbs(@as(f32, -6), fw[0], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, -4), fw[1], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 6), bw[0], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 4), bw[1], 0.5);

    // Cost at 1080p (the accelerator's time for one hinted bidirectional run, slow).
    var hd = try OpticalFlow.init(ctx, gpa, &heap, .{ .width = 1920, .height = 1088 });
    defer hd.deinit();
    var best: u64 = std.math.maxInt(u64);
    for (0..8) |i| {
        if (try hd.run(null, false, null)) |v| {
            try hd.rec.wait(ctx, v);
            if (i > 1) best = @min(best, hd.gpuTimeNs());
        }
    }
    std.debug.print("optical flow 1080p: coarse + hinted full (slow, both directions, cost, global), copies: {d:.3} ms\n", .{@as(f64, @floatFromInt(best)) / 1e6});
}
