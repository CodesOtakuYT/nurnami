//! FFmpeg Vulkan frame pools whose images, memory and semaphores are ours: every
//! frame FFmpeg decodes into or encodes from is a `gpu.Image` allocated through
//! gpu.Memory (the one memory owner) with a `gpu.Timeline` as its AVVkFrame
//! semaphore. Decoder and Encoder both get their pools here.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("c");
const Device = @import("Device.zig");
const vk = gpu.vk;
const log = std.log.scoped(.media);

pub const Surface = struct {
    ctx: *const gpu.Context,
    /// Owned by id in ctx.resources; the pointer is stable while it lives.
    image_id: gpu.ImageId,
    image: *gpu.Image,
    image_usage: vk.ImageUsageFlags,
    image_flags: vk.ImageCreateFlags,
    sem: gpu.Timeline,
    vkf: *c.AVVkFrame,
    /// YCbCr heap descriptor, written by the first consumer (Converter) and cached
    /// with the pooled image.
    ycbcr: ?struct { heap: *gpu.Heap, index: gpu.Heap.Index, slots: u32, conversion: *const gpu.Ycbcr } = null,
    gpa: std.mem.Allocator,
};

/// Give `hwfc` (before av_hwframe_ctx_init) a pool of our surfaces. FFmpeg never
/// uninits a caller-supplied pool: it is appended to `pools`, whose owner uninits
/// each on close (a pool then frees itself when its last frame is released).
pub fn usePool(gpa: std.mem.Allocator, ctx: *const gpu.Context, hwfc: *c.AVHWFramesContext, pools: *std.ArrayList(*c.AVBufferPool)) !void {
    // `user_opaque` may belong to FFmpeg (its video profile data); the pool gets its
    // own context instead.
    const pc = try gpa.create(PoolCtx);
    errdefer gpa.destroy(pc);
    pc.* = .{ .gpa = gpa, .ctx = ctx, .hwfc = hwfc };
    hwfc.pool = c.av_buffer_pool_init2(@sizeOf(c.AVVkFrame), pc, allocSurface, freePool) orelse return error.OutOfMemory;
    try pools.append(gpa, hwfc.pool.?);
}

/// The Surface behind a frame from one of our pools.
pub fn surfaceOf(frame: *const c.AVFrame) *Surface {
    const s: *Surface = @ptrCast(@alignCast(c.av_buffer_pool_buffer_get_opaque(frame.buf[0])));
    std.debug.assert(@as(*c.AVVkFrame, @ptrCast(@alignCast(frame.data[0]))) == s.vkf);
    return s;
}

const PoolCtx = struct { gpa: std.mem.Allocator, ctx: *const gpu.Context, hwfc: *c.AVHWFramesContext };

fn freePool(opaque_: ?*anyopaque) callconv(.c) void {
    const pc: *PoolCtx = @ptrCast(@alignCast(opaque_));
    pc.gpa.destroy(pc);
}

fn allocSurface(opaque_: ?*anyopaque, _: usize) callconv(.c) [*c]c.AVBufferRef {
    const pc: *PoolCtx = @ptrCast(@alignCast(opaque_));
    return newSurface(pc) catch |e| {
        log.err("frame alloc failed: {t}", .{e});
        return null;
    };
}

fn newSurface(pc: *PoolCtx) ![*c]c.AVBufferRef {
    const hwfc = pc.hwfc;
    const vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(hwfc.hwctx));
    const ctx = pc.ctx;
    const s = try pc.gpa.create(Surface);
    errdefer pc.gpa.destroy(s);
    // Every queue that may touch a frame: decode, encode, the copy/convert queues.
    const families = [_]u32{ ctx.main.family, ctx.video_decode.family, ctx.video_encode.family, ctx.compute.family };
    const usage: vk.ImageUsageFlags = @bitCast(@as(u32, @intCast(vkfc.usage)));
    const flags: vk.ImageCreateFlags = @bitCast(@as(u32, @intCast(vkfc.img_flags)));
    const image_id = try ctx.resources.createImage(ctx, "media: frame pool surface", .{
        .format = @enumFromInt(vkfc.format[0]),
        .extent = .{ .width = @intCast(hwfc.width), .height = @intCast(hwfc.height) },
        .usage = usage,
        .flags = flags,
        .tiling = .device,
        .p_next = vkfc.create_pnext,
        .queue_families = &families,
    });
    errdefer ctx.resources.destroy(ctx, .image, image_id);
    const vkf = c.av_vk_frame_alloc() orelse return error.OutOfMemory;
    errdefer c.av_free(vkf);
    var sem = try gpu.Timeline.init(ctx, "media: frame timeline");
    errdefer sem.deinit(ctx);
    s.* = .{
        .ctx = ctx,
        .gpa = pc.gpa,
        .image_usage = usage,
        .image_flags = flags,
        .image_id = image_id,
        .image = ctx.resources.get(.image, image_id),
        .sem = sem,
        .vkf = vkf,
    };
    const f = s.vkf;
    f.img[0] = Device.raw(c.VkImage, s.image.handle);
    f.tiling = c.VK_IMAGE_TILING_OPTIMAL;
    f.mem[0] = Device.raw(c.VkDeviceMemory, s.image.allocation.memory);
    f.size[0] = @intCast(s.image.allocation.size);
    f.offset[0] = @intCast(s.image.allocation.offset); // non-zero when sub-allocated
    f.flags = c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    f.access[0] = 0;
    f.layout[0] = c.VK_IMAGE_LAYOUT_UNDEFINED;
    f.sem[0] = Device.raw(c.VkSemaphore, s.sem.semaphore);
    f.sem_value[0] = 0;
    f.queue_family[0] = c.VK_QUEUE_FAMILY_IGNORED;
    s.image.needs_init = false; // FFmpeg transitions from f.layout itself
    return c.av_buffer_create(@ptrCast(f), @sizeOf(c.AVVkFrame), freeSurface, s, 0) orelse error.OutOfMemory;
}

fn freeSurface(opaque_: ?*anyopaque, _: [*c]u8) callconv(.c) void {
    const s: *Surface = @ptrCast(@alignCast(opaque_));
    s.sem.wait(s.ctx, s.vkf.sem_value[0]) catch {};
    if (s.ycbcr) |y| y.heap.release(y.index);
    s.sem.deinit(s.ctx);
    s.ctx.resources.destroy(s.ctx, .image, s.image_id);
    c.av_free(s.vkf);
    s.gpa.destroy(s);
}
