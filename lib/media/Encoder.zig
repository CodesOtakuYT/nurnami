//! Hardware video encode on our Vulkan device (FFmpeg's h264_vulkan / hevc_vulkan:
//! Vulkan Video encode, NVENC on NVIDIA). Zero copy to the CPU: decoded frames are
//! copied GPU→GPU (vkCmdCopyImage per plane) into the encoder's source frames —
//! our images, from `Frames` — and only the compressed packets come back.
//!
//! Two inputs:
//!   * `encode(Decoder.Frame)` — a decoded frame, copied plane by plane (transcode);
//!   * `encodeImage(rgb image)` — any RGB image (e.g. a screencast frame),
//!     converted by a compute pass (rgb_to_nv12) straight into the source frame.
//!
//! Frame sync follows FFmpeg's AVVkFrame protocol: lock, wait at `sem_value`,
//! signal `sem_value + 1`, unlock.
const Encoder = @This();
const std = @import("std");
const gpu = @import("gpu");
const c = @import("c");
const Device = @import("Device.zig");
const Decoder = @import("Decoder.zig");
const Frames = @import("Frames.zig");
const Output = @import("Output.zig");
const averr = @import("container").averr;
const vk = gpu.vk;
const spirv = @import("spirv");

pub const Codec = enum { h264, hevc };

pub const Options = struct {
    codec: Codec,
    width: u32,
    height: u32,
    /// 10-bit (P010) instead of 8-bit (NV12) source frames.
    deep: bool = false,
    /// Time base of the pts the frames carry (the decoder's stream time base).
    time_base: c.AVRational,
    framerate: c.AVRational,
    /// Constant QP (lower = better/larger); null = the encoder's default rate control.
    qp: ?u8 = null,
    /// Frames between keyframes (seek granularity); null = 2 s at `framerate`.
    gop: ?u32 = null,
    /// Output container wants codec headers out of band (MP4, MKV).
    global_header: bool = true,
    /// For `encodeImage` (RGB input): the descriptor heap the conversion uses.
    heap: ?*gpu.Heap = null,
    /// What the input RGB is (tagged on the stream).
    rgb_is_srgb: bool = false,
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
codec: *c.AVCodecContext,
out: Output,
frames_ref: [*c]c.AVBufferRef,
pools: std.ArrayList(*c.AVBufferPool) = .empty,
/// Copies run on the main queue (transfer) with their own recorder.
rec: gpu.Recorder,
params: *c.AVCodecParameters,
frames_in: u64 = 0,
heap: ?*gpu.Heap = null,
rgb_shader: ?vk.ShaderEXT = null,

pub fn open(gpa: std.mem.Allocator, device: *Device, o: Options) !*Encoder {
    const self = try gpa.create(Encoder);
    errdefer gpa.destroy(self);
    const name: [*:0]const u8 = switch (o.codec) {
        .h264 => "h264_vulkan",
        .hevc => "hevc_vulkan",
    };
    const enc = c.avcodec_find_encoder_by_name(name) orelse return error.Unsupported;
    var codec: [*c]c.AVCodecContext = c.avcodec_alloc_context3(enc);
    errdefer c.avcodec_free_context(&codec);
    codec.*.width = @intCast(o.width);
    codec.*.height = @intCast(o.height);
    codec.*.time_base = o.time_base;
    codec.*.framerate = o.framerate;
    codec.*.gop_size = @intCast(o.gop orelse @max(1, @divTrunc(2 * o.framerate.num, @max(1, o.framerate.den))));
    // Every GOP starts with an IDR (a real, seekable keyframe): idr_interval counts
    // non-IDR I-frames between IDRs, 0 = every I-frame is an IDR (tested).
    _ = c.av_opt_set_int(codec.*.priv_data, "idr_interval", 0, 0);
    codec.*.pix_fmt = c.AV_PIX_FMT_VULKAN;
    codec.*.hw_device_ctx = c.av_buffer_ref(device.hw);
    if (o.global_header) codec.*.flags |= c.AV_CODEC_FLAG_GLOBAL_HEADER;
    if (o.heap != null) {
        // RGB input converted with BT.709 limited range (rgb_to_nv12).
        codec.*.colorspace = c.AVCOL_SPC_BT709;
        codec.*.color_range = c.AVCOL_RANGE_MPEG;
        codec.*.color_primaries = c.AVCOL_PRI_BT709;
        codec.*.color_trc = if (o.rgb_is_srgb) c.AVCOL_TRC_IEC61966_2_1 else c.AVCOL_TRC_BT709;
    }
    if (o.qp) |qp| {
        _ = c.av_opt_set_int(codec.*.priv_data, "qp", qp, 0);
        _ = c.av_opt_set(codec.*.priv_data, "rc_mode", "cqp", 0);
    }

    self.* = .{
        .gpa = gpa,
        .ctx = device.ctx,
        .codec = codec,
        .out = .{ .codec = codec },
        .frames_ref = c.av_hwframe_ctx_alloc(device.hw) orelse return error.OutOfMemory,
        .rec = try gpu.Recorder.init(device.ctx, gpa, device.ctx.main),
        .params = c.avcodec_parameters_alloc() orelse return error.OutOfMemory,
        .heap = o.heap,
    };
    if (o.heap != null) {
        std.debug.assert(!o.deep); // 8-bit RGB sources → NV12
        self.rgb_shader = try gpu.Shader.create(device.ctx, .compute, spirv.@"rgb_to_nv12.comp");
    }
    // Source frames: ours (Frames), usable by any encode profile (video
    // maintenance 1), filled by transfer copies.
    const hwfc: *c.AVHWFramesContext = @ptrCast(@alignCast(self.frames_ref.*.data));
    hwfc.format = c.AV_PIX_FMT_VULKAN;
    hwfc.sw_format = if (o.deep) c.AV_PIX_FMT_P010LE else c.AV_PIX_FMT_NV12;
    hwfc.width = @intCast(o.width);
    hwfc.height = @intCast(o.height);
    const vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(hwfc.hwctx));
    vkfc.usage = c.VK_IMAGE_USAGE_VIDEO_ENCODE_SRC_BIT_KHR | c.VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    vkfc.img_flags = c.VK_IMAGE_CREATE_VIDEO_PROFILE_INDEPENDENT_BIT_KHR;
    if (o.heap != null) {
        // Per-plane storage views for the RGB conversion.
        vkfc.usage |= c.VK_IMAGE_USAGE_STORAGE_BIT;
        vkfc.img_flags |= c.VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT | c.VK_IMAGE_CREATE_EXTENDED_USAGE_BIT;
    }
    try Frames.usePool(gpa, device.ctx, hwfc, &self.pools);
    var r = c.av_hwframe_ctx_init(self.frames_ref);
    if (r < 0) return averr("av_hwframe_ctx_init (encoder)", r);
    codec.*.hw_frames_ctx = c.av_buffer_ref(self.frames_ref);
    r = c.avcodec_open2(codec, enc, null);
    if (r < 0) return averr("avcodec_open2 (encoder)", r);
    r = c.avcodec_parameters_from_context(self.params, codec);
    if (r < 0) return averr("avcodec_parameters_from_context", r);
    return self;
}

pub fn close(self: *Encoder) void {
    self.out.deinit();
    self.rec.deinit(self.ctx); // waits for our copies
    if (self.rgb_shader) |sh| gpu.Shader.destroy(self.ctx, sh);
    var codec: [*c]c.AVCodecContext = self.codec;
    c.avcodec_free_context(&codec);
    c.av_buffer_unref(&self.frames_ref);
    for (self.pools.items) |p| {
        var pool: ?*c.AVBufferPool = p;
        c.av_buffer_pool_uninit(&pool);
    }
    self.pools.deinit(self.gpa);
    var params: [*c]c.AVCodecParameters = self.params;
    c.avcodec_parameters_free(&params);
    self.gpa.destroy(self);
}

/// Encode a decoded frame: GPU copy into a source frame, then hand it to the
/// encoder (its pts is the decoded frame's, in the decoder's time base).
pub fn encode(self: *Encoder, src: Decoder.Frame) !void {
    const dst: *c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    defer {
        var f: [*c]c.AVFrame = dst;
        c.av_frame_free(&f);
    }
    const r = c.av_hwframe_get_buffer(self.frames_ref, dst, 0);
    if (r < 0) return averr("av_hwframe_get_buffer", r);
    try self.copy(src, dst);
    dst.pts = src.av.pts;
    try self.out.send(dst);
    self.frames_in += 1;
}

/// Encode an RGB image (sampled, `width`×`height`): converted on the GPU into a
/// source frame. Waits `wait` (e.g. the producer's write fence) first. `pts` is in
/// `Options.time_base`. Returns the point on `timeline()` after which `src` is no
/// longer read.
pub fn encodeImage(self: *Encoder, src: *const gpu.Image, wait: ?vk.SemaphoreSubmitInfo, pts: i64) !u64 {
    const heap = self.heap.?;
    const dst: *c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    defer {
        var f: [*c]c.AVFrame = dst;
        c.av_frame_free(&f);
    }
    const r = c.av_hwframe_get_buffer(self.frames_ref, dst, 0);
    if (r < 0) return averr("av_hwframe_get_buffer", r);
    const d = Frames.surfaceOf(dst);
    const fc: *c.AVHWFramesContext = @ptrCast(@alignCast(dst.hw_frames_ctx.*.data));
    const vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(fc.hwctx));
    vkfc.lock_frame.?(fc, d.vkf);

    // Views for this conversion; their slots are freed once the GPU is past it.
    const src_i = try heap.image(self.ctx, .sampled, src.handle, src.format);
    const y_i = try heap.plane(self.ctx, .storage, d.image.handle, .r8_unorm, 0);
    const uv_i = try heap.plane(self.ctx, .storage, d.image.handle, .r8g8_unorm, 1);

    const cmd = try self.rec.begin(self.ctx);
    const range: vk.ImageSubresourceRange = .{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 };
    const bar: vk.ImageMemoryBarrier2 = .{ .src_stage_mask = .{ .compute_shader = true }, .src_access_mask = .{}, .dst_stage_mask = .{ .compute_shader = true }, .dst_access_mask = .{ .shader_storage_write = true }, .old_layout = @enumFromInt(d.vkf.layout[0]), .new_layout = gpu.Image.layout, .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED, .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED, .image = d.image.handle, .subresource_range = range };
    cmd.pipelineBarrier2(&.{ .image_memory_barrier_count = 1, .p_image_memory_barriers = @ptrCast(&bar) });
    heap.bind(cmd);
    gpu.Shader.bindCompute(cmd, self.rgb_shader.?);
    const w: u32 = @intCast(dst.width);
    const h: u32 = @intCast(dst.height);
    const Push = extern struct { size: [2]u32, src: u32, y: u32, uv: u32 };
    gpu.Heap.push(cmd, &Push{ .size = .{ w, h }, .src = @intFromEnum(src_i), .y = @intFromEnum(y_i), .uv = @intFromEnum(uv_i) });
    cmd.dispatch((w / 2 + 15) / 16, (h / 2 + 7) / 8, 1);

    var waits: [2]vk.SemaphoreSubmitInfo = undefined;
    var nw: usize = 0;
    waits[nw] = .{ .semaphore = d.sem.semaphore, .value = d.vkf.sem_value[0], .stage_mask = .{ .compute_shader = true }, .device_index = 0 };
    nw += 1;
    if (wait) |x| {
        waits[nw] = x;
        nw += 1;
    }
    const signal: vk.SemaphoreSubmitInfo = .{ .semaphore = d.sem.semaphore, .value = d.vkf.sem_value[0] + 1, .stage_mask = .{ .compute_shader = true }, .device_index = 0 };
    const value = try self.rec.submit(self.ctx, waits[0..nw], &.{signal});
    for ([_]gpu.Heap.Index{ src_i, y_i, uv_i }) |i| self.ctx.retire.after(&self.rec.timeline, value, .{ .heap_slot = .{ .heap = heap, .index = i } });
    d.vkf.sem_value[0] += 1;
    d.vkf.layout[0] = c.VK_IMAGE_LAYOUT_GENERAL;
    d.vkf.access[0] = c.VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT;
    vkfc.unlock_frame.?(fc, d.vkf);

    dst.pts = pts;
    try self.out.send(dst);
    self.frames_in += 1;
    return value;
}

/// The timeline `encodeImage`'s return values refer to.
pub fn timeline(self: *const Encoder) *const gpu.Timeline {
    return &self.rec.timeline;
}

/// No more frames: the encoder drains what it holds.
pub fn flush(self: *Encoder) !void {
    try self.out.send(null);
}

/// Next encoded packet into `pkt`; false when the encoder needs more input (or is
/// drained after `flush`).
pub fn receive(self: *Encoder, pkt: *c.AVPacket) !bool {
    return self.out.receive(pkt);
}

fn copy(self: *Encoder, src: Decoder.Frame, dst_av: *c.AVFrame) !void {
    const s = src.surface;
    const d = Frames.surfaceOf(dst_av);
    const src_fc = src.frames_ctx;
    const dst_fc: *c.AVHWFramesContext = @ptrCast(@alignCast(dst_av.hw_frames_ctx.*.data));
    const src_vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(src_fc.hwctx));
    const dst_vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(dst_fc.hwctx));
    src_vkfc.lock_frame.?(src_fc, s.vkf);
    defer src_vkfc.unlock_frame.?(src_fc, s.vkf);
    dst_vkfc.lock_frame.?(dst_fc, d.vkf);
    defer dst_vkfc.unlock_frame.?(dst_fc, d.vkf);

    const cmd = try self.rec.begin(self.ctx);
    // Whatever layouts FFmpeg left → GENERAL (unified layouts); ordered after the
    // semaphore waits at the copy stage.
    const range: vk.ImageSubresourceRange = .{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 };
    const bars = [_]vk.ImageMemoryBarrier2{
        .{ .src_stage_mask = .{ .copy = true }, .src_access_mask = .{}, .dst_stage_mask = .{ .copy = true }, .dst_access_mask = .{ .transfer_read = true }, .old_layout = @enumFromInt(s.vkf.layout[0]), .new_layout = gpu.Image.layout, .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED, .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED, .image = s.image.handle, .subresource_range = range },
        .{ .src_stage_mask = .{ .copy = true }, .src_access_mask = .{}, .dst_stage_mask = .{ .copy = true }, .dst_access_mask = .{ .transfer_write = true }, .old_layout = @enumFromInt(d.vkf.layout[0]), .new_layout = gpu.Image.layout, .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED, .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED, .image = d.image.handle, .subresource_range = range },
    };
    cmd.pipelineBarrier2(&.{ .image_memory_barrier_count = bars.len, .p_image_memory_barriers = &bars });
    // Luma, then the interleaved chroma plane at half size (4:2:0).
    const w: u32 = @intCast(dst_av.width);
    const h: u32 = @intCast(dst_av.height);
    const regions = [_]vk.ImageCopy{
        .{ .src_subresource = plane(.{ .plane_0 = true }), .src_offset = .{ .x = 0, .y = 0, .z = 0 }, .dst_subresource = plane(.{ .plane_0 = true }), .dst_offset = .{ .x = 0, .y = 0, .z = 0 }, .extent = .{ .width = w, .height = h, .depth = 1 } },
        .{ .src_subresource = plane(.{ .plane_1 = true }), .src_offset = .{ .x = 0, .y = 0, .z = 0 }, .dst_subresource = plane(.{ .plane_1 = true }), .dst_offset = .{ .x = 0, .y = 0, .z = 0 }, .extent = .{ .width = w / 2, .height = h / 2, .depth = 1 } },
    };
    cmd.copyImage(s.image.handle, gpu.Image.layout, d.image.handle, gpu.Image.layout, &regions);
    const waits = [_]vk.SemaphoreSubmitInfo{
        .{ .semaphore = s.sem.semaphore, .value = s.vkf.sem_value[0], .stage_mask = .{ .copy = true }, .device_index = 0 },
        .{ .semaphore = d.sem.semaphore, .value = d.vkf.sem_value[0], .stage_mask = .{ .copy = true }, .device_index = 0 },
    };
    const signals = [_]vk.SemaphoreSubmitInfo{
        .{ .semaphore = s.sem.semaphore, .value = s.vkf.sem_value[0] + 1, .stage_mask = .{ .copy = true }, .device_index = 0 },
        .{ .semaphore = d.sem.semaphore, .value = d.vkf.sem_value[0] + 1, .stage_mask = .{ .copy = true }, .device_index = 0 },
    };
    _ = try self.rec.submit(self.ctx, &waits, &signals);
    for ([_]*c.AVVkFrame{ s.vkf, d.vkf }, [_]c_uint{ c.VK_ACCESS_2_TRANSFER_READ_BIT, c.VK_ACCESS_2_TRANSFER_WRITE_BIT }) |f, acc| {
        f.sem_value[0] += 1;
        f.layout[0] = c.VK_IMAGE_LAYOUT_GENERAL;
        f.access[0] = acc;
    }
}

fn plane(aspect: vk.ImageAspectFlags) vk.ImageSubresourceLayers {
    return .{ .aspect_mask = aspect, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
}
