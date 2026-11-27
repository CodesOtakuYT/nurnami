//! A file's audio as a peak envelope, made on its own thread: decoded once (mono,
//! at a low rate — peaks don't need more), the largest |sample| of each
//! `bucket_ns` stretch kept. Timelines draw audio clips from it at any zoom
//! (`peak` takes the largest over a range).
//!
//! The reduction runs on the CPU as the audio decodes there: moving every sample
//! to the GPU to take one maximum per bucket would cost more than it saves.
const Waveform = @This();
const std = @import("std");
const AudioDecoder = @import("AudioDecoder.zig");

pub const bucket_ns: i64 = 10 * std.time.ns_per_ms;
const rate = 8000;

gpa: std.mem.Allocator,
path: []u8,
/// Peaks (0..1), one per bucket; `ready` buckets are written (the thread
/// appends; readers look at [0, ready)).
peaks: []f32,
ready: std.atomic.Value(usize) = .init(0),
thread: std.Thread = undefined,
stop: std.atomic.Value(bool) = .init(false),
finished: std.atomic.Value(bool) = .init(false),
result: anyerror!void = {},

/// For a file of `duration_ns` (sizes the envelope).
pub fn start(gpa: std.mem.Allocator, path: []const u8, duration_ns: i64) !*Waveform {
    const w = try gpa.create(Waveform);
    errdefer gpa.destroy(w);
    const n: usize = @intCast(@max(1, @divFloor(duration_ns, bucket_ns) + 1));
    const peaks = try gpa.alloc(f32, n);
    errdefer gpa.free(peaks);
    @memset(peaks, 0);
    w.* = .{ .gpa = gpa, .path = try gpa.dupe(u8, path), .peaks = peaks };
    errdefer gpa.free(w.path);
    w.thread = try std.Thread.spawn(.{}, run, .{w});
    return w;
}

pub fn destroy(w: *Waveform) void {
    w.stop.store(true, .release);
    w.thread.join();
    w.gpa.free(w.peaks);
    w.gpa.free(w.path);
    w.gpa.destroy(w);
}

pub fn done(w: *const Waveform) bool {
    return w.finished.load(.acquire);
}

/// The largest peak over source time [t0, t1) (0 where not decoded yet).
pub fn peak(w: *const Waveform, t0: i64, t1: i64) f32 {
    const ready = w.ready.load(.acquire);
    const a: usize = @intCast(std.math.clamp(@divFloor(t0, bucket_ns), 0, @as(i64, @intCast(ready))));
    const b: usize = @intCast(std.math.clamp(@divFloor(t1 + bucket_ns - 1, bucket_ns), @as(i64, @intCast(a)), @as(i64, @intCast(ready))));
    var m: f32 = 0;
    for (w.peaks[a..b]) |x| m = @max(m, x);
    return m;
}

fn run(w: *Waveform) void {
    w.result = w.work();
    w.finished.store(true, .release);
}

fn work(w: *Waveform) !void {
    const dec = try AudioDecoder.open(w.gpa, w.path, .{ .rate = rate, .channels = 1 }, null);
    defer dec.close();
    const per: i64 = @divTrunc(rate * bucket_ns, std.time.ns_per_s);
    var b: usize = 0; // bucket being filled
    var in_b: i64 = 0;
    var m: f32 = 0;
    while (try dec.next()) |c| {
        if (w.stop.load(.acquire)) return;
        // Chunks start where the decoder says (a gap moves the bucket on).
        const at: usize = @intCast(@max(0, @divFloor(c.pts_ns, bucket_ns)));
        if (at > b and at < w.peaks.len) {
            w.peaks[b] = @max(w.peaks[b], m);
            b = at;
            in_b = 0;
            m = 0;
            w.ready.store(b, .release);
        }
        for (c.samples) |x| {
            m = @max(m, @abs(x));
            in_b += 1;
            if (in_b == per) {
                if (b < w.peaks.len) w.peaks[b] = @min(1, m);
                b += 1;
                in_b = 0;
                m = 0;
                if (b % 100 == 0) w.ready.store(@min(b, w.peaks.len), .release);
            }
        }
    }
    if (b < w.peaks.len) w.peaks[b] = @min(1, m);
    w.ready.store(w.peaks.len, .release);
}

test "waveform: a sine's envelope, silence past its end" {
    const gpa = std.testing.allocator;
    // 2 s of a 1 kHz sine (amplitude 1/8 in ffmpeg's sine source), envelope for 3 s.
    const w = try start(gpa, @import("test_media").av, 3 * std.time.ns_per_s);
    defer w.destroy();
    while (!w.done()) std.atomic.spinLoopHint();
    try w.result;
    const ms = std.time.ns_per_ms;
    const loud = w.peak(500 * ms, 1500 * ms);
    const after = w.peak(2200 * ms, 2900 * ms);
    std.debug.print("waveform: {d} buckets, peak 0.5–1.5 s {d:.3}, after the end {d:.3}\n", .{ w.peaks.len, loud, after });
    try std.testing.expectApproxEqAbs(@as(f32, 0.125), loud, 0.02);
    try std.testing.expectEqual(@as(f32, 0), after);
}
