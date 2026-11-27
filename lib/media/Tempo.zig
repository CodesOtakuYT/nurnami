//! Playback speed for audio without changing pitch: FFmpeg's `atempo` (WSOLA)
//! filter over interleaved f32. Input and output carry media time in ns; the output
//! pts says which media time each produced frame came from, so a clock built on it
//! stays exact at any speed.
//!
//! atempo takes factors in [0.5, 100] per instance; slower speeds chain two.
//!
//! Two modes: `fixed` (one speed for the Tempo's life: the fewest stages, best
//! quality) and `live` (`setSpeed` while running, no restart: four stages sharing
//! the factor, so any speed in [1/16, 16] keeps each stage within [0.5, 2]).
const Tempo = @This();
const std = @import("std");
const c = @import("c");
const averr = @import("Device.zig").averr;
const AudioDecoder = @import("AudioDecoder.zig");

pub const min_speed = 0.25;
pub const max_speed = 4.0;
/// Range of a live Tempo.
pub const live_min = 1.0 / 16.0;
pub const live_max = 16.0;
const live_stages = 4;

pub const Mode = enum { fixed, live };

const ns_base: c.AVRational = .{ .num = 1, .den = 1_000_000_000 };

gpa: std.mem.Allocator,
graph: *c.AVFilterGraph,
src: *c.AVFilterContext,
sink: *c.AVFilterContext,
in: *c.AVFrame,
out: *c.AVFrame,
rate: u32,
channels: u32,
speed: f32,
buf: std.ArrayList(f32) = .empty,
mode: Mode,
stages: u32 = 0,
/// atempo stamps output on the *output* timeline (from the first input's pts).
/// Media time of output pts `t` = origin_media + (t − origin_out) × speed; a live
/// speed change re-anchors at the end of what was already pulled.
origin_media: ?i64 = null,
origin_out: i64 = 0,
/// Output pts just past the last pulled chunk.
next_out: i64 = 0,

pub fn init(gpa: std.mem.Allocator, rate: u32, channels: u32, speed: f32, mode: Mode) !*Tempo {
    switch (mode) {
        .fixed => std.debug.assert(speed >= min_speed and speed <= max_speed),
        .live => std.debug.assert(speed >= live_min and speed <= live_max),
    }
    const self = try gpa.create(Tempo);
    errdefer gpa.destroy(self);
    const graph = c.avfilter_graph_alloc() orelse return error.OutOfMemory;
    errdefer {
        var g: ?*c.AVFilterGraph = graph;
        c.avfilter_graph_free(&g);
    }
    var layout: c.AVChannelLayout = undefined;
    c.av_channel_layout_default(&layout, @intCast(channels));
    var layout_name: [64]u8 = undefined;
    _ = c.av_channel_layout_describe(&layout, &layout_name, layout_name.len);
    var args: [160]u8 = undefined;
    const a = try std.fmt.bufPrintSentinel(&args, "time_base=1/1000000000:sample_rate={d}:sample_fmt=flt:channel_layout={s}", .{ rate, std.mem.sliceTo(&layout_name, 0) }, 0);
    var src: ?*c.AVFilterContext = null;
    var r = c.avfilter_graph_create_filter(&src, c.avfilter_get_by_name("abuffer"), "in", a.ptr, null, graph);
    if (r < 0) return averr("abuffer", r);
    var sink: ?*c.AVFilterContext = null;
    r = c.avfilter_graph_create_filter(&sink, c.avfilter_get_by_name("abuffersink"), "out", null, null, graph);
    if (r < 0) return averr("abuffersink", r);
    // Chain atempo stages so each factor is within [0.5, 2] (best quality range).
    var prev = src.?;
    var left: f64 = speed;
    var i: u32 = 0;
    while (true) : (i += 1) {
        const f = if (mode == .live) std.math.pow(f64, speed, 1.0 / @as(f64, live_stages)) else std.math.clamp(left, 0.5, 2.0);
        var fa: [32]u8 = undefined;
        var name: [16]u8 = undefined;
        var st: ?*c.AVFilterContext = null;
        r = c.avfilter_graph_create_filter(&st, c.avfilter_get_by_name("atempo"), (try std.fmt.bufPrintSentinel(&name, "t{d}", .{i}, 0)).ptr, (try std.fmt.bufPrintSentinel(&fa, "tempo={d}", .{f}, 0)).ptr, null, graph);
        if (r < 0) return averr("atempo", r);
        r = c.avfilter_link(prev, 0, st, 0);
        if (r < 0) return averr("avfilter_link", r);
        prev = st.?;
        left /= f;
        if (mode == .live and i + 1 == live_stages) break;
        if (mode == .fixed and @abs(left - 1.0) < 1e-6) break;
    }
    r = c.avfilter_link(prev, 0, sink, 0);
    if (r < 0) return averr("avfilter_link", r);
    r = c.avfilter_graph_config(graph, null);
    if (r < 0) return averr("avfilter_graph_config", r);
    self.* = .{
        .gpa = gpa,
        .graph = graph,
        .src = src.?,
        .sink = sink.?,
        .in = c.av_frame_alloc() orelse return error.OutOfMemory,
        .out = c.av_frame_alloc() orelse return error.OutOfMemory,
        .rate = rate,
        .channels = channels,
        .speed = speed,
        .mode = mode,
        .stages = i + 1,
    };
    return self;
}

pub fn deinit(self: *Tempo) void {
    var f: [*c]c.AVFrame = self.in;
    c.av_frame_free(&f);
    f = self.out;
    c.av_frame_free(&f);
    var g: ?*c.AVFilterGraph = self.graph;
    c.avfilter_graph_free(&g);
    self.buf.deinit(self.gpa);
    self.gpa.destroy(self);
}

/// Feed decoded audio (media time `pts_ns` at its first frame).
pub fn push(self: *Tempo, samples: []const f32, pts_ns: i64) !void {
    const frames: c_int = @intCast(samples.len / self.channels);
    const f = self.in;
    f.*.format = c.AV_SAMPLE_FMT_FLT;
    f.*.sample_rate = @intCast(self.rate);
    c.av_channel_layout_default(&f.*.ch_layout, @intCast(self.channels));
    f.*.nb_samples = frames;
    f.*.pts = pts_ns;
    if (self.origin_media == null) {
        self.origin_media = pts_ns;
        self.origin_out = pts_ns;
        self.next_out = pts_ns;
    }
    var r = c.av_frame_get_buffer(f, 0);
    if (r < 0) return averr("av_frame_get_buffer", r);
    defer c.av_frame_unref(f);
    @memcpy(@as([*]f32, @ptrCast(@alignCast(f.*.data[0])))[0..samples.len], samples);
    r = c.av_buffersrc_add_frame_flags(self.src, f, 0);
    if (r < 0) return averr("av_buffersrc_add_frame", r);
}

/// End of input: what the filter still holds comes out of `pull`.
pub fn flush(self: *Tempo) !void {
    const r = c.av_buffersrc_add_frame_flags(self.src, null, 0);
    if (r < 0) return averr("av_buffersrc_add_frame(eof)", r);
}

/// Stretched audio ready so far (null when the filter needs more input). Each
/// output frame of the chunk covers `speed / rate` seconds of media time.
pub fn pull(self: *Tempo) !?AudioDecoder.Chunk {
    const r = c.av_buffersink_get_frame(self.sink, self.out);
    if (r == c.AVERROR(c.EAGAIN) or r == c.AVERROR_EOF) return null;
    if (r < 0) return averr("av_buffersink_get_frame", r);
    defer c.av_frame_unref(self.out);
    const n: usize = @intCast(self.out.*.nb_samples);
    try self.buf.resize(self.gpa, n * self.channels);
    @memcpy(self.buf.items, @as([*]const f32, @ptrCast(@alignCast(self.out.*.data[0])))[0 .. n * self.channels]);
    const media = self.mediaOf(self.out.*.pts);
    self.next_out = self.out.*.pts + @as(i64, @intCast(n * std.time.ns_per_s / self.rate));
    return .{ .samples = self.buf.items, .frames = @intCast(n), .pts_ns = media };
}

fn mediaOf(self: *const Tempo, out_pts: i64) i64 {
    return self.origin_media.? + @as(i64, @intFromFloat(@as(f64, @floatFromInt(out_pts - self.origin_out)) * self.speed));
}

/// Live mode: change speed without restarting. Audio already inside the filter
/// comes out at a mix of the two speeds (a few ms); media time stays continuous.
pub fn setSpeed(self: *Tempo, speed: f32) !void {
    std.debug.assert(self.mode == .live);
    const s = std.math.clamp(speed, live_min, live_max);
    if (self.origin_media != null) {
        self.origin_media = self.mediaOf(self.next_out);
        self.origin_out = self.next_out;
    }
    self.speed = s;
    var arg: [32]u8 = undefined;
    const a = try std.fmt.bufPrintSentinel(&arg, "{d}", .{std.math.pow(f64, s, 1.0 / @as(f64, live_stages))}, 0);
    for (0..self.stages) |i| {
        var name: [16]u8 = undefined;
        const n = try std.fmt.bufPrintSentinel(&name, "t{d}", .{i}, 0);
        const r = c.avfilter_graph_send_command(self.graph, n.ptr, "tempo", a.ptr, null, 0, 0);
        if (r < 0) return averr("atempo tempo command", r);
    }
}

test "atempo 2x halves the frames and keeps media time" {
    const gpa = std.testing.allocator;
    const t = try init(gpa, 48000, 2, 2.0, .fixed);
    defer t.deinit();
    var tone: [48000 * 2]f32 = undefined;
    for (0..48000) |i| {
        const v: f32 = @floatCast(@sin(@as(f64, @floatFromInt(i)) * 2 * std.math.pi * 440 / 48000) * 0.5);
        tone[i * 2] = v;
        tone[i * 2 + 1] = v;
    }
    var out_frames: usize = 0;
    var first_pts: ?i64 = null;
    var last: ?struct { pts: i64, frames: u32 } = null;
    for (0..4) |k| { // 4 s of input, pushed in 1 s chunks
        try t.push(&tone, @intCast(k * std.time.ns_per_s));
        while (try t.pull()) |ch| {
            if (first_pts == null) first_pts = ch.pts_ns;
            // Media time advances `speed` × the output duration between chunks.
            if (last) |l| try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(l.pts)) + @as(f64, @floatFromInt(l.frames)) * 2e9 / 48000, @as(f64, @floatFromInt(ch.pts_ns)), 1e5);
            last = .{ .pts = ch.pts_ns, .frames = ch.frames };
            out_frames += ch.frames;
        }
    }
    try t.flush();
    while (try t.pull()) |ch| out_frames += ch.frames;
    try std.testing.expectEqual(@as(?i64, 0), first_pts);
    // 2 s of output for 4 s of input, within one filter window.
    try std.testing.expect(out_frames > 48000 * 2 - 2400 and out_frames <= 48000 * 2 + 2400);
}

test "live speed change: no restart, media time continuous" {
    const gpa = std.testing.allocator;
    const t = try init(gpa, 48000, 2, 1.0, .live);
    defer t.deinit();
    var tone: [4800 * 2]f32 = @splat(0.1);
    var media_end: i64 = 0;
    var out_frames: usize = 0;
    // 2 s at 1x, then 4 s of input at 4x (≈1 s of output).
    for (0..60) |k| {
        if (k == 20) try t.setSpeed(4);
        try t.push(&tone, @intCast(k * 100 * std.time.ns_per_ms));
        while (try t.pull()) |ch| {
            if (media_end != 0) try std.testing.expect(@abs(ch.pts_ns - media_end) < 5 * std.time.ns_per_ms); // continuous
            media_end = ch.pts_ns + @as(i64, @intFromFloat(@as(f64, @floatFromInt(ch.frames)) * 1e9 / 48000.0 * t.speed));
            out_frames += ch.frames;
        }
    }
    try t.flush();
    while (try t.pull()) |ch| out_frames += ch.frames;
    // 2 s + 1 s of output, within a filter window.
    try std.testing.expect(out_frames > 48000 * 3 - 9600 and out_frames < 48000 * 3 + 9600);
}
