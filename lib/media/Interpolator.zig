//! Motion-compensated frame interpolation for decoded video: the optical flow
//! accelerator (gpu.OpticalFlow) measures motion between consecutive decoded
//! frames as they arrive; frames between two of them are synthesized by warping
//! both toward the moment wanted (shaders/interp.comp).
//!
//! Decode side (`flow`, the decode thread): after a frame is converted into its
//! slot, its luma goes to the accelerator, which compares it with the previous
//! frame and writes the pair's vectors into that slot's outputs. The returned
//! timeline value covers conversion, luma and flow — what the consumer already
//! waits on before reading the slot.
//!
//! Draw side (`record`): the frame at fraction t between slots a and b, when b's
//! flow was measured against a (`pairOf`); otherwise callers show what they would
//! without motion (the mixer's blend).
const Interpolator = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const vk = gpu.vk;

pub const Options = struct {
    width: u32,
    height: u32,
    slots: u32,
    grid: gpu.OpticalFlow.Grid = .@"4x4",
    level: gpu.OpticalFlow.Level = .medium,
};

/// What a slot's flow refers to (written by the decode thread before the slot is
/// published; read by the consumer after).
pub const SlotFlow = struct {
    /// Presentation time of the frame this slot's flow compares against (the
    /// previous decoded frame); null: no flow (a sequence's first frame).
    prev_pts: ?i64 = null,
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
heap: *gpu.Heap,
of: gpu.OpticalFlow,
outputs: []gpu.OpticalFlow.Outputs,
slot_flow: []SlotFlow,
luma: gpu.Shader.Ref,
interp: gpu.Shader.Ref,
size: [2]u32,
/// Decode side: the last frame's pts (null after a cut).
last_pts: ?i64 = null,

pub fn init(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, o: Options) !Interpolator {
    var of = try gpu.OpticalFlow.init(ctx, gpa, heap, .{ .width = o.width, .height = o.height, .grid = o.grid, .level = o.level });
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
    return .{
        .gpa = gpa,
        .ctx = ctx,
        .heap = heap,
        .of = of,
        .outputs = outputs,
        .slot_flow = slot_flow,
        .luma = try gpu.Shader.create(ctx, spirv.@"luma.comp"),
        .interp = try gpu.Shader.create(ctx, spirv.@"interp.comp"),
        .size = .{ o.width, o.height },
    };
}

/// After the GPU is done with it.
pub fn deinit(self: *Interpolator) void {
    gpu.Shader.destroy(self.ctx, self.luma);
    gpu.Shader.destroy(self.ctx, self.interp);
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
    // Luma for the accelerator (after the conversion: same queue, compute → compute).
    var cmd = try rec.begin(self.ctx);
    gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_read);
    self.heap.bind(cmd);
    gpu.Shader.bindCompute(cmd, self.luma);
    const luma_w = space.primaries.luma();
    gpu.Heap.push(cmd, &extern struct { size: [2]u32, src: u32, dst: u32, luma: [3]f32 }{ .size = self.size, .src = src.slot(), .dst = self.of.frameSlot().slot(), .luma = luma_w });
    cmd.dispatch((self.size[0] + 15) / 16, (self.size[1] + 7) / 8, 1);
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

/// Draw side: slot `b`'s flow compares it with slot `a` (whose frame is at
/// `a_pts`) — the pair can be interpolated.
pub fn pairOf(self: *const Interpolator, a_pts: i64, b: u32) bool {
    return if (self.slot_flow[b].prev_pts) |p| p == a_pts else false;
}

/// The frame at fraction `t` from slot `a` to slot `b` (sampled `a_src`, `b_src`)
/// into the storage image `dst` (`size`), as the mixer writes: linear light
/// normalized to `space`'s range. Heap bound; slot readiness waited by the caller.
pub fn record(self: *const Interpolator, cmd: vk.CommandBufferProxy, a_src: gpu.Heap.Index, b_src: gpu.Heap.Index, b: u32, t: f32, dst: gpu.Heap.Index, size: vk.Extent2D, space: gpu.color.Space) void {
    const o = &self.outputs[b];
    const lum = space.luminance();
    gpu.Shader.bindCompute(cmd, self.interp);
    gpu.Heap.push(cmd, &extern struct {
        size: [2]u32,
        a: u32,
        b: u32,
        dst: u32,
        smp: u32,
        f01: u32,
        f10: u32,
        c01: u32,
        c10: u32,
        grid: u32,
        gsize: [2]u32,
        t: f32,
        tf: u32,
        lmin: f32,
        lmax: f32,
    }{
        .size = .{ size.width, size.height },
        .a = a_src.slot(),
        .b = b_src.slot(),
        .dst = dst.slot(),
        .smp = self.heap.linear,
        // b was the run's input and a its reference: the backward output says
        // where a's pixels are in b (f01), the forward where b's are in a (f10).
        .f01 = o.backwardSlot().slot(),
        .f10 = o.forwardSlot().slot(),
        .c01 = o.backwardCostSlot().slot(),
        .c10 = o.forwardCostSlot().slot(),
        .grid = @intFromEnum(self.of.grid),
        .gsize = self.of.grid_size,
        .t = t,
        .tf = @intFromEnum(space.transfer),
        .lmin = lum.min,
        .lmax = lum.max,
    });
    cmd.dispatch((size.width + 15) / 16, (size.height + 7) / 8, 1);
}
