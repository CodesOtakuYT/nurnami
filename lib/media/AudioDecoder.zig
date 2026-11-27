//! Audio decode (FFmpeg, CPU — audio decode is cheap and has no GPU path) +
//! libswresample to interleaved f32 at the output's rate/channels. Input is
//! packets from `container.Demux` like video.
const AudioDecoder = @This();
const std = @import("std");
const c = @import("c");
const Demux = @import("container").Demux;
const averr = @import("Device.zig").averr;

pub const Output = struct { rate: u32 = 48000, channels: u32 = 2 };

pub const Chunk = struct {
    /// Interleaved f32, `frames * channels` samples. Valid until the next `next`.
    samples: []const f32,
    frames: u32,
    /// Presentation time of the first frame, ns from stream start.
    pts_ns: i64,
};

/// What the resampler was configured for (decoded frames may change it mid-stream).
/// (The layout's own fields, not the struct: a custom layout's map belongs to its frame.)
const Input = struct {
    format: c_int,
    rate: c_int,
    order: c_uint,
    channels: c_int,
    mask: u64,

    fn of(format: c_int, rate: c_int, layout: *const c.AVChannelLayout) Input {
        return .{ .format = format, .rate = rate, .order = @intCast(layout.order), .channels = layout.nb_channels, .mask = if (layout.order == c.AV_CHANNEL_ORDER_NATIVE) layout.u.mask else 0 };
    }
};

gpa: std.mem.Allocator,
/// Packets come from here (CPU, container lib); we decode one stream of them.
demux: *Demux,
stream: c_int,
codec: *c.AVCodecContext,
swr: *c.SwrContext,
input: Input,
packet: *c.AVPacket,
frame: *c.AVFrame,
out: Output,
buf: std.ArrayList(f32) = .empty,
eof_sent: bool = false,
/// The resampler's buffered tail was emitted (end of stream reached).
drained: bool = false,
/// ns just after the last chunk handed out (where the resampler's tail starts).
end_ns: i64 = 0,

/// `track`: the container stream index to decode (null = the container's best
/// audio stream).
pub fn open(gpa: std.mem.Allocator, path: []const u8, out: Output, track: ?u32) !*AudioDecoder {
    const self = try gpa.create(AudioDecoder);
    errdefer gpa.destroy(self);
    const demux = try Demux.open(gpa, path);
    errdefer demux.close();
    const fmt = demux.fmt;
    var r: c_int = 0;
    // No audio track is a normal case for callers (video-only files), not a failure.
    const stream: c_int = @intCast(track orelse demux.best(.audio) orelse return error.NoAudioStream);
    if (demux.stream(@intCast(stream)).kind != .audio) return error.NotAudio;
    demux.only(@intCast(stream));
    const st = fmt.*.streams[@intCast(stream)];
    const dec = c.avcodec_find_decoder(st.*.codecpar.*.codec_id) orelse return error.NoDecoder;
    var codec: [*c]c.AVCodecContext = c.avcodec_alloc_context3(dec) orelse return error.OutOfMemory;
    errdefer c.avcodec_free_context(&codec);
    r = c.avcodec_parameters_to_context(codec, st.*.codecpar);
    if (r < 0) return averr("avcodec_parameters_to_context", r);
    codec.*.pkt_timebase = st.*.time_base;
    r = c.avcodec_open2(codec, dec, null);
    if (r < 0) return averr("avcodec_open2", r);

    var swr: ?*c.SwrContext = try resampler(out, codec.*.sample_fmt, codec.*.sample_rate, &codec.*.ch_layout);
    errdefer c.swr_free(&swr);
    var packet: [*c]c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    errdefer c.av_packet_free(&packet);
    const frame = c.av_frame_alloc() orelse return error.OutOfMemory;

    self.* = .{
        .gpa = gpa,
        .demux = demux,
        .stream = stream,
        .codec = codec,
        .swr = swr.?,
        .input = .of(codec.*.sample_fmt, codec.*.sample_rate, &codec.*.ch_layout),
        .packet = packet,
        .frame = frame,
        .out = out,
    };
    return self;
}

/// A resampler from the given input to interleaved f32 at `out`.
fn resampler(out: Output, format: c_int, rate: c_int, layout: *const c.AVChannelLayout) !*c.SwrContext {
    var out_layout: c.AVChannelLayout = undefined;
    c.av_channel_layout_default(&out_layout, @intCast(out.channels));
    var swr: ?*c.SwrContext = null;
    var r = c.swr_alloc_set_opts2(&swr, &out_layout, @import("formats").f32_interleaved.av, @intCast(out.rate), layout, format, rate, 0, null);
    if (r < 0) return averr("swr_alloc_set_opts2", r);
    errdefer c.swr_free(&swr);
    r = c.swr_init(swr);
    if (r < 0) return averr("swr_init", r);
    return swr.?;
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
    self.demux.close();
    self.gpa.destroy(self);
}

/// Container duration in ns (0 if unknown).
pub fn durationNs(self: *const AudioDecoder) i64 {
    return self.demux.durationNs();
}

/// Seek so the next frames start at the keyframe at or before `ns` (stream time,
/// ns from stream start); callers drop frames before `ns` for an exact position.
pub fn seek(self: *AudioDecoder, ns: i64) !void {
    try self.demux.seek(@intCast(self.stream), ns);
    c.avcodec_flush_buffers(self.codec);
    self.eof_sent = false;
    self.drained = false;
    // Drop samples the resampler holds from before the seek.
    c.swr_close(self.swr);
    const r = c.swr_init(self.swr);
    if (r < 0) return averr("swr_init", r);
}

/// Next chunk of converted audio, or null at end of stream (after the
/// resampler's buffered tail).
pub fn next(self: *AudioDecoder) !?Chunk {
    while (true) {
        const r = c.avcodec_receive_frame(self.codec, self.frame);
        if (r == 0) {
            defer c.av_frame_unref(self.frame);
            const f = self.frame;
            const in: Input = .of(f.format, f.sample_rate, &f.ch_layout);
            if (!std.meta.eql(in, self.input)) {
                // Mid-stream layout/rate/format change: a resampler for the new input.
                const swr = try resampler(self.out, f.format, f.sample_rate, &f.ch_layout);
                var old: ?*c.SwrContext = self.swr;
                c.swr_free(&old);
                self.swr = swr;
                self.input = in;
            }
            const raw = if (self.frame.*.pts == c.AV_NOPTS_VALUE) self.frame.*.best_effort_timestamp else self.frame.*.pts;
            // The first output sample is the oldest one the resampler still holds.
            const delay_ns = c.swr_get_delay(self.swr, std.time.ns_per_s);
            const pts_ns = self.demux.toNs(@intCast(self.stream), raw) - delay_ns;
            return try self.convert(@ptrCast(&self.frame.*.extended_data[0]), self.frame.*.nb_samples, pts_ns);
        }
        if (r == c.AVERROR_EOF) {
            if (self.drained) return null;
            self.drained = true;
            // The resampler's tail (rate conversion keeps a filter's worth).
            const tail = try self.convert(null, 0, self.end_ns);
            return if (tail.frames > 0) tail else null;
        }
        if (r != c.AVERROR(c.EAGAIN)) return averr("avcodec_receive_frame", r);
        try self.feed();
    }
}

/// Resample `in` (null: flush) into `buf`.
fn convert(self: *AudioDecoder, in: [*c]const [*c]const u8, n_in: c_int, pts_ns: i64) !Chunk {
    const max_out = c.swr_get_out_samples(self.swr, n_in);
    if (max_out < 0) return averr("swr_get_out_samples", max_out);
    try self.buf.resize(self.gpa, @as(usize, @intCast(max_out)) * self.out.channels);
    var out_ptr: [*c]u8 = @ptrCast(self.buf.items.ptr);
    const n = c.swr_convert(self.swr, &out_ptr, max_out, in, n_in);
    if (n < 0) return averr("swr_convert", n);
    self.end_ns = pts_ns + @divTrunc(@as(i64, n) * std.time.ns_per_s, self.out.rate);
    return .{
        .samples = self.buf.items[0 .. @as(usize, @intCast(n)) * self.out.channels],
        .frames = @intCast(n),
        .pts_ns = pts_ns,
    };
}

fn feed(self: *AudioDecoder) !void {
    while (true) {
        if (!try self.demux.read(self.packet)) {
            if (!self.eof_sent) {
                _ = c.avcodec_send_packet(self.codec, null);
                self.eof_sent = true;
            }
            return;
        }
        defer c.av_packet_unref(self.packet);
        if (self.packet.*.stream_index != self.stream) continue;
        const s = c.avcodec_send_packet(self.codec, self.packet);
        if (s < 0) return averr("avcodec_send_packet", s);
        return;
    }
}

test "decode the AAC track to 48 kHz stereo f32" {
    const gpa = std.testing.allocator;
    const d = try open(gpa, @import("test_media").av, .{}, null);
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

test "decode a chosen audio track (880 Hz second track)" {
    const gpa = std.testing.allocator;
    const tracks = @import("tracks.zig");
    var l = try tracks.list(gpa, @import("test_media").multi);
    defer l.deinit();
    var buf: [4]tracks.Track = undefined;
    const second = l.of(.audio, &buf)[1].index;
    const d = try open(gpa, @import("test_media").multi, .{}, second);
    defer d.close();
    // Count zero crossings over 1 s of the left channel: ~2×880.
    var crossings: u32 = 0;
    var prev: f32 = 0;
    var frames: u64 = 0;
    while (try d.next()) |ch| {
        var i: usize = 0;
        while (i < ch.samples.len and frames < 48000) : (i += 2) {
            const v = ch.samples[i];
            if ((prev < 0) != (v < 0)) crossings += 1;
            prev = v;
            frames += 1;
        }
        if (frames >= 48000) break;
    }
    try std.testing.expect(crossings > 1700 and crossings < 1820);
}
