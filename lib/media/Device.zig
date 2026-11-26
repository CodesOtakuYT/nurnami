//! FFmpeg's Vulkan hwdevice, built on *our* VkDevice (a gpu.Context): FFmpeg decodes
//! into images on our device, with our enabled features/extensions. Queues are created
//! internally synchronized, so FFmpeg's queue lock callbacks are no-ops and its
//! threads submit directly.
const Device = @This();
const std = @import("std");
const log = std.log.scoped(.media);
const gpu = @import("gpu");
const c = @import("c");

ctx: *const gpu.Context,
hw: *c.AVBufferRef,

pub fn init(ctx: *const gpu.Context) !Device {
    const hw = c.av_hwdevice_ctx_alloc(c.AV_HWDEVICE_TYPE_VULKAN) orelse return error.OutOfMemory;
    errdefer {
        var r: [*c]c.AVBufferRef = hw;
        c.av_buffer_unref(&r);
    }
    const dev: *c.AVHWDeviceContext = @ptrCast(@alignCast(hw.*.data));
    const vkdev: *c.AVVulkanDeviceContext = @ptrCast(@alignCast(dev.hwctx));

    vkdev.get_proc_addr = @ptrCast(&gpu.Instance.vkGetInstanceProcAddr);
    vkdev.inst = raw(c.VkInstance, ctx.instance.handle);
    vkdev.phys_dev = raw(c.VkPhysicalDevice, ctx.physical);
    vkdev.act_dev = raw(c.VkDevice, ctx.device.handle);
    vkdev.device_features = @as(*const c.VkPhysicalDeviceFeatures2, @ptrCast(&ctx.enabled.core)).*;
    vkdev.enabled_dev_extensions = @ptrCast(&gpu.features.extensions);
    vkdev.nb_enabled_dev_extensions = gpu.features.extensions.len;
    vkdev.queue_flags = c.VK_DEVICE_QUEUE_CREATE_INTERNALLY_SYNCHRONIZED_BIT_KHR;
    vkdev.lock_queue = noLock;
    vkdev.unlock_queue = noLock;

    const decode_ops = c.VK_VIDEO_CODEC_OPERATION_DECODE_H264_BIT_KHR | c.VK_VIDEO_CODEC_OPERATION_DECODE_H265_BIT_KHR |
        c.VK_VIDEO_CODEC_OPERATION_DECODE_AV1_BIT_KHR | c.VK_VIDEO_CODEC_OPERATION_DECODE_VP9_BIT_KHR;
    const fams = [_]struct { q: gpu.Context.Queue, flags: c_int, video: c_int }{
        .{ .q = ctx.main, .flags = c.VK_QUEUE_GRAPHICS_BIT | c.VK_QUEUE_COMPUTE_BIT | c.VK_QUEUE_TRANSFER_BIT, .video = 0 },
        .{ .q = ctx.compute, .flags = c.VK_QUEUE_COMPUTE_BIT | c.VK_QUEUE_TRANSFER_BIT, .video = 0 },
        .{ .q = ctx.video_decode, .flags = c.VK_QUEUE_VIDEO_DECODE_BIT_KHR, .video = decode_ops },
        .{ .q = ctx.video_encode, .flags = c.VK_QUEUE_VIDEO_ENCODE_BIT_KHR, .video = c.VK_VIDEO_CODEC_OPERATION_ENCODE_H264_BIT_KHR | c.VK_VIDEO_CODEC_OPERATION_ENCODE_H265_BIT_KHR },
    };
    for (fams, 0..) |f, i| vkdev.qf[i] = .{ .idx = @intCast(f.q.family), .num = 1, .flags = @intCast(f.flags), .video_caps = @intCast(f.video) };
    vkdev.nb_qf = fams.len;

    const r = c.av_hwdevice_ctx_init(hw);
    if (r < 0) return averr("av_hwdevice_ctx_init", r);
    return .{ .ctx = ctx, .hw = hw };
}

pub fn deinit(self: *Device) void {
    var r: [*c]c.AVBufferRef = self.hw;
    c.av_buffer_unref(&r);
}

/// vulkan-zig handle → C handle: dispatchable handles are pointers, the rest enums.
pub fn raw(comptime T: type, h: anytype) T {
    return switch (@typeInfo(@TypeOf(h))) {
        .pointer => @ptrCast(h),
        else => @ptrFromInt(@intFromEnum(h)),
    };
}

fn noLock(_: [*c]c.AVHWDeviceContext, _: u32, _: u32) callconv(.c) void {}

pub const averr = @import("container").averr;
