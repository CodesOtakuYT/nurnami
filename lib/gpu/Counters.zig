//! What we ask the GPU to do, counted at the one place every command passes: the
//! device's dispatch table. `install` swaps the recording/submission entry points
//! for shims that count and forward, so every command recorded through our
//! contexts is counted — no call site knows. (FFmpeg records its decode commands
//! through its own dispatch table: those aren't in here.)
//!
//! Process-wide totals (atomics); readers diff two snapshots for rates.
const std = @import("std");
const vk = @import("vulkan");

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

/// The originals the shims forward to (one device's table; every context of the
/// process loads the same driver entry points).
var real: struct {
    draw: vk.PfnCmdDraw = undefined,
    dispatch: vk.PfnCmdDispatch = undefined,
    barrier: vk.PfnCmdPipelineBarrier2 = undefined,
    submit: vk.PfnQueueSubmit2 = undefined,
    begin_rendering: vk.PfnCmdBeginRendering = undefined,
    copy_buffer: vk.PfnCmdCopyBuffer = undefined,
    copy_image: vk.PfnCmdCopyImage = undefined,
    copy_image_to_buffer: vk.PfnCmdCopyImageToBuffer = undefined,
    clear_color: vk.PfnCmdClearColorImage = undefined,
} = .{};

/// Route `w`'s recording and submission through the counters.
pub fn install(w: *vk.DeviceWrapper) void {
    const d = &w.dispatch;
    real = .{
        .draw = d.vkCmdDraw.?,
        .dispatch = d.vkCmdDispatch.?,
        .barrier = d.vkCmdPipelineBarrier2.?,
        .submit = d.vkQueueSubmit2.?,
        .begin_rendering = d.vkCmdBeginRendering.?,
        .copy_buffer = d.vkCmdCopyBuffer.?,
        .copy_image = d.vkCmdCopyImage.?,
        .copy_image_to_buffer = d.vkCmdCopyImageToBuffer.?,
        .clear_color = d.vkCmdClearColorImage.?,
    };
    d.vkCmdDraw = draw;
    d.vkCmdDispatch = dispatch;
    d.vkCmdPipelineBarrier2 = barrier;
    d.vkQueueSubmit2 = submit;
    d.vkCmdBeginRendering = beginRendering;
    d.vkCmdCopyBuffer = copyBuffer;
    d.vkCmdCopyImage = copyImage;
    d.vkCmdCopyImageToBuffer = copyImageToBuffer;
    d.vkCmdClearColorImage = clearColor;
}

const cc = vk.vulkan_call_conv;

fn draw(cmd: vk.CommandBuffer, vertices: u32, instances: u32, first_vertex: u32, first_instance: u32) callconv(cc) void {
    bump(.draws, 1);
    bump(.instances, instances);
    real.draw(cmd, vertices, instances, first_vertex, first_instance);
}

fn dispatch(cmd: vk.CommandBuffer, x: u32, y: u32, z: u32) callconv(cc) void {
    bump(.dispatches, 1);
    bump(.workgroups, @as(u64, x) * y * z);
    real.dispatch(cmd, x, y, z);
}

fn barrier(cmd: vk.CommandBuffer, info: *const vk.DependencyInfo) callconv(cc) void {
    bump(.barrier_calls, 1);
    bump(.barriers, info.memory_barrier_count + info.buffer_memory_barrier_count + info.image_memory_barrier_count);
    real.barrier(cmd, info);
}

fn submit(queue: vk.Queue, n: u32, submits: ?[*]const vk.SubmitInfo2, fence: vk.Fence) callconv(cc) vk.Result {
    bump(.submits, n);
    return real.submit(queue, n, submits, fence);
}

fn beginRendering(cmd: vk.CommandBuffer, info: *const vk.RenderingInfo) callconv(cc) void {
    bump(.render_passes, 1);
    real.begin_rendering(cmd, info);
}

fn copyBuffer(cmd: vk.CommandBuffer, src: vk.Buffer, dst: vk.Buffer, n: u32, regions: [*]const vk.BufferCopy) callconv(cc) void {
    bump(.copies, 1);
    real.copy_buffer(cmd, src, dst, n, regions);
}

fn copyImage(cmd: vk.CommandBuffer, src: vk.Image, src_layout: vk.ImageLayout, dst: vk.Image, dst_layout: vk.ImageLayout, n: u32, regions: [*]const vk.ImageCopy) callconv(cc) void {
    bump(.copies, 1);
    real.copy_image(cmd, src, src_layout, dst, dst_layout, n, regions);
}

fn copyImageToBuffer(cmd: vk.CommandBuffer, src: vk.Image, layout: vk.ImageLayout, dst: vk.Buffer, n: u32, regions: [*]const vk.BufferImageCopy) callconv(cc) void {
    bump(.copies, 1);
    real.copy_image_to_buffer(cmd, src, layout, dst, n, regions);
}

fn clearColor(cmd: vk.CommandBuffer, image: vk.Image, layout: vk.ImageLayout, color: *const vk.ClearColorValue, n: u32, ranges: [*]const vk.ImageSubresourceRange) callconv(cc) void {
    bump(.clears, 1);
    real.clear_color(cmd, image, layout, color, n, ranges);
}
