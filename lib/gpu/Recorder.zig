//! Command pool + timeline for one queue. `begin` hands out a command buffer proxy,
//! `submit` signals the timeline and returns the value to wait on.
//!
//! Command buffers are pooled: `begin` reuses one whose submission completed, or
//! allocates another, so many submissions per frame (every layer, every view) never
//! wait on the CPU. Only when `max_slots` are all in flight does it wait for the
//! oldest — real backpressure, not a fixed small ring.
//!
//! One command buffer is open at a time (begin … submit, asserted), so the value it
//! will signal is known at `begin`: `upload` tags per-frame data with exactly that
//! value, and the recorder's own ring reclaims it once the GPU passes it.
const Recorder = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Timeline = @import("Timeline.zig");
const Upload = @import("Upload.zig");

pub const max_slots = 32;

queue: Context.Queue,
pool: vk.CommandPool,
cmds: [max_slots]vk.CommandBuffer = undefined,
/// Timeline value each allocated command buffer was last submitted with.
pending: [max_slots]u64 = @splat(0),
allocated: usize = 0,
timeline: Timeline,
current: usize = 0,
/// The value the open command buffer will signal (null: none open).
open: ?u64 = null,
/// Per-frame data ring (created on first `upload`).
ring: ?Upload = null,
/// The ring's numbers, published after every upload for readers on other threads
/// (a decode thread's recorder, read by the UI).
published: struct {
    capacity: std.atomic.Value(u64) = .init(0),
    in_flight: std.atomic.Value(u64) = .init(0),
    stalls: std.atomic.Value(u64) = .init(0),
} = .{},
gpa: std.mem.Allocator,
pool_id: @import("Resources.zig").Id(.command_pool),
/// GPU time per submission: two timestamps per pooled command buffer (start, end),
/// read back once that submission completed — never waits.
queries: vk.QueryPool,
queries_id: @import("Resources.zig").Id(.query_pool),
timed: [max_slots]bool = @splat(false),
/// Latest completed submission's GPU time (ns) and its timeline value; any thread.
gpu_ns: std.atomic.Value(u64) = .init(0),
gpu_ns_value: u64 = 0,

pub fn init(ctx: *const Context, gpa: std.mem.Allocator, queue: Context.Queue) !Recorder {
    const pool = try ctx.device.createCommandPool(&.{
        .flags = .{ .reset_command_buffer = true },
        .queue_family_index = queue.family,
    }, null);
    errdefer ctx.device.destroyCommandPool(pool, null);
    const pool_id = try ctx.resources.add(.command_pool, "recorder command pool", pool);
    errdefer ctx.resources.destroy(ctx, .command_pool, pool_id);
    const queries = try ctx.device.createQueryPool(&.{ .query_type = .timestamp, .query_count = 2 * max_slots }, null);
    errdefer ctx.device.destroyQueryPool(queries, null);
    const queries_id = try ctx.resources.add(.query_pool, "recorder timestamps", queries);
    errdefer ctx.resources.destroy(ctx, .query_pool, queries_id);
    return .{ .queue = queue, .pool = pool, .pool_id = pool_id, .queries = queries, .queries_id = queries_id, .timeline = try Timeline.init(ctx, "recorder timeline"), .gpa = gpa };
}

pub fn deinit(self: *Recorder, ctx: *const Context) void {
    self.timeline.wait(ctx, self.timeline.value) catch {};
    ctx.retire.collect(ctx); // nothing queued may refer to this timeline after it's gone
    if (self.ring) |*r| r.deinit(ctx, self.gpa);
    self.timeline.deinit(ctx);
    ctx.resources.destroy(ctx, .command_pool, self.pool_id);
    ctx.resources.destroy(ctx, .query_pool, self.queries_id);
}

pub fn begin(self: *Recorder, ctx: *const Context) !vk.CommandBufferProxy {
    std.debug.assert(self.open == null); // one open command buffer at a time
    ctx.retire.collect(ctx);
    self.current = try self.pick(ctx);
    const cmd = vk.CommandBufferProxy.init(self.cmds[self.current], ctx.device.wrapper);
    try cmd.resetCommandBuffer(.{});
    try cmd.beginCommandBuffer(&.{ .flags = .{ .one_time_submit = true } });
    const q: u32 = @intCast(2 * self.current);
    cmd.resetQueryPool(self.queries, q, 2);
    cmd.writeTimestamp2(.{ .top_of_pipe = true }, self.queries, q);
    self.open = self.timeline.value + 1;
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
    ctx.device.cmdWriteTimestamp2(cmd, .{ .bottom_of_pipe = true }, self.queries, @intCast(2 * self.current + 1));
    self.timed[self.current] = true;
    try ctx.device.endCommandBuffer(cmd);
    // The timeline only counts submissions that happened (a failed one never
    // signals: nothing may wait for its value).
    const value = self.timeline.value + 1;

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
    self.timeline.value = value;

    self.pending[self.current] = value;
    std.debug.assert(self.open.? == value);
    self.open = null;
    return value;
}

/// Per-frame memory read by the open command buffer (mapped + device address),
/// reclaimed once its submission completes.
pub fn upload(self: *Recorder, ctx: *const Context, n: u64, alignment: u64) !Upload.Chunk {
    const value = self.open orelse unreachable; // only while recording
    if (self.ring == null) self.ring = try Upload.init(ctx);
    const r = &self.ring.?;
    const chunk = try r.alloc(ctx, self.gpa, &self.timeline, value, n, alignment);
    self.published.capacity.store(Upload.size, .monotonic);
    self.published.in_flight.store(r.inFlight(), .monotonic);
    self.published.stalls.store(r.stalls, .monotonic);
    return chunk;
}

pub const RingStats = struct { capacity: u64, in_flight: u64, stalls: u64 };

/// The upload ring as of its last use (zeros before the first upload). Any thread.
pub fn ringStats(self: *const Recorder) RingStats {
    return .{ .capacity = self.published.capacity.load(.monotonic), .in_flight = self.published.in_flight.load(.monotonic), .stalls = self.published.stalls.load(.monotonic) };
}

/// Record a copy of `data` into `dst` at `offset` through the upload ring, made
/// visible to `then` (the stages/accesses that read it next).
pub fn copyToBuffer(self: *Recorder, ctx: *const Context, cmd: vk.CommandBufferProxy, dst: *const @import("Buffer.zig"), offset: u64, data: []const u8, then: @import("root.zig").Scope) !void {
    std.debug.assert(offset + data.len <= dst.size);
    const chunk = try self.upload(ctx, data.len, 16);
    @memcpy(chunk.mapped, data);
    const src_buf, const src_off = @import("Arena.zig").bufferOf(self.ring.?.slice);
    const dst_buf, const dst_off = @import("Arena.zig").bufferOf(dst.range_);
    const region: vk.BufferCopy = .{ .src_offset = src_off + (chunk.address - self.ring.?.slice.address), .dst_offset = dst_off + offset, .size = data.len };
    cmd.copyBuffer(src_buf, dst_buf, &.{region});
    @import("root.zig").barrier(cmd, .{ .stage = .{ .copy = true }, .access = .{ .transfer_write = true } }, then);
}

/// A command buffer whose last submission completed (allocating up to max_slots).
/// Read the GPU time of every completed, unread submission; publish the newest.
fn harvest(self: *Recorder, ctx: *const Context, done: u64) void {
    const period: f64 = ctx.props.limits.timestamp_period;
    for (self.pending[0..self.allocated], self.timed[0..self.allocated], 0..) |v, *t, i| {
        if (!t.* or v > done) continue;
        t.* = false;
        var ts: [2]u64 = undefined;
        const r = ctx.device.getQueryPoolResults(self.queries, @intCast(2 * i), 2, @sizeOf([2]u64), &ts, @sizeOf(u64), .{ .@"64" = true }) catch continue;
        if (r != .success or v < self.gpu_ns_value) continue;
        self.gpu_ns_value = v;
        self.gpu_ns.store(@intFromFloat(@as(f64, @floatFromInt(ts[1] -% ts[0])) * period), .monotonic);
    }
}

/// GPU time (ns) of the latest completed submission; any thread.
pub fn gpuTimeNs(self: *const Recorder) u64 {
    return self.gpu_ns.load(.monotonic);
}

fn pick(self: *Recorder, ctx: *const Context) !usize {
    const done = try self.timeline.completed(ctx);
    self.harvest(ctx, done);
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

/// The timeline value by which everything recorded so far has run: the open
/// command buffer's (it may be recording right now, e.g. a UI callback inside a
/// frame), else the last submission's. Retire resources used so far after it.
pub fn horizon(self: *const Recorder) u64 {
    return self.open orelse self.timeline.value;
}

pub fn wait(self: *const Recorder, ctx: *const Context, value: u64) !void {
    try self.timeline.wait(ctx, value);
}

test "upload ring: tagged with the open submission, wraps once the GPU passes it" {
    const gpa = std.testing.allocator;
    var single: @import("root.zig").Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    // 2 MB per frame for 12 frames = 24 MB through an 8 MB ring: only works if each
    // frame's memory is reclaimed after its submission completes.
    var addresses: [12]vk.DeviceAddress = undefined;
    for (&addresses) |*a| {
        _ = try rec.begin(ctx);
        const c = try rec.upload(ctx, 2 << 20, 256);
        @memset(c.mapped, 0xAB);
        a.* = c.address;
        _ = try rec.submit(ctx, &.{}, &.{});
    }
    try rec.wait(ctx, rec.timeline.value);
    try std.testing.expectEqual(addresses[0], addresses[4]); // wrapped to the same place
}
