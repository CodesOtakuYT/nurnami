//! Audio decode (FFmpeg, CPU — audio decode is cheap and has no GPU path) +
//! libswresample to interleaved f32 at the output's rate/channels. Input is read
//! through io_uring like video (`File`).
const AudioDecoder = @This();
const std = @import("std");
const c = @import("c");
const File = @import("File.zig");
const averr = @import("Device.zig").averr;

pub const Output = struct { rate: u32 = 48000, channels: u32 = 2 };

pub const Chunk = struct {
    /// Interleaved f32, `frames * channels` samples. Valid until the next `next`.
    samples: []const f32,
    frames: u32,
    /// Presentation time of the first frame, ns from stream start.
    pts_ns: i64,
};

gpa: std.mem.Allocator,
file: *File,
fmt: *c.AVFormatContext,
stream: c_int,
codec: *c.AVCodecContext,
swr: *c.SwrContext,
packet: *c.AVPacket,
frame: *c.AVFrame,
out: Output,
time_base: c.AVRational,
buf: std.ArrayList(f32) = .empty,
eof_sent: bool = false,

pub fn open(gpa: std.mem.Allocator, path: []const u8, out: Output) !*AudioDecoder {
    const self = try gpa.create(AudioDecoder);
    errdefer gpa.destroy(self);
    const file = try gpa.create(File);
    errdefer gpa.destroy(file);
    try file.open(path);
    errdefer file.close();

    var fmt: [*c]c.AVFormatContext = c.avformat_alloc_context();
    fmt.*.pb = file.avio;
    var r = c.avformat_open_input(&fmt, null, null, null);
    if (r < 0) return averr("avformat_open_input", r);
    r = c.avformat_find_stream_info(fmt, null);
    if (r < 0) return averr("avformat_find_stream_info", r);
    var dec: [*c]const c.AVCodec = null;
    const stream = c.av_find_best_stream(fmt, c.AVMEDIA_TYPE_AUDIO, -1, -1, &dec, 0);
    if (stream < 0) return averr("av_find_best_stream(audio)", stream);
    const st = fmt.*.streams[@intCast(stream)];
    const codec = c.avcodec_alloc_context3(dec);
    r = c.avcodec_parameters_to_context(codec, st.*.codecpar);
    if (r < 0) return averr("avcodec_parameters_to_context", r);
    codec.*.pkt_timebase = st.*.time_base;
    r = c.avcodec_open2(codec, dec, null);
    if (r < 0) return averr("avcodec_open2", r);

    var out_layout: c.AVChannelLayout = undefined;
    c.av_channel_layout_default(&out_layout, @intCast(out.channels));
    var swr: ?*c.SwrContext = null;
    r = c.swr_alloc_set_opts2(&swr, &out_layout, @import("formats").f32_interleaved.av, @intCast(out.rate), &codec.*.ch_layout, codec.*.sample_fmt, codec.*.sample_rate, 0, null);
    if (r < 0) return averr("swr_alloc_set_opts2", r);
    r = c.swr_init(swr);
    if (r < 0) return averr("swr_init", r);

    self.* = .{
        .gpa = gpa,
        .file = file,
        .fmt = fmt,
        .stream = stream,
        .codec = codec,
        .swr = swr.?,
        .packet = c.av_packet_alloc(),
        .frame = c.av_frame_alloc(),
        .out = out,
        .time_base = st.*.time_base,
    };
    return self;
}

pub fn close(self: *AudioDecoder) void {
    self.buf.deinit(self.gpa);
    var swr: ?*c.SwrContext = self.swr;
    c.swr_free(&swr);
    var f: [*c]c.AVFrame = self.frame;
    c.av_frame_free(&f);
    var p: [*c]c.AVPacket = self.packet;
    c.av_packet_free(&p);
    var codec: [*c]c.AVCodecContext = self.codec;
    c.avcodec_free_context(&codec);
    var fmt: [*c]c.AVFormatContext = self.fmt;
    c.avformat_close_input(&fmt);
    self.file.close();
    self.gpa.destroy(self.file);
    self.gpa.destroy(self);
}

/// Container duration in ns (0 if unknown).
pub fn durationNs(self: *const AudioDecoder) i64 {
    return if (self.fmt.duration > 0) self.fmt.duration * 1000 else 0;
}

/// Seek so the next frames start at the keyframe at or before `ns` (stream time,
/// ns from stream start); callers drop frames before `ns` for an exact position.
pub fn seek(self: *AudioDecoder, ns: i64) !void {
    const st = self.fmt.*.streams[@intCast(self.stream)];
    const ts = c.av_rescale_q(ns, .{ .num = 1, .den = 1_000_000_000 }, st.*.time_base);
    const r = c.av_seek_frame(self.fmt, self.stream, ts, c.AVSEEK_FLAG_BACKWARD);
    if (r < 0) return averr("av_seek_frame", r);
    c.avcodec_flush_buffers(self.codec);
    self.eof_sent = false;
    self.resetResampler();
}

/// Drop samples the resampler holds from before a seek/rewind.
fn resetResampler(self: *AudioDecoder) void {
    c.swr_close(self.swr);
    _ = c.swr_init(self.swr);
}

pub fn rewind(self: *AudioDecoder) !void {
    const r = c.av_seek_frame(self.fmt, self.stream, 0, c.AVSEEK_FLAG_BACKWARD);
    if (r < 0) return averr("av_seek_frame", r);
    c.avcodec_flush_buffers(self.codec);
    self.eof_sent = false;
    self.resetResampler();
}

/// Next chunk of converted audio, or null at end of stream.
pub fn next(self: *AudioDecoder) !?Chunk {
    while (true) {
        const r = c.avcodec_receive_frame(self.codec, self.frame);
        if (r == 0) {
            defer c.av_frame_unref(self.frame);
            const max_out = c.swr_get_out_samples(self.swr, self.frame.*.nb_samples);
            try self.buf.resize(self.gpa, @as(usize, @intCast(max_out)) * self.out.channels);
            var out_ptr: [*c]u8 = @ptrCast(self.buf.items.ptr);
            const n = c.swr_convert(self.swr, &out_ptr, max_out, @ptrCast(&self.frame.*.extended_data[0]), self.frame.*.nb_samples);
            if (n < 0) return averr("swr_convert", n);
            const pts = if (self.frame.*.pts == c.AV_NOPTS_VALUE) self.frame.*.best_effort_timestamp else self.frame.*.pts;
            return .{
                .samples = self.buf.items[0 .. @as(usize, @intCast(n)) * self.out.channels],
                .frames = @intCast(n),
                .pts_ns = c.av_rescale_q(pts, self.time_base, .{ .num = 1, .den = 1_000_000_000 }),
            };
        }
        if (r == c.AVERROR_EOF) return null;
        if (r != c.AVERROR(c.EAGAIN)) return averr("avcodec_receive_frame", r);
        try self.feed();
    }
}

fn feed(self: *AudioDecoder) !void {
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

test "decode the AAC track to 48 kHz stereo f32" {
    const gpa = std.testing.allocator;
    const d = try open(gpa, @import("test_media").av, .{});
    defer d.close();
    var frames: u64 = 0;
    var peak: f32 = 0;
    while (try d.next()) |ch| {
        frames += ch.frames;
        for (ch.samples) |s| peak = @max(peak, @abs(s));
    }
    // 2 s at 48 kHz (AAC priming/padding allows a little slack).
    try std.testing.expect(frames >= 95000 and frames <= 99000);
    try std.testing.expect(peak > 0.05); // the tone is there
}
