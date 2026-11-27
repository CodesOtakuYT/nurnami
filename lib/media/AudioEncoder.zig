//! Audio encode (FFmpeg, CPU — there are no GPU audio codecs): interleaved f32 in,
//! converted to the codec's sample format (libswresample), buffered into whole
//! codec frames (AVAudioFifo), packets out. Pts are in samples (time base 1/rate).
const AudioEncoder = @This();
const std = @import("std");
const c = @import("c");
const averr = @import("container").averr;
const Output = @import("Output.zig");

pub const Codec = enum { aac, opus };

pub const Options = struct {
    codec: Codec = .aac,
    rate: u32 = 48000,
    channels: u32 = 2,
    bitrate: u32 = 192_000,
    /// Output container wants codec headers out of band (MP4, MKV).
    global_header: bool = true,
};

codec: *c.AVCodecContext,
out: Output,
swr: *c.SwrContext,
fifo: *c.AVAudioFifo,
frame: *c.AVFrame,
params: *c.AVCodecParameters,
/// Pts (samples) of the next sample entering the fifo's head... of the fifo front.
next_pts: ?i64 = null,
channels: u32,

pub fn open(o: Options) !*AudioEncoder {
    const enc = c.avcodec_find_encoder_by_name(switch (o.codec) {
        .aac => "aac",
        .opus => "libopus",
    }) orelse return error.Unsupported;
    var codec: [*c]c.AVCodecContext = c.avcodec_alloc_context3(enc);
    errdefer c.avcodec_free_context(&codec);
    codec.*.sample_rate = @intCast(o.rate);
    codec.*.bit_rate = o.bitrate;
    codec.*.time_base = .{ .num = 1, .den = @intCast(o.rate) };
    c.av_channel_layout_default(&codec.*.ch_layout, @intCast(o.channels));
    codec.*.sample_fmt = c.AV_SAMPLE_FMT_FLTP; // native for aac and libopus
    if (o.global_header) codec.*.flags |= c.AV_CODEC_FLAG_GLOBAL_HEADER;
    var r = c.avcodec_open2(codec, enc, null);
    if (r < 0) return averr("avcodec_open2 (audio)", r);

    var swr: ?*c.SwrContext = null;
    r = c.swr_alloc_set_opts2(&swr, &codec.*.ch_layout, codec.*.sample_fmt, codec.*.sample_rate, &codec.*.ch_layout, @import("formats").f32_interleaved.av, codec.*.sample_rate, 0, null);
    if (r < 0) return averr("swr_alloc_set_opts2", r);
    errdefer c.swr_free(&swr);
    r = c.swr_init(swr);
    if (r < 0) return averr("swr_init", r);
    const fifo = c.av_audio_fifo_alloc(codec.*.sample_fmt, @intCast(o.channels), @max(codec.*.frame_size, 1024) * 4) orelse return error.OutOfMemory;
    errdefer c.av_audio_fifo_free(fifo);
    var frame: [*c]c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    errdefer c.av_frame_free(&frame);
    var params: [*c]c.AVCodecParameters = c.avcodec_parameters_alloc() orelse return error.OutOfMemory;
    errdefer c.avcodec_parameters_free(&params);
    r = c.avcodec_parameters_from_context(params, codec);
    if (r < 0) return averr("avcodec_parameters_from_context", r);

    const self = try std.heap.c_allocator.create(AudioEncoder);
    self.* = .{
        .codec = codec,
        .out = .{ .codec = codec },
        .swr = swr.?,
        .fifo = fifo,
        .frame = frame,
        .params = params,
        .channels = o.channels,
    };
    return self;
}

pub fn close(self: *AudioEncoder) void {
    self.out.deinit();
    var p: [*c]c.AVCodecParameters = self.params;
    c.avcodec_parameters_free(&p);
    var f: [*c]c.AVFrame = self.frame;
    c.av_frame_free(&f);
    c.av_audio_fifo_free(self.fifo);
    var s: ?*c.SwrContext = self.swr;
    c.swr_free(&s);
    var codec: [*c]c.AVCodecContext = self.codec;
    c.avcodec_free_context(&codec);
    std.heap.c_allocator.destroy(self);
}

pub fn timeBase(self: *const AudioEncoder) c.AVRational {
    return self.codec.time_base;
}

/// Queue interleaved f32 `samples` whose first sample is at `pts` (samples). Whole
/// codec frames go to the encoder; packets come out of `receive`. The output
/// stays on the input's timeline: a gap is filled with silence, an overlap is
/// dropped (a couple of samples of rounding either way count as continuous).
pub fn encode(self: *AudioEncoder, samples_in: []const f32, pts: i64) !void {
    var samples = samples_in;
    if (samples.len / self.channels == 0) return;
    if (self.next_pts) |np| {
        const expected = np + c.av_audio_fifo_size(self.fifo);
        const off = pts - expected;
        if (off > 2) {
            const zeros: [1024 * 8]f32 = @splat(0);
            var left: usize = @intCast(off);
            while (left > 0) {
                const k = @min(left, zeros.len / self.channels);
                try self.queue(zeros[0 .. k * self.channels]);
                left -= k;
            }
        } else if (off < -2) {
            const drop = @min(@as(usize, @intCast(-off)) * self.channels, samples.len);
            samples = samples[drop - drop % self.channels ..];
            if (samples.len == 0) return;
        }
    } else self.next_pts = pts;
    try self.queue(samples);
    try self.drainFifo(false);
}

/// Interleaved f32 into the planar fifo.
fn queue(self: *AudioEncoder, samples: []const f32) !void {
    const n: c_int = @intCast(samples.len / self.channels);
    // Convert into planar scratch, then into the fifo.
    var planes: [8][*c]u8 = undefined;
    var scratch: [8][4096]f32 = undefined;
    var done: c_int = 0;
    while (done < n) {
        const chunk = @min(n - done, 4096);
        for (0..self.channels) |ch| planes[ch] = @ptrCast(&scratch[ch]);
        var in: [*c]const u8 = @ptrCast(samples[@as(usize, @intCast(done)) * self.channels ..].ptr);
        const got = c.swr_convert(self.swr, @ptrCast(&planes), chunk, @ptrCast(&in), chunk);
        if (got < 0) return averr("swr_convert", got);
        if (c.av_audio_fifo_write(self.fifo, @ptrCast(&planes), got) < got) return error.OutOfMemory;
        done += chunk;
    }
}

fn drainFifo(self: *AudioEncoder, final: bool) !void {
    const fs = self.codec.frame_size;
    while (c.av_audio_fifo_size(self.fifo) >= fs or (final and c.av_audio_fifo_size(self.fifo) > 0)) {
        const n = @min(fs, c.av_audio_fifo_size(self.fifo));
        c.av_frame_unref(self.frame);
        self.frame.nb_samples = n;
        self.frame.format = self.codec.sample_fmt;
        self.frame.sample_rate = self.codec.sample_rate;
        _ = c.av_channel_layout_copy(&self.frame.ch_layout, &self.codec.ch_layout);
        const r = c.av_frame_get_buffer(self.frame, 0);
        if (r < 0) return averr("av_frame_get_buffer (audio)", r);
        _ = c.av_audio_fifo_read(self.fifo, @ptrCast(&self.frame.data), n);
        self.frame.pts = self.next_pts.?;
        self.next_pts.? += n;
        try self.out.send(self.frame);
    }
}

/// No more samples: encode what's buffered and drain.
pub fn flush(self: *AudioEncoder) !void {
    if (self.next_pts != null) try self.drainFifo(true);
    try self.out.send(null);
}

pub fn receive(self: *AudioEncoder, pkt: *c.AVPacket) !bool {
    return self.out.receive(pkt);
}

test "encodes a second of tone into AAC packets that cover it" {
    const enc = try open(.{});
    defer enc.close();
    var tone: [48000 * 2]f32 = undefined;
    for (0..48000) |i| {
        const v: f32 = 0.2 * @sin(@as(f32, @floatFromInt(i)) * 2 * std.math.pi * 440 / 48000);
        tone[i * 2] = v;
        tone[i * 2 + 1] = v;
    }
    try enc.encode(&tone, 0);
    try enc.flush();
    const pkt: *c.AVPacket = c.av_packet_alloc().?;
    defer {
        var p: [*c]c.AVPacket = pkt;
        c.av_packet_free(&p);
    }
    var n: usize = 0;
    var last: i64 = std.math.minInt(i64); // AAC starts at a negative pts (priming)
    while (try enc.receive(pkt)) {
        try std.testing.expect(pkt.pts > last);
        last = pkt.pts;
        n += 1;
    }
    try std.testing.expect(n >= 47); // 48000 / 1024 frames (+ priming)
}
