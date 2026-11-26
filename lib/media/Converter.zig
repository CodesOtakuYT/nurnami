//! Decoded YUV frame → RGBA image on the GPU through a hardware YCbCr sampler,
//! sampling the decoder's image directly (no copy). Follows the AVVkFrame protocol:
//! lock, wait the frame's timeline at `sem_value`, signal `sem_value + 1`, bump, unlock.
//!
//! One conversion + shader per colour configuration (format, matrix, range), created
//! on first use and cached.
const Converter = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const c = @import("c");
const Decoder = @import("Decoder.zig");
const vk = gpu.vk;
const SpinLock = @import("sys").SpinLock;

pub const max_configs = 8;

const Config = struct {
    ycbcr: gpu.Ycbcr,
    shader: vk.ShaderEXT,
    slots: u32,
};

ctx: *const gpu.Context,
configs: [max_configs]*Config = undefined,
count: usize = 0,
gpa: std.mem.Allocator,
/// Shared by decode threads of one device: config lookup/creation is locked.
lock: SpinLock = .{},

pub fn init(gpa: std.mem.Allocator, ctx: *const gpu.Context) Converter {
    return .{ .ctx = ctx, .gpa = gpa };
}

pub fn deinit(self: *Converter) void {
    for (self.configs[0..self.count]) |cfg| {
        gpu.Shader.destroy(self.ctx, cfg.shader);
        cfg.ycbcr.deinit(self.ctx);
        self.gpa.destroy(cfg);
    }
}

fn config(self: *Converter, heap: *const gpu.Heap, f: Decoder.Frame) !*Config {
    const desc: gpu.Ycbcr.Desc = .{
        .format = f.surface.image.format,
        .model = switch (f.color.matrix) {
            .bt601 => .bt601,
            .bt709 => .bt709,
            .bt2020 => .bt2020,
        },
        .full_range = f.color.full_range,
        .x_chroma = switch (f.color.chroma) {
            .left, .top_left => .cosited_even,
            .center, .top => .midpoint,
        },
        .y_chroma = switch (f.color.chroma) {
            .left, .center => .midpoint,
            .top_left, .top => .cosited_even,
        },
    };
    self.lock.lock();
    defer self.lock.unlock();
    for (self.configs[0..self.count]) |cfg| if (std.meta.eql(cfg.ycbcr.desc, desc)) return cfg;
    std.debug.assert(self.count < max_configs);
    const cfg = try self.gpa.create(Config);
    try cfg.ycbcr.init(self.ctx, desc);
    cfg.slots = try gpu.Ycbcr.descriptorCount(self.ctx, desc.format, f.surface.image_usage, f.surface.image_flags);
    cfg.shader = try gpu.Shader.createWith(self.ctx, .compute, spirv.@"yuv_to_rgba.comp", .{ .ycbcr = &cfg.ycbcr, .heap_stride = @intCast(heap.stride) });
    self.configs[self.count] = cfg;
    self.count += 1;
    return cfg;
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

    if (s.ycbcr == null or s.ycbcr.?.conversion != &cfg.ycbcr) {
        if (s.ycbcr) |old| old.heap.releaseRun(s.gpa, old.index, old.slots);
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

    gpu.Shader.bindCompute(cmd, cfg.shader);
    const Push = extern struct { yuv_slot: u32, size: [2]u32, dst: u32 };
    gpu.Heap.push(cmd, &Push{ .yuv_slot = @intFromEnum(s.ycbcr.?.index), .size = .{ f.width, f.height }, .dst = @intFromEnum(dst) });
    cmd.dispatch((f.width + 15) / 16, (f.height + 7) / 8, 1);

    const v = s.vkf.sem_value[0];
    return .{
        // Decode done → before our compute reads it; FFmpeg's next use waits on our
        // compute (the only stage that touched it).
        .wait = .{ .semaphore = s.sem.semaphore, .value = v, .stage_mask = .{ .compute_shader = true }, .device_index = 0 },
        .signal = .{ .semaphore = s.sem.semaphore, .value = v + 1, .stage_mask = .{ .compute_shader = true }, .device_index = 0 },
    };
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
