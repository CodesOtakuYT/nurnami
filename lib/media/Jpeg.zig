//! Motion-JPEG frames decoded on the CPU (libavcodec's mjpeg): a webcam's
//! compressed frames to Y'CbCr planes, for the GPU to convert. JPEG is
//! full-range BT.601; chroma is 4:2:2 or 4:2:0.
const Jpeg = @This();
const std = @import("std");
const c = @import("c");

ctx: *c.AVCodecContext,
frame: *c.AVFrame,
pkt: *c.AVPacket,
/// The compressed frame, padded as the decoder requires.
scratch: std.ArrayList(u8) = .empty,
gpa: std.mem.Allocator,

pub const Planes = struct {
    width: u32,
    height: u32,
    /// Chroma subsampling: log2 of the horizontal / vertical factor.
    shift: [2]u5,
    planes: [3][*]const u8,
    strides: [3]u32,
};

pub fn init(gpa: std.mem.Allocator) !Jpeg {
    const codec = c.avcodec_find_decoder(c.AV_CODEC_ID_MJPEG) orelse return error.NoMjpegDecoder;
    const ctx = c.avcodec_alloc_context3(codec) orelse return error.OutOfMemory;
    errdefer {
        var x: [*c]c.AVCodecContext = ctx;
        c.avcodec_free_context(&x);
    }
    if (c.avcodec_open2(ctx, codec, null) < 0) return error.DecoderOpen;
    const frame = c.av_frame_alloc() orelse return error.OutOfMemory;
    const pkt = c.av_packet_alloc() orelse return error.OutOfMemory;
    return .{ .ctx = ctx, .frame = frame, .pkt = pkt, .gpa = gpa };
}

pub fn deinit(j: *Jpeg) void {
    var p: [*c]c.AVPacket = j.pkt;
    c.av_packet_free(&p);
    var f: [*c]c.AVFrame = j.frame;
    c.av_frame_free(&f);
    var x: [*c]c.AVCodecContext = j.ctx;
    c.avcodec_free_context(&x);
    j.scratch.deinit(j.gpa);
}

/// One JPEG → its planes (valid until the next decode).
pub fn decode(j: *Jpeg, data: []const u8) !Planes {
    j.scratch.clearRetainingCapacity();
    try j.scratch.appendSlice(j.gpa, data);
    try j.scratch.appendNTimes(j.gpa, 0, c.AV_INPUT_BUFFER_PADDING_SIZE);
    j.pkt.data = j.scratch.items.ptr;
    j.pkt.size = @intCast(data.len);
    if (c.avcodec_send_packet(j.ctx, j.pkt) < 0) return error.BadJpeg;
    if (c.avcodec_receive_frame(j.ctx, j.frame) < 0) return error.BadJpeg;
    const f = j.frame;
    const desc = c.av_pix_fmt_desc_get(f.format) orelse return error.UnknownFormat;
    if (desc.*.nb_components != 3 or desc.*.flags & c.AV_PIX_FMT_FLAG_PLANAR == 0 or desc.*.comp[0].depth != 8) return error.UnsupportedJpeg;
    return .{
        .width = @intCast(f.width),
        .height = @intCast(f.height),
        .shift = .{ @intCast(desc.*.log2_chroma_w), @intCast(desc.*.log2_chroma_h) },
        .planes = .{ f.data[0], f.data[1], f.data[2] },
        .strides = .{ @intCast(f.linesize[0]), @intCast(f.linesize[1]), @intCast(f.linesize[2]) },
    };
}

test "jpeg: a tiny grey JPEG decodes to planes" {
    // Make one with the encoder, then decode it.
    const gpa = std.testing.allocator;
    const enc = c.avcodec_find_encoder(c.AV_CODEC_ID_MJPEG) orelse return error.SkipZigTest;
    var ectx: [*c]c.AVCodecContext = c.avcodec_alloc_context3(enc);
    defer c.avcodec_free_context(&ectx);
    ectx.*.width = 32;
    ectx.*.height = 16;
    ectx.*.pix_fmt = c.AV_PIX_FMT_YUVJ422P;
    ectx.*.time_base = .{ .num = 1, .den = 30 };
    try std.testing.expect(c.avcodec_open2(ectx, enc, null) >= 0);
    var fr: [*c]c.AVFrame = c.av_frame_alloc();
    defer c.av_frame_free(&fr);
    fr.*.width = 32;
    fr.*.height = 16;
    fr.*.format = c.AV_PIX_FMT_YUVJ422P;
    try std.testing.expect(c.av_frame_get_buffer(fr, 0) >= 0);
    for (0..16) |y| {
        @memset(fr.*.data[0][y * @as(usize, @intCast(fr.*.linesize[0])) ..][0..32], 200);
        @memset(fr.*.data[1][y * @as(usize, @intCast(fr.*.linesize[1])) ..][0..16], 128);
        @memset(fr.*.data[2][y * @as(usize, @intCast(fr.*.linesize[2])) ..][0..16], 128);
    }
    try std.testing.expect(c.avcodec_send_frame(ectx, fr) >= 0);
    var pk: [*c]c.AVPacket = c.av_packet_alloc();
    defer c.av_packet_free(&pk);
    try std.testing.expect(c.avcodec_receive_packet(ectx, pk) >= 0);
    var j = try Jpeg.init(gpa);
    defer j.deinit();
    const p = try j.decode(pk.*.data[0..@intCast(pk.*.size)]);
    try std.testing.expectEqual(@as(u32, 32), p.width);
    try std.testing.expectEqual(@as(u5, 1), p.shift[0]);
    try std.testing.expectEqual(@as(u5, 0), p.shift[1]);
    try std.testing.expect(@abs(@as(i32, p.planes[0][5]) - 200) <= 2);
}
