//! Decoded frame → RGBA on the GPU, sampling the decoder's image directly (no copy):
//! the conversion is gpu.ColorConvert's (owned here, one per device — the encoder
//! uses the same one); this adds FFmpeg's AVVkFrame protocol (lock, wait the frame's
//! timeline at `sem_value`, signal `sem_value + 1`, bump, unlock) and the per-frame
//! YCbCr descriptor cache.
const Converter = @This();
const std = @import("std");
const gpu = @import("gpu");
const c = @import("c");
const Decoder = @import("Decoder.zig");
const vk = gpu.vk;

convert: gpu.ColorConvert,
ctx: *const gpu.Context,

pub fn init(gpa: std.mem.Allocator, ctx: *const gpu.Context) Converter {
    return .{ .convert = gpu.ColorConvert.init(gpa, ctx), .ctx = ctx };
}

pub fn deinit(self: *Converter) void {
    self.convert.deinit();
}

fn config(self: *Converter, heap: *const gpu.Heap, f: Decoder.Frame) !*gpu.ColorConvert.Config {
    return self.convert.toRgbConfig(heap, .{
        .format = f.surface.image.format,
        .model = f.color.matrix,
        .full_range = f.color.full_range,
        .x_chroma = switch (f.color.chroma) {
            .left, .top_left => .cosited_even,
            .center, .top => .midpoint,
        },
        .y_chroma = switch (f.color.chroma) {
            .left, .center => .midpoint,
            .top_left, .top => .cosited_even,
        },
    }, f.surface.image_usage, f.surface.image_flags);
}

/// Semaphore ops the submission containing `record`'s commands must carry.
pub const Sync = struct {
    wait: vk.SemaphoreSubmitInfo,
    signal: vk.SemaphoreSubmitInfo,
};

/// Record the conversion of `f` into the storage image at heap slot `dst` (extent ≥
/// frame size). The heap must be bound. Locks the frame: call `submitted` after submit.
pub fn record(self: *Converter, cmd: vk.CommandBufferProxy, heap: *gpu.Heap, f: Decoder.Frame, dst: gpu.Heap.Index) !Sync {
    const s = f.surface;
    const cfg = try self.config(heap, f);
    const vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(f.frames_ctx.hwctx));
    vkfc.lock_frame.?(f.frames_ctx, s.vkf);
    errdefer vkfc.unlock_frame.?(f.frames_ctx, s.vkf);

    if (s.ycbcr == null or s.ycbcr.?.conversion != &cfg.ycbcr) {
        if (s.ycbcr) |old| old.heap.release(old.index);
        s.ycbcr = .{ .heap = heap, .index = try heap.ycbcr(self.ctx, s.image.handle, &cfg.ycbcr, cfg.slots), .slots = cfg.slots, .conversion = &cfg.ycbcr };
    }

    // Whatever layout FFmpeg left it in → GENERAL (unified layouts cover decode too).
    // The decode's writes are ordered by the semaphore wait below (at compute);
    // this only chains the layout change after that wait.
    const b: vk.ImageMemoryBarrier2 = .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{},
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_sampled_read = true },
        .old_layout = @enumFromInt(s.vkf.layout[0]),
        .new_layout = gpu.Image.layout,
        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .image = s.image.handle,
        .subresource_range = .{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 },
    };
    cmd.pipelineBarrier2(&.{ .image_memory_barrier_count = 1, .p_image_memory_barriers = @ptrCast(&b) });

    gpu.ColorConvert.recordToRgb(cmd, cfg, s.ycbcr.?.index, .{ f.width, f.height }, dst);

    const v = s.vkf.sem_value[0];
    return .{
        // Decode done → before our compute reads it; FFmpeg's next use waits on our
        // compute (the only stage that touched it).
        .wait = .{ .semaphore = s.sem.semaphore, .value = v, .stage_mask = .{ .compute_shader = true }, .device_index = 0 },
        .signal = .{ .semaphore = s.sem.semaphore, .value = v + 1, .stage_mask = .{ .compute_shader = true }, .device_index = 0 },
    };
}

/// `record`'s commands will never be submitted (an error in between): unlock the
/// frame unchanged (FFmpeg would otherwise block on it for good). Callers pair
/// every `record` with exactly one of `submitted` / `abandon`.
pub fn abandon(_: *const Converter, f: Decoder.Frame) void {
    const vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(f.frames_ctx.hwctx));
    vkfc.unlock_frame.?(f.frames_ctx, f.surface.vkf);
}

/// After submitting `record`'s commands with its `Sync`: publish the new semaphore
/// value and layout to FFmpeg and unlock the frame.
pub fn submitted(_: *const Converter, f: Decoder.Frame) void {
    const s = f.surface;
    s.vkf.sem_value[0] += 1;
    s.vkf.layout[0] = c.VK_IMAGE_LAYOUT_GENERAL;
    s.vkf.access[0] = c.VK_ACCESS_2_SHADER_SAMPLED_READ_BIT;
    const vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(f.frames_ctx.hwctx));
    vkfc.unlock_frame.?(f.frames_ctx, s.vkf);
}
