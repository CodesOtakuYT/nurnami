//! Still images through FFmpeg's encoders: PNG (8- or 16-bit, lossless), JPEG, WebP.
//! RGBA pixels in, file bytes out; the format comes from the file extension.
const std = @import("std");
const c = @import("c");
const averr = @import("Device.zig").averr;

pub const Format = enum {
    png,
    jpeg,
    webp,

    pub fn fromPath(path: []const u8) ?Format {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".png")) return .png;
        if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return .jpeg;
        if (std.ascii.eqlIgnoreCase(ext, ".webp")) return .webp;
        return null;
    }
};

pub const Pixels = struct {
    width: u32,
    height: u32,
    /// 8 bits per channel (RGBA8) or 16 (RGBA16, native endian).
    depth: u8,
    data: []const u8,
};

/// Encode `px` as `format` (16-bit input stays 16-bit in PNG; JPEG/WebP are 8-bit).
pub fn encode(gpa: std.mem.Allocator, px: Pixels, format: Format) ![]u8 {
    std.debug.assert(px.depth == 8 or px.depth == 16);
    const codec_id: c.enum_AVCodecID = switch (format) {
        .png => c.AV_CODEC_ID_PNG,
        .jpeg => c.AV_CODEC_ID_MJPEG,
        .webp => c.AV_CODEC_ID_WEBP,
    };
    const enc = c.avcodec_find_encoder(codec_id) orelse return error.NoEncoder;
    const src_fmt: c.enum_AVPixelFormat = if (px.depth == 8) c.AV_PIX_FMT_RGBA else c.AV_PIX_FMT_RGBA64LE;
    const dst_fmt: c.enum_AVPixelFormat = switch (format) {
        .png => if (px.depth == 8) c.AV_PIX_FMT_RGBA else c.AV_PIX_FMT_RGBA64BE,
        .jpeg => c.AV_PIX_FMT_YUVJ444P,
        .webp => c.AV_PIX_FMT_YUVA420P,
    };
    var ctx: [*c]c.AVCodecContext = c.avcodec_alloc_context3(enc) orelse return error.OutOfMemory;
    defer c.avcodec_free_context(&ctx);
    ctx.*.width = @intCast(px.width);
    ctx.*.height = @intCast(px.height);
    ctx.*.pix_fmt = dst_fmt;
    ctx.*.time_base = .{ .num = 1, .den = 1 };
    if (format != .png) ctx.*.global_quality = 2 * c.FF_QP2LAMBDA; // high quality
    if (format == .jpeg) ctx.*.flags |= c.AV_CODEC_FLAG_QSCALE;
    var r = c.avcodec_open2(ctx, enc, null);
    if (r < 0) return averr("avcodec_open2(still)", r);

    var frame: [*c]c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    defer c.av_frame_free(&frame);
    frame.*.format = dst_fmt;
    frame.*.width = ctx.*.width;
    frame.*.height = ctx.*.height;
    r = c.av_frame_get_buffer(frame, 0);
    if (r < 0) return averr("av_frame_get_buffer", r);
    const sws = c.sws_getContext(ctx.*.width, ctx.*.height, src_fmt, ctx.*.width, ctx.*.height, dst_fmt, c.SWS_BICUBIC | c.SWS_ACCURATE_RND | c.SWS_FULL_CHR_H_INT, null, null, null) orelse return error.Swscale;
    defer c.sws_freeContext(sws);
    const src_data = [_][*c]const u8{px.data.ptr};
    const src_stride = [_]c_int{@intCast(px.width * 4 * (px.depth / 8))};
    _ = c.sws_scale(sws, &src_data, &src_stride, 0, ctx.*.height, &frame.*.data, &frame.*.linesize);

    r = c.avcodec_send_frame(ctx, frame);
    if (r < 0) return averr("avcodec_send_frame(still)", r);
    _ = c.avcodec_send_frame(ctx, null);
    var pkt: [*c]c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer c.av_packet_free(&pkt);
    r = c.avcodec_receive_packet(ctx, pkt);
    if (r < 0) return averr("avcodec_receive_packet(still)", r);
    defer c.av_packet_unref(pkt);
    return gpa.dupe(u8, pkt.*.data[0..@intCast(pkt.*.size)]);
}

test "PNG round trip through FFmpeg is exact; JPEG/WebP encode" {
    const gpa = std.testing.allocator;
    var data: [8 * 4 * 4]u8 = undefined;
    for (&data, 0..) |*x, i| x.* = @truncate(i * 37);
    const px: Pixels = .{ .width = 8, .height = 4, .depth = 8, .data = &data };
    const png = try encode(gpa, px, .png);
    defer gpa.free(png);
    try std.testing.expectEqualSlices(u8, "\x89PNG", png[0..4]);
    // Decode it back with FFmpeg's PNG decoder.
    const dec = c.avcodec_find_decoder(c.AV_CODEC_ID_PNG).?;
    var dctx: [*c]c.AVCodecContext = c.avcodec_alloc_context3(dec);
    defer c.avcodec_free_context(&dctx);
    try std.testing.expect(c.avcodec_open2(dctx, dec, null) >= 0);
    var pkt: [*c]c.AVPacket = c.av_packet_alloc();
    defer c.av_packet_free(&pkt);
    pkt.*.data = png.ptr;
    pkt.*.size = @intCast(png.len);
    try std.testing.expect(c.avcodec_send_packet(dctx, pkt) >= 0);
    var f: [*c]c.AVFrame = c.av_frame_alloc();
    defer c.av_frame_free(&f);
    try std.testing.expect(c.avcodec_receive_frame(dctx, f) >= 0);
    for (0..4) |y| try std.testing.expectEqualSlices(u8, data[y * 32 ..][0..32], f.*.data[0][y * @as(usize, @intCast(f.*.linesize[0])) ..][0..32]);
    for ([_]Format{ .jpeg, .webp }) |fmt| {
        const bytes = try encode(gpa, px, fmt);
        defer gpa.free(bytes);
        try std.testing.expect(bytes.len > 16);
    }
}
