//! Motion-compensated frame interpolation for decoded video, after codotaka2
//! (Flow.zig, splat.comp, video.frag — measured there with codotaka-eval: BBB
//! 60–90 s at 10 fps, 31.89 dB vs 28.89 crossfade):
//!
//! Decode side (`flow`, the decode thread): each converted frame's luma is
//! resampled to the estimation size (at most 1920 wide, multiples of 16) and half
//! of it; the optical flow accelerator compares it with the previous frame
//! (gpu.OpticalFlow: coarse pass hinting a slow bidirectional pass, with costs and
//! the camera's global vector) into that slot's outputs. The returned timeline
//! value covers conversion, luma and flow.
//!
//! Draw side (`record`): the frame at t between slots a and b, when b's flow was
//! measured against a (`pairOf`): softmax splatting of both frames along their
//! vectors into an accumulator at the estimation size (splat.comp), resolved at
//! the output size against a full-resolution crossfade (resolve.comp) — exact
//! where nothing moves, and for the whole frame when few vectors hold.
const Interpolator = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const vk = gpu.vk;

/// Estimation is capped at this width (the accelerator's cost grows with area,
/// and large motion is found more reliably at lower resolution).
pub const max_width = 1920;

/// Splat importance weights (colour constancy, forward–backward consistency,
/// motion contrast) — codotaka2's tuned values.
pub const splat_z: [3]f32 = .{ 24, 1, 0 };

pub const Options = struct {
    /// Decoded frame size.
    width: u32,
    height: u32,
    slots: u32,
    level: gpu.OpticalFlow.Level = .slow,
    /// Estimation width cap (tracking needs less than interpolation).
    max_width: u32 = max_width,
};

/// What a slot's flow refers to (written by the decode thread before the slot is
/// published; read by the consumer after).
pub const SlotFlow = struct {
    /// pts of the frame this slot's flow compares against (the previous decoded
    /// frame); null: no flow (a sequence's first frame).
    prev_pts: ?i64 = null,
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
heap: *gpu.Heap,
of: gpu.OpticalFlow,
outputs: []gpu.OpticalFlow.Outputs,
slot_flow: []SlotFlow,
luma: gpu.Shader.Ref,
splat: gpu.Shader.Ref,
resolve: gpu.Shader.Ref,
/// Estimation size.
est: [2]u32,
accum_id: gpu.Resources.BufferId,
accum_size: u64,
/// Decode side: the last frame's pts (null after a cut).
last_pts: ?i64 = null,

/// The estimation size for a frame: at most `max_width` wide, aspect kept,
/// multiples of 16 (the coarse 4×4 grid lines up with the 8×8 hint grid).
pub fn estimationSize(w: u32, h: u32) [2]u32 {
    return estimationSizeAt(w, h, max_width);
}

pub fn estimationSizeAt(w: u32, h: u32, cap: u32) [2]u32 {
    const ew = @min(w, cap) / 16 * 16;
    const eh_f = @as(f64, @floatFromInt(h)) * @as(f64, @floatFromInt(ew)) / @as(f64, @floatFromInt(w));
    const eh: u32 = @max(16, @as(u32, @intFromFloat(@round(eh_f / 16))) * 16);
    return .{ ew, eh };
}

pub fn init(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, o: Options) !Interpolator {
    const est = estimationSizeAt(o.width, o.height, o.max_width);
    var of = try gpu.OpticalFlow.init(ctx, gpa, heap, .{ .width = est[0], .height = est[1], .level = o.level });
    errdefer of.deinit();
    const outputs = try gpa.alloc(gpu.OpticalFlow.Outputs, o.slots);
    errdefer gpa.free(outputs);
    var made: usize = 0;
    errdefer for (outputs[0..made]) |*x| of.destroyOutputs(x);
    for (outputs) |*x| {
        x.* = try of.createOutputs(gpa);
        made += 1;
    }
    const slot_flow = try gpa.alloc(SlotFlow, o.slots);
    errdefer gpa.free(slot_flow);
    @memset(slot_flow, .{});
    const accum_size: u64 = (@as(u64, est[0]) * est[1] + 1) * 16;
    const accum_id = try ctx.resources.createDeviceBuffer(ctx, "media: interpolation accumulator", accum_size);
    errdefer ctx.resources.destroy(ctx, .buffer, accum_id);
    const luma = try gpu.Shader.create(ctx, spirv.@"luma.comp");
    errdefer gpu.Shader.destroy(ctx, luma);
    const splat = try gpu.Shader.create(ctx, spirv.@"splat.comp");
    errdefer gpu.Shader.destroy(ctx, splat);
    return .{
        .gpa = gpa,
        .ctx = ctx,
        .heap = heap,
        .of = of,
        .outputs = outputs,
        .slot_flow = slot_flow,
        .luma = luma,
        .splat = splat,
        .resolve = try gpu.Shader.create(ctx, spirv.@"resolve.comp"),
        .est = est,
        .accum_id = accum_id,
        .accum_size = accum_size,
    };
}

/// After the GPU is done with it.
pub fn deinit(self: *Interpolator) void {
    gpu.Shader.destroy(self.ctx, self.luma);
    gpu.Shader.destroy(self.ctx, self.splat);
    gpu.Shader.destroy(self.ctx, self.resolve);
    self.ctx.resources.destroy(self.ctx, .buffer, self.accum_id);
    for (self.outputs) |*x| self.of.destroyOutputs(x);
    self.gpa.free(self.outputs);
    self.gpa.free(self.slot_flow);
    self.of.deinit();
}

/// Decode side, after `rec` submitted the conversion of the frame at `pts` into
/// `slot` (sampled at `src`): measure its motion against the previous frame.
/// `cut`: it doesn't follow the previous one (seek, loop). Returns the point on
/// `rec`'s timeline after which the slot and its flow are ready.
pub fn flow(self: *Interpolator, rec: *gpu.Recorder, slot: u32, src: gpu.Heap.Index, pts: i64, cut: bool, space: gpu.color.Space) !u64 {
    // Luma at the estimation size and half of it (after the conversion: same
    // queue, compute → compute).
    var cmd = try rec.begin(self.ctx);
    gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_read);
    self.heap.bind(cmd);
    gpu.Shader.bindCompute(cmd, self.luma);
    const luma_w = space.primaries.luma();
    const Push = extern struct { size: [2]u32, src: u32, dst: u32, smp: u32, luma: [3]f32 };
    for ([_]struct { [2]u32, gpu.Heap.Index }{ .{ self.est, self.of.frameSlot() }, .{ .{ self.est[0] / 2, self.est[1] / 2 }, self.of.coarseSlot() } }) |pass| {
        gpu.Heap.push(cmd, &Push{ .size = pass[0], .src = src.slot(), .dst = pass[1].slot(), .smp = self.heap.linear, .luma = luma_w });
        cmd.dispatch((pass[0][0] + 15) / 16, (pass[0][1] + 7) / 8, 1);
    }
    const luma_done = try rec.submit(self.ctx, &.{}, &.{});

    const prev = if (cut) null else self.last_pts;
    self.last_pts = pts;
    const of_done = try self.of.run(.{ .semaphore = rec.timeline.semaphore, .value = luma_done, .stage_mask = .{}, .device_index = 0 }, cut or prev == null, &self.outputs[slot]);
    self.slot_flow[slot] = .{ .prev_pts = if (of_done != null) prev else null };
    const v = of_done orelse return luma_done;
    // One point on the decode timeline covering everything: an empty submission
    // that waits for the accelerator.
    cmd = try rec.begin(self.ctx);
    return rec.submit(self.ctx, &.{.{ .semaphore = self.of.timeline().semaphore, .value = v, .stage_mask = .{ .all_commands = true }, .device_index = 0 }}, &.{});
}

/// Draw side: slot `b`'s flow compares it with the frame at `a_pts`.
pub fn pairOf(self: *const Interpolator, a_pts: i64, b: u32) bool {
    return if (self.slot_flow[b].prev_pts) |p| p == a_pts else false;
}

/// The frame at fraction `t` from slot a to slot `b` (sampled `a_src`, `b_src`)
/// into the storage image `dst` (`size`: the frames' size), as the mixer writes:
/// linear light normalized to `space`'s range. Heap bound; the slots' readiness
/// waited by the caller. One record at a time (the accumulator is reused: its
/// previous readers come first).
pub fn record(self: *const Interpolator, cmd: vk.CommandBufferProxy, a_src: gpu.Heap.Index, b_src: gpu.Heap.Index, b: u32, t: f32, dst: gpu.Heap.Index, size: vk.Extent2D, space: gpu.color.Space) void {
    const o = &self.outputs[b];
    const lum = space.luminance();
    const buf = self.ctx.resources.get(.buffer, self.accum_id);
    const vk_buf, const off = gpu.Arena.bufferOf(buf.range_);
    const accum_rw: gpu.Scope = .{ .stage = .{ .compute_shader = true }, .access = .{ .shader_storage_read = true, .shader_storage_write = true } };
    // Empty accumulator (after the previous frame's resolve read it).
    gpu.barrier(cmd, accum_rw, gpu.Scope.transfer_write);
    cmd.fillBuffer(vk_buf, off, self.accum_size, 0);
    gpu.barrier(cmd, gpu.Scope.transfer_write, accum_rw);
    const Push = extern struct {
        accum: u64,
        est: [2]u32,
        out_size: [2]u32,
        a: u32,
        b: u32,
        smp: u32,
        f01: u32,
        f10: u32,
        global_v: u32,
        dst: u32,
        mode: u32,
        t: f32,
        z: [3]f32,
        tf: u32,
        lmin: f32,
        lmax: f32,
    };
    var push: Push = .{
        .accum = buf.address,
        .est = self.est,
        .out_size = .{ size.width, size.height },
        .a = a_src.slot(),
        .b = b_src.slot(),
        .smp = self.heap.linear,
        // b was the run's input and a its reference: the backward output says
        // where a's pixels are in b (f01), the forward where b's are in a (f10).
        .f01 = o.backwardSlot().slot(),
        .f10 = o.forwardSlot().slot(),
        .global_v = o.globalSlot().slot(),
        .dst = dst.slot(),
        .mode = 0,
        .t = t,
        .z = splat_z,
        .tf = @intFromEnum(space.transfer),
        .lmin = lum.min,
        .lmax = lum.max,
    };
    gpu.Shader.bindCompute(cmd, self.splat);
    for (0..2) |m| {
        push.mode = @intCast(m);
        gpu.Heap.push(cmd, &push);
        cmd.dispatch((self.est[0] + 15) / 16, (self.est[1] + 15) / 16, 1);
    }
    gpu.barrier(cmd, accum_rw, gpu.Scope.compute_read);
    gpu.Shader.bindCompute(cmd, self.resolve);
    gpu.Heap.push(cmd, &push);
    cmd.dispatch((size.width + 15) / 16, (size.height + 7) / 8, 1);
}

test "estimation size: ≤ 1920 wide, multiples of 16, aspect kept" {
    try std.testing.expectEqual([2]u32{ 1920, 1088 }, estimationSize(3840, 2160));
    try std.testing.expectEqual([2]u32{ 640, 368 }, estimationSize(640, 360));
    try std.testing.expectEqual([2]u32{ 1920, 1088 }, estimationSize(4000, 2250));
}
