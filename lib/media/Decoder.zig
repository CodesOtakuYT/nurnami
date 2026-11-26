//! Hardware video decode (Vulkan Video via FFmpeg) on our device.
//!
//! * Input: a file read through io_uring (`File`).
//! * Output frames: we supply the hwframes pool, so every output image is a
//!   `gpu.Image` whose memory comes from `ctx.memory` (FFmpeg's DPB stays internal).
//!   Images are concurrent across the decode/main/compute families (no ownership
//!   transfers), MUTABLE_FORMAT + EXTENDED_USAGE + sampled so consumers can view each
//!   plane through the descriptor heap.
//! * Sync: every frame carries FFmpeg's timeline semaphore; consumers wait on
//!   `vk.sem_value` and signal +1 (see `Converter`), the standard AVVkFrame protocol.
const Decoder = @This();
const std = @import("std");
const log = std.log.scoped(.media);
const gpu = @import("gpu");
const c = @import("c");
const File = @import("File.zig");
const Device = @import("Device.zig");
const averr = Device.averr;
const vk = gpu.vk;

/// One pooled output image (owned by the pool buffer; freed with it).
pub const Surface = struct {
    ctx: *const gpu.Context,
    image: gpu.Image,
    image_usage: vk.ImageUsageFlags,
    image_flags: vk.ImageCreateFlags,
    sem: gpu.Timeline,
    vkf: *c.AVVkFrame,
    /// YCbCr heap descriptor, written by the first consumer (Converter) and cached
    /// with the pooled image.
    ycbcr: ?struct { heap: *gpu.Heap, index: gpu.Heap.Index, slots: u32, conversion: *const gpu.Ycbcr } = null,
    gpa: std.mem.Allocator,
};

pub const Color = struct {
    matrix: enum { bt601, bt709, bt2020 },
    full_range: bool,
    bit_depth: u8,
    /// 4:2:0 chroma siting.
    chroma: Chroma,
    /// Primaries, transfer and HDR metadata of the decoded RGB.
    space: gpu.color.Space,
};

pub const Chroma = enum {
    /// MPEG-2 / H.264 / HEVC default: co-sited horizontally, centered vertically.
    left,
    /// MPEG-1 / JPEG: centered both ways.
    center,
    /// Co-sited both ways (BT.2020 / some AV1).
    top_left,
    /// Centered horizontally, co-sited vertically.
    top,
};

pub const Frame = struct {
    av: *c.AVFrame,
    surface: *Surface,
    frames_ctx: *c.AVHWFramesContext,
    /// Visible size (the image may be larger: codec alignment).
    width: u32,
    height: u32,
    /// Presentation time in ns from stream start.
    pts_ns: i64,
    color: Color,
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
device: *Device,
file: *File,
fmt: *c.AVFormatContext,
stream: c_int,
codec: *c.AVCodecContext,
packet: *c.AVPacket,
time_base: c.AVRational,
eof_sent: bool = false,
/// Pools we gave FFmpeg (one per frames context; streams can reinit). FFmpeg never
/// uninits a caller-supplied pool, so `close` does; each pool then frees itself when
/// its last outstanding frame is released.
pools: std.ArrayList(*c.AVBufferPool) = .empty,

pub fn open(gpa: std.mem.Allocator, device: *Device, path: []const u8) !*Decoder {
    const self = try gpa.create(Decoder);
    errdefer gpa.destroy(self);
    const file = try gpa.create(File);
    errdefer gpa.destroy(file);
    try file.open(path);
    errdefer file.close();

    var fmt: [*c]c.AVFormatContext = c.avformat_alloc_context();
    fmt.*.pb = file.avio;
    var r = c.avformat_open_input(&fmt, null, null, null);
    if (r < 0) return averr("avformat_open_input", r);
    errdefer c.avformat_close_input(&fmt);
    r = c.avformat_find_stream_info(fmt, null);
    if (r < 0) return averr("avformat_find_stream_info", r);

    const stream = c.av_find_best_stream(fmt, c.AVMEDIA_TYPE_VIDEO, -1, -1, null, 0);
    if (stream < 0) return averr("av_find_best_stream", stream);
    const codec_desc = vulkanDecoder(fmt.*.streams[@intCast(stream)].*.codecpar.*.codec_id) orelse {
        log.err("no FFmpeg decoder with a Vulkan hwaccel for this codec", .{});
        return error.Unsupported;
    };
    var codec: [*c]c.AVCodecContext = c.avcodec_alloc_context3(codec_desc);
    errdefer c.avcodec_free_context(&codec);
    const st = fmt.*.streams[@intCast(stream)];
    r = c.avcodec_parameters_to_context(codec, st.*.codecpar);
    if (r < 0) return averr("avcodec_parameters_to_context", r);
    codec.*.pkt_timebase = st.*.time_base;
    codec.*.hw_device_ctx = c.av_buffer_ref(device.hw);
    codec.*.get_format = getFormat;
    codec.*.@"opaque" = self;

    self.* = .{
        .gpa = gpa,
        .ctx = device.ctx,
        .device = device,
        .file = file,
        .fmt = fmt,
        .stream = stream,
        .codec = codec,
        .packet = c.av_packet_alloc(),
        .time_base = st.*.time_base,
    };
    r = c.avcodec_open2(codec, codec_desc, null);
    if (r < 0) return averr("avcodec_open2", r);
    return self;
}

/// The decoder for `id` that offers a Vulkan hw config (e.g. FFmpeg's native av1,
/// not libdav1d). There is no software path.
fn vulkanDecoder(id: c.enum_AVCodecID) ?*const c.AVCodec {
    var it: ?*anyopaque = null;
    while (c.av_codec_iterate(&it)) |codec| {
        if (codec.*.id != id or c.av_codec_is_decoder(codec) == 0) continue;
        var i: c_int = 0;
        while (c.avcodec_get_hw_config(codec, i)) |cfg| : (i += 1) {
            if (cfg.*.device_type == c.AV_HWDEVICE_TYPE_VULKAN and cfg.*.methods & c.AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX != 0) return codec;
        }
    }
    return null;
}

pub fn close(self: *Decoder) void {
    var codec: [*c]c.AVCodecContext = self.codec;
    c.avcodec_free_context(&codec);
    for (self.pools.items) |p| {
        var pool: ?*c.AVBufferPool = p;
        c.av_buffer_pool_uninit(&pool);
    }
    self.pools.deinit(self.gpa);
    var pkt: [*c]c.AVPacket = self.packet;
    c.av_packet_free(&pkt);
    var fmt: [*c]c.AVFormatContext = self.fmt;
    c.avformat_close_input(&fmt);
    self.file.close();
    self.gpa.destroy(self.file);
    self.gpa.destroy(self);
}

/// Container duration in ns (0 if unknown).
pub fn durationNs(self: *const Decoder) i64 {
    return if (self.fmt.duration > 0) self.fmt.duration * 1000 else 0;
}

/// Seek so the next frames start at the keyframe at or before `ns` (stream time,
/// ns from stream start); callers drop frames before `ns` for an exact position.
pub fn seek(self: *Decoder, ns: i64) !void {
    const st = self.fmt.*.streams[@intCast(self.stream)];
    const ts = c.av_rescale_q(ns, .{ .num = 1, .den = 1_000_000_000 }, st.*.time_base);
    const r = c.av_seek_frame(self.fmt, self.stream, ts, c.AVSEEK_FLAG_BACKWARD);
    if (r < 0) return averr("av_seek_frame", r);
    c.avcodec_flush_buffers(self.codec);
    self.eof_sent = false;
}

/// Skip decoding non-reference frames (seek catch-up: frames before the target are
/// never shown, and nothing else depends on non-reference ones).
pub fn skipNonRef(self: *Decoder, on: bool) void {
    self.codec.skip_frame = if (on) c.AVDISCARD_NONREF else c.AVDISCARD_DEFAULT;
}

/// Back to the start of the stream (for looping).
pub fn rewind(self: *Decoder) !void {
    const r = c.av_seek_frame(self.fmt, self.stream, 0, c.AVSEEK_FLAG_BACKWARD);
    if (r < 0) return averr("av_seek_frame", r);
    c.avcodec_flush_buffers(self.codec);
    self.eof_sent = false;
}

/// Next decoded frame in presentation order, or null at end of stream.
/// Release with `release`.
pub fn next(self: *Decoder) !?Frame {
    const frame = c.av_frame_alloc() orelse return error.OutOfMemory;
    errdefer {
        var f: [*c]c.AVFrame = frame;
        c.av_frame_free(&f);
    }
    while (true) {
        const r = c.avcodec_receive_frame(self.codec, frame);
        if (r == 0) return self.wrap(frame);
        if (r == c.AVERROR_EOF) {
            var f: [*c]c.AVFrame = frame;
            c.av_frame_free(&f);
            return null;
        }
        if (r != c.AVERROR(c.EAGAIN)) return averr("avcodec_receive_frame", r);
        try self.feed();
    }
}

fn feed(self: *Decoder) !void {
    while (true) {
        const r = c.av_read_frame(self.fmt, self.packet);
        if (r == c.AVERROR_EOF) {
            if (!self.eof_sent) {
                _ = c.avcodec_send_packet(self.codec, null);
                self.eof_sent = true;
            }
            return;
        }
        if (r < 0) return averr("av_read_frame", r);
        defer c.av_packet_unref(self.packet);
        if (self.packet.*.stream_index != self.stream) continue;
        const s = c.avcodec_send_packet(self.codec, self.packet);
        if (s < 0) return averr("avcodec_send_packet", s);
        return;
    }
}

fn wrap(self: *Decoder, frame: *c.AVFrame) Frame {
    std.debug.assert(frame.format == c.AV_PIX_FMT_VULKAN);
    const vkf: *c.AVVkFrame = @ptrCast(@alignCast(frame.data[0]));
    const hwfc: *c.AVHWFramesContext = @ptrCast(@alignCast(frame.hw_frames_ctx.*.data));
    const surface: *Surface = @ptrCast(@alignCast(c.av_buffer_pool_buffer_get_opaque(frame.buf[0])));
    std.debug.assert(surface.vkf == vkf);
    const desc = c.av_pix_fmt_desc_get(hwfc.sw_format);
    const pts = if (frame.pts == c.AV_NOPTS_VALUE) frame.best_effort_timestamp else frame.pts;
    return .{
        .av = frame,
        .surface = surface,
        .frames_ctx = hwfc,
        .width = @intCast(frame.width),
        .height = @intCast(frame.height),
        .pts_ns = c.av_rescale_q(pts, self.time_base, .{ .num = 1, .den = 1_000_000_000 }),
        .color = .{
            .space = spaceOf(frame),
            .matrix = switch (frame.colorspace) {
                c.AVCOL_SPC_BT709 => .bt709,
                c.AVCOL_SPC_BT2020_NCL, c.AVCOL_SPC_BT2020_CL => .bt2020,
                c.AVCOL_SPC_UNSPECIFIED => if (frame.height > 576) .bt709 else .bt601,
                else => .bt601,
            },
            .full_range = frame.color_range == c.AVCOL_RANGE_JPEG,
            .bit_depth = @intCast(desc.*.comp[0].depth),
            .chroma = switch (frame.chroma_location) {
                c.AVCHROMA_LOC_LEFT, c.AVCHROMA_LOC_BOTTOMLEFT => .left,
                c.AVCHROMA_LOC_CENTER, c.AVCHROMA_LOC_BOTTOM => .center,
                c.AVCHROMA_LOC_TOPLEFT => .top_left,
                c.AVCHROMA_LOC_TOP => .top,
                // Unspecified: the codec's own default for MPEG-family codecs
                // (H.264/HEVC/VVC VUI default = left); otherwise FFmpeg/swscale's
                // convention (center), e.g. AV1 CSP_UNKNOWN, VP9.
                else => switch (self.codec.codec_id) {
                    c.AV_CODEC_ID_H264, c.AV_CODEC_ID_HEVC, c.AV_CODEC_ID_VVC, c.AV_CODEC_ID_MPEG2VIDEO => .left,
                    else => .center,
                },
            },
        },
    };
}

pub fn release(_: *Decoder, f: Frame) void {
    var av: [*c]c.AVFrame = f.av;
    c.av_frame_free(&av);
}

// ---- hwframes with our own pool ---------------------------------------------

fn getFormat(avctx: [*c]c.AVCodecContext, fmts: [*c]const c.enum_AVPixelFormat) callconv(.c) c.enum_AVPixelFormat {
    const self: *Decoder = @ptrCast(@alignCast(avctx.*.@"opaque"));
    var i: usize = 0;
    while (fmts[i] != c.AV_PIX_FMT_NONE) : (i += 1) {
        if (fmts[i] != c.AV_PIX_FMT_VULKAN) continue;
        self.setupFrames(avctx) catch return c.AV_PIX_FMT_NONE;
        return c.AV_PIX_FMT_VULKAN;
    }
    log.err("decoder offers no Vulkan path for this stream", .{});
    return c.AV_PIX_FMT_NONE;
}

fn setupFrames(self: *Decoder, avctx: [*c]c.AVCodecContext) !void {
    var frames_ref: [*c]c.AVBufferRef = null;
    var r = c.avcodec_get_hw_frames_parameters(avctx, self.device.hw, c.AV_PIX_FMT_VULKAN, &frames_ref);
    if (r < 0) return averr("avcodec_get_hw_frames_parameters", r);
    errdefer c.av_buffer_unref(&frames_ref);
    const hwfc: *c.AVHWFramesContext = @ptrCast(@alignCast(frames_ref.*.data));
    const vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(hwfc.hwctx));
    vkfc.usage |= c.VK_IMAGE_USAGE_SAMPLED_BIT;
    vkfc.img_flags |= c.VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT | c.VK_IMAGE_CREATE_EXTENDED_USAGE_BIT;
    // `user_opaque` belongs to FFmpeg here (its video profile data); the pool gets
    // its own context instead.
    const pc = try self.gpa.create(PoolCtx);
    pc.* = .{ .decoder = self, .hwfc = hwfc };
    hwfc.pool = c.av_buffer_pool_init2(@sizeOf(c.AVVkFrame), pc, allocSurface, freePool);
    try self.pools.append(self.gpa, hwfc.pool.?);
    r = c.av_hwframe_ctx_init(frames_ref);
    if (r < 0) return averr("av_hwframe_ctx_init", r);
    c.av_buffer_unref(&avctx.*.hw_frames_ctx);
    avctx.*.hw_frames_ctx = frames_ref;
}

const PoolCtx = struct { decoder: *Decoder, hwfc: *c.AVHWFramesContext };

fn freePool(opaque_: ?*anyopaque) callconv(.c) void {
    const pc: *PoolCtx = @ptrCast(@alignCast(opaque_));
    pc.decoder.gpa.destroy(pc);
}

fn allocSurface(opaque_: ?*anyopaque, _: usize) callconv(.c) [*c]c.AVBufferRef {
    const pc: *PoolCtx = @ptrCast(@alignCast(opaque_));
    return pc.decoder.newSurface(pc.hwfc) catch |e| {
        log.err("frame alloc failed: {t}", .{e});
        return null;
    };
}

fn newSurface(self: *Decoder, hwfc: *c.AVHWFramesContext) ![*c]c.AVBufferRef {
    const vkfc: *c.AVVulkanFramesContext = @ptrCast(@alignCast(hwfc.hwctx));
    const ctx = self.ctx;
    const s = try self.gpa.create(Surface);
    errdefer self.gpa.destroy(s);
    const families = [_]u32{ ctx.main.family, ctx.video_decode.family, ctx.compute.family };
    const usage: vk.ImageUsageFlags = @bitCast(@as(u32, @intCast(vkfc.usage)));
    const flags: vk.ImageCreateFlags = @bitCast(@as(u32, @intCast(vkfc.img_flags)));
    s.* = .{
        .ctx = ctx,
        .gpa = self.gpa,
        .image_usage = usage,
        .image_flags = flags,
        .image = try gpu.Image.init(ctx, .{
            .format = @enumFromInt(vkfc.format[0]),
            .extent = .{ .width = @intCast(hwfc.width), .height = @intCast(hwfc.height) },
            .usage = usage,
            .flags = flags,
            .tiling = .device,
            .p_next = vkfc.create_pnext,
            .queue_families = &families,
        }),
        .sem = undefined,
        .vkf = c.av_vk_frame_alloc() orelse return error.OutOfMemory,
    };
    s.sem = try gpu.Timeline.init(ctx);
    const f = s.vkf;
    f.img[0] = Device.raw(c.VkImage, s.image.handle);
    f.tiling = c.VK_IMAGE_TILING_OPTIMAL;
    f.mem[0] = Device.raw(c.VkDeviceMemory, s.image.allocation.memory);
    f.size[0] = @intCast(s.image.allocation.size);
    f.flags = c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    f.access[0] = 0;
    f.layout[0] = c.VK_IMAGE_LAYOUT_UNDEFINED;
    f.sem[0] = Device.raw(c.VkSemaphore, s.sem.semaphore);
    f.sem_value[0] = 0;
    f.queue_family[0] = c.VK_QUEUE_FAMILY_IGNORED;
    s.image.needs_init = false; // FFmpeg transitions from f.layout itself
    return c.av_buffer_create(@ptrCast(f), @sizeOf(c.AVVkFrame), freeSurface, s, 0);
}

fn freeSurface(opaque_: ?*anyopaque, _: [*c]u8) callconv(.c) void {
    const s: *Surface = @ptrCast(@alignCast(opaque_));
    s.sem.wait(s.ctx, s.vkf.sem_value[0]) catch {};
    if (s.ycbcr) |y| y.heap.releaseRun(s.gpa, y.index, y.slots);
    s.sem.deinit(s.ctx);
    s.image.deinit(s.ctx);
    c.av_free(s.vkf);
    s.gpa.destroy(s);
}

/// Color space of a decoded frame; unspecified fields follow the height convention
/// (HD and up: BT.709) like the matrix does.
fn spaceOf(frame: *const c.AVFrame) gpu.color.Space {
    var s: gpu.color.Space = .{
        .primaries = switch (frame.color_primaries) {
            c.AVCOL_PRI_BT2020 => .bt2020,
            c.AVCOL_PRI_BT470BG => .bt601_625,
            c.AVCOL_PRI_SMPTE170M, c.AVCOL_PRI_SMPTE240M => .bt601_525,
            c.AVCOL_PRI_SMPTE432 => .display_p3,
            c.AVCOL_PRI_BT709 => .bt709,
            else => if (frame.height > 576) .bt709 else .bt601_625,
        },
        .transfer = switch (frame.color_trc) {
            c.AVCOL_TRC_SMPTE2084 => .pq,
            c.AVCOL_TRC_ARIB_STD_B67 => .hlg,
            c.AVCOL_TRC_IEC61966_2_1 => .srgb,
            c.AVCOL_TRC_LINEAR => .linear,
            else => .bt1886, // BT.709/601/2020 SDR video, and unspecified
        },
    };
    if (c.av_frame_get_side_data(frame, c.AV_FRAME_DATA_MASTERING_DISPLAY_METADATA)) |sd| {
        const m: *const c.AVMasteringDisplayMetadata = @ptrCast(@alignCast(sd.*.data));
        if (m.has_primaries != 0 and m.has_luminance != 0) {
            const q = struct {
                fn f(r: c.AVRational) f64 {
                    return @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den));
                }
            }.f;
            s.mastering = .{
                .primaries = .{
                    .{ q(m.display_primaries[0][0]), q(m.display_primaries[0][1]) },
                    .{ q(m.display_primaries[1][0]), q(m.display_primaries[1][1]) },
                    .{ q(m.display_primaries[2][0]), q(m.display_primaries[2][1]) },
                    .{ q(m.white_point[0]), q(m.white_point[1]) },
                },
                .min = @floatCast(q(m.min_luminance)),
                .max = @floatCast(q(m.max_luminance)),
            };
        }
    }
    if (c.av_frame_get_side_data(frame, c.AV_FRAME_DATA_CONTENT_LIGHT_LEVEL)) |sd| {
        const l: *const c.AVContentLightMetadata = @ptrCast(@alignCast(sd.*.data));
        s.max_cll = l.MaxCLL;
        s.max_fall = l.MaxFALL;
    }
    return s;
}
