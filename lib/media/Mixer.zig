//! Records a FrameQueue mix (one frame, or two weighted) into a storage image.
const Mixer = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const FrameQueue = @import("FrameQueue.zig");
const vk = gpu.vk;

shader: vk.ShaderEXT,

pub fn init(ctx: *const gpu.Context) !Mixer {
    return .{ .shader = try gpu.Shader.create(ctx, .compute, spirv.@"mix.comp") };
}

pub fn deinit(self: *Mixer, ctx: *const gpu.Context) void {
    gpu.Shader.destroy(ctx, self.shader);
}

/// `frames[id]` = sampled heap index of the queue payload `id`. Heap must be bound.
/// `space`: how the slots are encoded; dst gets linear light normalized to
/// `space.luminance()` (what the surface is described as).
pub fn record(self: *const Mixer, cmd: vk.CommandBufferProxy, mix: FrameQueue.Mix, frames: []const gpu.Heap.Index, dst: gpu.Heap.Index, size: vk.Extent2D, space: gpu.color.Space) void {
    std.debug.assert(mix.count > 0); // callers skip empty mixes (nothing to show yet)
    // No barrier: conversions are other submissions; the caller's semaphore wait on
    // the decode timeline (at compute) is the dependency.
    gpu.Shader.bindCompute(cmd, self.shader);
    const Push = extern struct { size: [2]u32, a: u32, b: u32, dst: u32, wa: f32, wb: f32, tf: u32, lmin: f32, lmax: f32 };
    const lum = space.luminance();
    gpu.Heap.push(cmd, &Push{
        .size = .{ size.width, size.height },
        .a = @intFromEnum(frames[mix.ids[0]]),
        .b = @intFromEnum(frames[mix.ids[if (mix.count == 2) 1 else 0]]),
        .dst = @intFromEnum(dst),
        .wa = mix.weights[0],
        .wb = if (mix.count == 2) mix.weights[1] else 0,
        .tf = @intFromEnum(space.transfer),
        .lmin = lum.min,
        .lmax = lum.max,
    });
    cmd.dispatch((size.width + 15) / 16, (size.height + 7) / 8, 1);
}
