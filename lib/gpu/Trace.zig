//! What we ask the GPU to do, observed at the one place every command passes: the
//! device's dispatch table. `install` swaps the recording/submission entry points
//! for shims that observe and forward, so no call site knows.
//!
//!   * Counters (always on): totals per kind (submits, draws, barriers, …); readers
//!     diff two snapshots for rates.
//!   * Capture (on demand): every command recorded between `beginCapture` and
//!     `endCapture` with its arguments — draws, dispatches, barriers (stages,
//!     accesses, layout changes), copies, clears, render passes, the shaders bound,
//!     push data — plus the submissions carrying them, and each command's GPU time
//!     from timestamps written around it (all our recorders share one queue, so the
//!     stamps share one timeline). A homegrown frame debugger's data.
//!
//! FFmpeg records its decode commands through its own dispatch table: not in here.
//! Process-wide (one device); capture is serialized by a lock, thread-safe.
const std = @import("std");
const vk = @import("vulkan");
const sys = @import("sys");

pub const Kind = enum {
    submits,
    render_passes,
    draws,
    /// Instances drawn (one per quad for instanced quads).
    instances,
    dispatches,
    workgroups,
    barrier_calls,
    /// Individual memory/buffer/image barriers inside those calls.
    barriers,
    copies,
    clears,
};

var counts: [std.meta.tags(Kind).len]std.atomic.Value(u64) = @splat(.init(0));

fn bump(k: Kind, n: u64) void {
    _ = counts[@intFromEnum(k)].fetchAdd(n, .monotonic);
}

pub const Snapshot = std.EnumArray(Kind, u64);

pub fn snapshot() Snapshot {
    var s: Snapshot = .initFill(0);
    for (std.meta.tags(Kind)) |k| s.set(k, counts[@intFromEnum(k)].load(.monotonic));
    return s;
}

// ── capture ───────────────────────────────────────────────────────────────

pub const max_commands = 2048;

pub const Command = struct {
    cmd: vk.CommandBuffer,
    /// Capture order.
    seq: u32,
    /// Inside a render pass (depth 1) or not.
    depth: u8,
    what: What,
    /// Timestamp query indices (start, end) or null when out of queries / not timed.
    queries: ?u32 = null,
    /// GPU start/end, ns from the capture's first timestamp (null if not timed or
    /// the command never ran).
    gpu: ?struct { start: u64, end: u64 } = null,
};

pub const What = union(enum) {
    begin_rendering: struct { w: u32, h: u32, attachments: u32, clears: bool },
    end_rendering,
    bind_shaders: struct { stages: u32, shaders: [3]vk.ShaderEXT, n: u8 },
    push_data: struct { bytes: u32 },
    draw: struct { vertices: u32, instances: u32 },
    dispatch: struct { x: u32, y: u32, z: u32 },
    barrier: struct { memory: u32, buffer: u32, image: u32, layout_changes: u32, src_stages: u64, dst_stages: u64, src_access: u64, dst_access: u64 },
    copy: struct { kind: enum { buffer, image, image_to_buffer, buffer_to_image }, regions: u32, bytes: u64 },
    clear: struct { ranges: u32 },
};

pub const Submit = struct {
    seq: u32,
    queue: vk.Queue,
    cmds: [4]vk.CommandBuffer,
    n_cmds: u8,
    waits: u8,
    signals: u8,
};

pub const Frame = struct {
    commands: []Command,
    submits: []Submit,
    /// GPU span covered by timed commands (ns).
    span_ns: u64,
    /// Commands dropped past `max_commands`.
    dropped: u32,
};

const queries_per_capture = 2 * max_commands;

var capturing = std.atomic.Value(bool).init(false);
var cap: struct {
    lock: sys.SpinLock = .{},
    commands: [max_commands]Command = undefined,
    n: u32 = 0,
    submits: [256]Submit = undefined,
    n_submits: u32 = 0,
    seq: u32 = 0,
    next_query: u32 = 0,
    dropped: u32 = 0,
    /// Render-pass nesting per command buffer (few in flight at once).
    depth: [16]struct { cmd: vk.CommandBuffer, d: u8 } = undefined,
    n_depth: u32 = 0,
} = .{};

var device: ?vk.Device = null;
var query_pool: vk.QueryPool = .null;
var timestamp_period: f64 = 1;

/// The originals the shims forward to (one device's table; every context of the
/// process loads the same driver entry points).
var real: struct {
    draw: vk.PfnCmdDraw = undefined,
    dispatch: vk.PfnCmdDispatch = undefined,
    barrier: vk.PfnCmdPipelineBarrier2 = undefined,
    submit: vk.PfnQueueSubmit2 = undefined,
    begin_rendering: vk.PfnCmdBeginRendering = undefined,
    end_rendering: vk.PfnCmdEndRendering = undefined,
    bind_shaders: vk.PfnCmdBindShadersEXT = undefined,
    push_data: vk.PfnCmdPushDataEXT = undefined,
    copy_buffer: vk.PfnCmdCopyBuffer = undefined,
    copy_image: vk.PfnCmdCopyImage = undefined,
    copy_image_to_buffer: vk.PfnCmdCopyImageToBuffer = undefined,
    copy_buffer_to_image: vk.PfnCmdCopyBufferToImage = undefined,
    clear_color: vk.PfnCmdClearColorImage = undefined,
    timestamp: vk.PfnCmdWriteTimestamp2 = undefined,
    reset_queries: vk.PfnResetQueryPool = undefined,
    query_results: vk.PfnGetQueryPoolResults = undefined,
    wait_idle: vk.PfnDeviceWaitIdle = undefined,
} = .{};

/// Route `w`'s recording and submission through the observers. `dev` is the device
/// the table belongs to; `period` its timestamp period (ns per tick).
pub fn install(w: *vk.DeviceWrapper, dev: vk.Device, period: f32) !void {
    const d = &w.dispatch;
    real = .{
        .draw = d.vkCmdDraw.?,
        .dispatch = d.vkCmdDispatch.?,
        .barrier = d.vkCmdPipelineBarrier2.?,
        .submit = d.vkQueueSubmit2.?,
        .begin_rendering = d.vkCmdBeginRendering.?,
        .end_rendering = d.vkCmdEndRendering.?,
        .bind_shaders = d.vkCmdBindShadersEXT.?,
        .push_data = d.vkCmdPushDataEXT.?,
        .copy_buffer = d.vkCmdCopyBuffer.?,
        .copy_image = d.vkCmdCopyImage.?,
        .copy_image_to_buffer = d.vkCmdCopyImageToBuffer.?,
        .copy_buffer_to_image = d.vkCmdCopyBufferToImage.?,
        .clear_color = d.vkCmdClearColorImage.?,
        .timestamp = d.vkCmdWriteTimestamp2.?,
        .reset_queries = d.vkResetQueryPool.?,
        .query_results = d.vkGetQueryPoolResults.?,
        .wait_idle = d.vkDeviceWaitIdle.?,
    };
    d.vkCmdDraw = draw;
    d.vkCmdDispatch = dispatch;
    d.vkCmdPipelineBarrier2 = barrier;
    d.vkQueueSubmit2 = submit;
    d.vkCmdBeginRendering = beginRendering;
    d.vkCmdEndRendering = endRendering;
    d.vkCmdBindShadersEXT = bindShaders;
    d.vkCmdPushDataEXT = pushData;
    d.vkCmdCopyBuffer = copyBuffer;
    d.vkCmdCopyImage = copyImage;
    d.vkCmdCopyImageToBuffer = copyImageToBuffer;
    d.vkCmdCopyBufferToImage = copyBufferToImage;
    d.vkCmdClearColorImage = clearColor;
    if (device == null) {
        device = dev;
        timestamp_period = period;
        var pool: vk.QueryPool = .null;
        const r = d.vkCreateQueryPool.?(dev, &.{ .query_type = .timestamp, .query_count = queries_per_capture }, null, &pool);
        if (r != .success) return error.QueryPool;
        query_pool = pool;
    }
}

/// Free the capture query pool (with the device that owns it).
pub fn uninstall(w: *const vk.DeviceWrapper, dev: vk.Device) void {
    if (device != dev) return;
    w.dispatch.vkDestroyQueryPool.?(dev, query_pool, null);
    query_pool = .null;
    device = null;
}

/// Start recording every command (and timing it). Ends with `endCapture`.
pub fn beginCapture() void {
    cap.lock.lock();
    defer cap.lock.unlock();
    real.reset_queries(device.?, query_pool, 0, queries_per_capture);
    cap.n = 0;
    cap.n_submits = 0;
    cap.seq = 0;
    cap.next_query = 0;
    cap.dropped = 0;
    cap.n_depth = 0;
    capturing.store(true, .release);
}

/// What the running capture holds so far: has a render pass been recorded *and*
/// submitted since it began (i.e. a frame was drawn)?
pub fn capturedFrame() bool {
    cap.lock.lock();
    defer cap.lock.unlock();
    var cmds: [64]vk.CommandBuffer = undefined;
    var n: usize = 0;
    for (cap.commands[0..cap.n]) |c| if (c.what == .begin_rendering and n < cmds.len) {
        cmds[n] = c.cmd;
        n += 1;
    };
    for (cap.submits[0..cap.n_submits]) |s| for (s.cmds[0..s.n_cmds]) |cb| {
        if (std.mem.indexOfScalar(vk.CommandBuffer, cmds[0..n], cb) != null) return true;
    };
    return false;
}

pub fn isCapturing() bool {
    return capturing.load(.acquire);
}

/// Stop, wait for the captured work to finish on the GPU, and hand over the frame
/// (copied into `gpa`).
pub fn endCapture(gpa: std.mem.Allocator) !Frame {
    capturing.store(false, .release);
    _ = real.wait_idle(device.?);
    cap.lock.lock();
    defer cap.lock.unlock();
    const commands = try gpa.dupe(Command, cap.commands[0..cap.n]);
    errdefer gpa.free(commands);
    const submits = try gpa.dupe(Submit, cap.submits[0..cap.n_submits]);
    // Timestamps (64-bit with availability) → ns from the earliest.
    var stamps: [queries_per_capture][2]u64 = undefined;
    var first: u64 = std.math.maxInt(u64);
    var last: u64 = 0;
    if (cap.next_query > 0) {
        _ = real.query_results(device.?, query_pool, 0, cap.next_query, cap.next_query * @sizeOf([2]u64), &stamps, @sizeOf([2]u64), .{ .@"64" = true, .with_availability = true });
        for (commands) |c| if (c.queries) |q| if (stamps[q][1] != 0 and stamps[q + 1][1] != 0) {
            first = @min(first, stamps[q][0]);
            last = @max(last, stamps[q + 1][0]);
        };
    }
    for (commands) |*c| if (c.queries) |q| if (stamps[q][1] != 0 and stamps[q + 1][1] != 0) {
        c.gpu = .{ .start = ticks(stamps[q][0] - first), .end = ticks(stamps[q + 1][0] - first) };
    };
    return .{ .commands = commands, .submits = submits, .span_ns = if (last > first) ticks(last - first) else 0, .dropped = cap.dropped };
}

fn ticks(t: u64) u64 {
    return @intFromFloat(@as(f64, @floatFromInt(t)) * timestamp_period);
}

pub fn freeFrame(gpa: std.mem.Allocator, f: Frame) void {
    gpa.free(f.commands);
    gpa.free(f.submits);
}

fn depthOf(cmd: vk.CommandBuffer) *u8 {
    for (cap.depth[0..cap.n_depth]) |*e| if (e.cmd == cmd) return &e.d;
    if (cap.n_depth == cap.depth.len) cap.n_depth = 0; // recycle (stale buffers)
    cap.depth[cap.n_depth] = .{ .cmd = cmd, .d = 0 };
    cap.n_depth += 1;
    return &cap.depth[cap.n_depth - 1].d;
}

/// Record `what` (capture on); returns the query pair to stamp around it, if timed.
fn record(cmd: vk.CommandBuffer, what: What, timed: bool) ?u32 {
    if (!capturing.load(.acquire)) return null;
    cap.lock.lock();
    defer cap.lock.unlock();
    if (cap.n == max_commands) {
        cap.dropped += 1;
        return null;
    }
    const d = depthOf(cmd);
    if (what == .end_rendering and d.* > 0) d.* -= 1;
    var q: ?u32 = null;
    if (timed and cap.next_query + 2 <= queries_per_capture) {
        q = cap.next_query;
        cap.next_query += 2;
    }
    cap.commands[cap.n] = .{ .cmd = cmd, .seq = cap.seq, .depth = d.*, .what = what, .queries = q };
    cap.n += 1;
    cap.seq += 1;
    if (what == .begin_rendering) d.* += 1;
    return q;
}

fn stampStart(cmd: vk.CommandBuffer, q: ?u32) void {
    if (q) |i| real.timestamp(cmd, .{ .top_of_pipe = true }, query_pool, i);
}
fn stampEnd(cmd: vk.CommandBuffer, q: ?u32) void {
    if (q) |i| real.timestamp(cmd, .{ .bottom_of_pipe = true }, query_pool, i + 1);
}

// ── shims ─────────────────────────────────────────────────────────────────

const cc = vk.vulkan_call_conv;

fn draw(cmd: vk.CommandBuffer, vertices: u32, instances: u32, first_vertex: u32, first_instance: u32) callconv(cc) void {
    bump(.draws, 1);
    bump(.instances, instances);
    const q = record(cmd, .{ .draw = .{ .vertices = vertices, .instances = instances } }, true);
    stampStart(cmd, q);
    real.draw(cmd, vertices, instances, first_vertex, first_instance);
    stampEnd(cmd, q);
}

fn dispatch(cmd: vk.CommandBuffer, x: u32, y: u32, z: u32) callconv(cc) void {
    bump(.dispatches, 1);
    bump(.workgroups, @as(u64, x) * y * z);
    const q = record(cmd, .{ .dispatch = .{ .x = x, .y = y, .z = z } }, true);
    stampStart(cmd, q);
    real.dispatch(cmd, x, y, z);
    stampEnd(cmd, q);
}

fn barrier(cmd: vk.CommandBuffer, info: *const vk.DependencyInfo) callconv(cc) void {
    bump(.barrier_calls, 1);
    bump(.barriers, info.memory_barrier_count + info.buffer_memory_barrier_count + info.image_memory_barrier_count);
    if (capturing.load(.acquire)) {
        var b: @FieldType(What, "barrier") = .{ .memory = info.memory_barrier_count, .buffer = info.buffer_memory_barrier_count, .image = info.image_memory_barrier_count, .layout_changes = 0, .src_stages = 0, .dst_stages = 0, .src_access = 0, .dst_access = 0 };
        if (info.p_memory_barriers) |m| for (m[0..info.memory_barrier_count]) |x| {
            b.src_stages |= @bitCast(x.src_stage_mask);
            b.dst_stages |= @bitCast(x.dst_stage_mask);
            b.src_access |= @bitCast(x.src_access_mask);
            b.dst_access |= @bitCast(x.dst_access_mask);
        };
        if (info.p_buffer_memory_barriers) |m| for (m[0..info.buffer_memory_barrier_count]) |x| {
            b.src_stages |= @bitCast(x.src_stage_mask);
            b.dst_stages |= @bitCast(x.dst_stage_mask);
            b.src_access |= @bitCast(x.src_access_mask);
            b.dst_access |= @bitCast(x.dst_access_mask);
        };
        if (info.p_image_memory_barriers) |m| for (m[0..info.image_memory_barrier_count]) |x| {
            b.src_stages |= @bitCast(x.src_stage_mask);
            b.dst_stages |= @bitCast(x.dst_stage_mask);
            b.src_access |= @bitCast(x.src_access_mask);
            b.dst_access |= @bitCast(x.dst_access_mask);
            if (x.old_layout != x.new_layout) b.layout_changes += 1;
        };
        _ = record(cmd, .{ .barrier = b }, false);
    }
    real.barrier(cmd, info);
}

fn submit(queue: vk.Queue, n: u32, submits: ?[*]const vk.SubmitInfo2, fence: vk.Fence) callconv(cc) vk.Result {
    bump(.submits, n);
    if (capturing.load(.acquire)) if (submits) |s| {
        cap.lock.lock();
        defer cap.lock.unlock();
        for (s[0..n]) |si| {
            if (cap.n_submits == cap.submits.len) break;
            var e: Submit = .{ .seq = cap.seq, .queue = queue, .cmds = undefined, .n_cmds = 0, .waits = @intCast(si.wait_semaphore_info_count), .signals = @intCast(si.signal_semaphore_info_count) };
            if (si.p_command_buffer_infos) |cbs| for (cbs[0..si.command_buffer_info_count]) |cb| {
                if (e.n_cmds == e.cmds.len) break;
                e.cmds[e.n_cmds] = cb.command_buffer;
                e.n_cmds += 1;
            };
            cap.submits[cap.n_submits] = e;
            cap.n_submits += 1;
            cap.seq += 1;
        }
    };
    return real.submit(queue, n, submits, fence);
}

fn beginRendering(cmd: vk.CommandBuffer, info: *const vk.RenderingInfo) callconv(cc) void {
    bump(.render_passes, 1);
    var clears = false;
    if (info.p_color_attachments) |a| for (a[0..info.color_attachment_count]) |x| {
        if (x.load_op == .clear) clears = true;
    };
    _ = record(cmd, .{ .begin_rendering = .{ .w = info.render_area.extent.width, .h = info.render_area.extent.height, .attachments = info.color_attachment_count, .clears = clears } }, false);
    real.begin_rendering(cmd, info);
}

fn endRendering(cmd: vk.CommandBuffer) callconv(cc) void {
    _ = record(cmd, .end_rendering, false);
    real.end_rendering(cmd);
}

fn bindShaders(cmd: vk.CommandBuffer, n: u32, stages: [*]const vk.ShaderStageFlags, shaders: ?[*]const vk.ShaderEXT) callconv(cc) void {
    if (capturing.load(.acquire)) {
        var b: @FieldType(What, "bind_shaders") = .{ .stages = 0, .shaders = @splat(.null), .n = 0 };
        for (0..@min(n, 3)) |i| {
            b.stages |= @bitCast(stages[i]);
            b.shaders[i] = if (shaders) |s| s[i] else .null;
            b.n += 1;
        }
        _ = record(cmd, .{ .bind_shaders = b }, false);
    }
    real.bind_shaders(cmd, n, stages, shaders);
}

fn pushData(cmd: vk.CommandBuffer, info: *const vk.PushDataInfoEXT) callconv(cc) void {
    _ = record(cmd, .{ .push_data = .{ .bytes = @intCast(info.data.size) } }, false);
    real.push_data(cmd, info);
}

fn copyBuffer(cmd: vk.CommandBuffer, src: vk.Buffer, dst: vk.Buffer, n: u32, regions: [*]const vk.BufferCopy) callconv(cc) void {
    bump(.copies, 1);
    var bytes: u64 = 0;
    for (regions[0..n]) |r| bytes += r.size;
    const q = record(cmd, .{ .copy = .{ .kind = .buffer, .regions = n, .bytes = bytes } }, true);
    stampStart(cmd, q);
    real.copy_buffer(cmd, src, dst, n, regions);
    stampEnd(cmd, q);
}

fn copyImage(cmd: vk.CommandBuffer, src: vk.Image, src_layout: vk.ImageLayout, dst: vk.Image, dst_layout: vk.ImageLayout, n: u32, regions: [*]const vk.ImageCopy) callconv(cc) void {
    bump(.copies, 1);
    const q = record(cmd, .{ .copy = .{ .kind = .image, .regions = n, .bytes = 0 } }, true);
    stampStart(cmd, q);
    real.copy_image(cmd, src, src_layout, dst, dst_layout, n, regions);
    stampEnd(cmd, q);
}

fn copyImageToBuffer(cmd: vk.CommandBuffer, src: vk.Image, layout: vk.ImageLayout, dst: vk.Buffer, n: u32, regions: [*]const vk.BufferImageCopy) callconv(cc) void {
    bump(.copies, 1);
    const q = record(cmd, .{ .copy = .{ .kind = .image_to_buffer, .regions = n, .bytes = 0 } }, true);
    stampStart(cmd, q);
    real.copy_image_to_buffer(cmd, src, layout, dst, n, regions);
    stampEnd(cmd, q);
}

fn copyBufferToImage(cmd: vk.CommandBuffer, src: vk.Buffer, dst: vk.Image, layout: vk.ImageLayout, n: u32, regions: [*]const vk.BufferImageCopy) callconv(cc) void {
    bump(.copies, 1);
    const q = record(cmd, .{ .copy = .{ .kind = .buffer_to_image, .regions = n, .bytes = 0 } }, true);
    stampStart(cmd, q);
    real.copy_buffer_to_image(cmd, src, dst, layout, n, regions);
    stampEnd(cmd, q);
}

fn clearColor(cmd: vk.CommandBuffer, image: vk.Image, layout: vk.ImageLayout, color: *const vk.ClearColorValue, n: u32, ranges: [*]const vk.ImageSubresourceRange) callconv(cc) void {
    bump(.clears, 1);
    const q = record(cmd, .{ .clear = .{ .ranges = n } }, true);
    stampStart(cmd, q);
    real.clear_color(cmd, image, layout, color, n, ranges);
    stampEnd(cmd, q);
}
