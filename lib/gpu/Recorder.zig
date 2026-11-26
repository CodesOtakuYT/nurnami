//! Command pool + timeline for one queue. `begin` hands out a command buffer proxy,
//! `submit` signals the timeline and returns the value to wait on.
//!
//! Command buffers are pooled: `begin` reuses one whose submission completed, or
//! allocates another, so many submissions per frame (every layer, every view) never
//! wait on the CPU. Only when `max_slots` are all in flight does it wait for the
//! oldest — real backpressure, not a fixed small ring.
const Recorder = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Timeline = @import("Timeline.zig");

pub const max_slots = 32;

queue: Context.Queue,
pool: vk.CommandPool,
cmds: [max_slots]vk.CommandBuffer = undefined,
/// Timeline value each allocated command buffer was last submitted with.
pending: [max_slots]u64 = @splat(0),
allocated: usize = 0,
timeline: Timeline,
current: usize = 0,

pub fn init(ctx: *const Context, queue: Context.Queue) !Recorder {
    const pool = try ctx.device.createCommandPool(&.{
        .flags = .{ .reset_command_buffer = true },
        .queue_family_index = queue.family,
    }, null);
    return .{ .queue = queue, .pool = pool, .timeline = try Timeline.init(ctx) };
}

pub fn deinit(self: *Recorder, ctx: *const Context) void {
    self.timeline.wait(ctx, self.timeline.value) catch {};
    ctx.retire.collect(ctx); // nothing queued may refer to this timeline after it's gone
    self.timeline.deinit(ctx);
    ctx.device.destroyCommandPool(self.pool, null);
}

pub fn begin(self: *Recorder, ctx: *const Context) !vk.CommandBufferProxy {
    ctx.retire.collect(ctx);
    self.current = try self.pick(ctx);
    const cmd = vk.CommandBufferProxy.init(self.cmds[self.current], ctx.device.wrapper);
    try cmd.resetCommandBuffer(.{});
    try cmd.beginCommandBuffer(&.{ .flags = .{ .one_time_submit = true } });
    return cmd;
}

/// End + submit the current command buffer. Optional extra semaphore waits/signals
/// (e.g. drm syncobj-backed acquire/release for presentation).
pub fn submit(
    self: *Recorder,
    ctx: *const Context,
    waits: []const vk.SemaphoreSubmitInfo,
    signals: []const vk.SemaphoreSubmitInfo,
) !u64 {
    const cmd = self.cmds[self.current];
    try ctx.device.endCommandBuffer(cmd);
    self.timeline.value += 1;
    const value = self.timeline.value;

    var sig: [8]vk.SemaphoreSubmitInfo = undefined;
    sig[0] = .{ .semaphore = self.timeline.semaphore, .value = value, .stage_mask = .{ .all_commands = true }, .device_index = 0 };
    @memcpy(sig[1..][0..signals.len], signals);

    const cbi: vk.CommandBufferSubmitInfo = .{ .command_buffer = cmd, .device_mask = 0 };
    try ctx.device.queueSubmit2(self.queue.handle, &.{.{
        .wait_semaphore_info_count = @intCast(waits.len),
        .p_wait_semaphore_infos = waits.ptr,
        .command_buffer_info_count = 1,
        .p_command_buffer_infos = @ptrCast(&cbi),
        .signal_semaphore_info_count = @intCast(1 + signals.len),
        .p_signal_semaphore_infos = &sig,
    }}, .null);

    self.pending[self.current] = value;
    return value;
}

/// A command buffer whose last submission completed (allocating up to max_slots).
fn pick(self: *Recorder, ctx: *const Context) !usize {
    const done = try self.timeline.completed(ctx);
    var oldest: usize = 0;
    for (self.pending[0..self.allocated], 0..) |v, i| {
        if (v <= done) return i;
        if (v < self.pending[oldest]) oldest = i;
    }
    if (self.allocated < max_slots) {
        try ctx.device.allocateCommandBuffers(&.{ .command_pool = self.pool, .level = .primary, .command_buffer_count = 1 }, self.cmds[self.allocated..][0..1]);
        self.allocated += 1;
        return self.allocated - 1;
    }
    try self.timeline.wait(ctx, self.pending[oldest]);
    return oldest;
}

pub fn wait(self: *const Recorder, ctx: *const Context, value: u64) !void {
    try self.timeline.wait(ctx, value);
}
