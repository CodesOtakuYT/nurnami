//! A file's audio on the GPU: decoded once on its own thread (the decode is the
//! CPU's part: there's no GPU audio decoder) to 48 kHz stereo, uploaded as half
//! floats a second at a time, and kept there for further work (spectrograms,
//! stem separation, mixing) while the process-wide budget allows (`budget_bytes`;
//! past it, each chunk is processed and dropped — streaming).
//!
//! Peaks are computed on the GPU per chunk (wave_peaks.comp: the largest |sample|
//! of each 256-frame bucket) into a mapped buffer the timeline reads, through a
//! pyramid (each level the max of 4 below) so any zoom costs a few lookups.
const GpuAudio = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const AudioDecoder = @import("AudioDecoder.zig");

pub const rate = 48000;
pub const bucket_frames = 256;
/// Frames per upload / peak pass (a whole number of buckets, ~1 s).
const chunk_frames = 188 * bucket_frames;

/// Process-wide: bytes of audio kept on the GPU (all files). Past it, files stream.
pub var budget_bytes: u64 = 512 << 20;
var used_bytes: std.atomic.Value(u64) = .init(0);

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
path: []u8,
/// The whole file's frames (packed half2), if kept; else a chunk-sized scratch.
samples: gpu.Resources.BufferId,
kept: bool,
kept_bytes: u64 = 0,
/// Bucket peaks (mapped: the GPU writes, the timeline reads).
peaks: gpu.Resources.BufferId,
buckets: usize,
/// Frames decoded and peaks computed so far (`ready` buckets are final).
frames: std.atomic.Value(u64) = .init(0),
ready: std.atomic.Value(usize) = .init(0),
/// The pyramid above level 0 (built when done; before, level 0 is scanned).
levels: std.ArrayList([]f32) = .empty,
thread: std.Thread = undefined,
stop: std.atomic.Value(bool) = .init(false),
finished: std.atomic.Value(bool) = .init(false),
result: anyerror!void = {},

pub fn start(gpa: std.mem.Allocator, ctx: *const gpu.Context, path: []const u8, duration_ns: i64) !*GpuAudio {
    const a = try gpa.create(GpuAudio);
    errdefer gpa.destroy(a);
    const total: u64 = @intCast(@max(1, @divFloor(@as(i64, rate) * duration_ns, std.time.ns_per_s) + rate)); // a second of slack
    const buckets: usize = @intCast((total + bucket_frames - 1) / bucket_frames);
    // Keep it all if the budget has room.
    const bytes = total * 4;
    const kept = blk: {
        const prev = used_bytes.fetchAdd(bytes, .acq_rel);
        if (prev + bytes <= budget_bytes) break :blk true;
        _ = used_bytes.fetchSub(bytes, .acq_rel);
        break :blk false;
    };
    errdefer if (kept) {
        _ = used_bytes.fetchSub(bytes, .acq_rel);
    };
    const samples = try ctx.resources.createDeviceBuffer(ctx, "media: audio samples", if (kept) bytes else chunk_frames * 4);
    errdefer ctx.resources.destroy(ctx, .buffer, samples);
    const peaks = try ctx.resources.createBuffer(ctx, "media: audio peaks", buckets * 4);
    errdefer ctx.resources.destroy(ctx, .buffer, peaks);
    @memset(ctx.resources.get(.buffer, peaks).mapped[0 .. buckets * 4], 0);
    a.* = .{ .gpa = gpa, .ctx = ctx, .path = try gpa.dupe(u8, path), .samples = samples, .kept = kept, .kept_bytes = if (kept) bytes else 0, .peaks = peaks, .buckets = buckets };
    errdefer gpa.free(a.path);
    a.thread = try std.Thread.spawn(.{}, run, .{a});
    return a;
}

pub fn destroy(a: *GpuAudio) void {
    a.stop.store(true, .release);
    a.thread.join();
    a.ctx.resources.destroy(a.ctx, .buffer, a.samples);
    a.ctx.resources.destroy(a.ctx, .buffer, a.peaks);
    _ = used_bytes.fetchSub(a.kept_bytes, .acq_rel);
    for (a.levels.items) |l| a.gpa.free(l);
    a.levels.deinit(a.gpa);
    a.gpa.free(a.path);
    a.gpa.destroy(a);
}

pub fn done(a: *const GpuAudio) bool {
    return a.finished.load(.acquire);
}

/// The whole file's samples on the GPU (packed half2 per stereo frame at `rate`),
/// if kept (else null: it streamed). `framesDecoded` of them are valid.
pub fn sampleBuffer(a: *const GpuAudio) ?gpu.Resources.BufferId {
    return if (a.kept) a.samples else null;
}

pub fn framesDecoded(a: *const GpuAudio) u64 {
    return a.frames.load(.acquire);
}

fn level0(a: *const GpuAudio) []const f32 {
    const m = a.ctx.resources.get(.buffer, a.peaks).mapped;
    return @as([*]const f32, @ptrCast(@alignCast(m.ptr)))[0..a.buckets];
}

/// The largest |sample| over source time [t0, t1) (0 where not decoded yet).
pub fn peak(a: *const GpuAudio, t0: i64, t1: i64) f32 {
    const ready = a.ready.load(.acquire);
    const bns = @as(i64, bucket_frames) * std.time.ns_per_s;
    var lo: usize = @intCast(std.math.clamp(@divFloor(t0 * rate, bns), 0, @as(i64, @intCast(ready))));
    var hi: usize = @intCast(std.math.clamp(@divFloor(t1 * rate + bns - 1, bns), @as(i64, @intCast(lo)), @as(i64, @intCast(ready))));
    if (hi <= lo) return 0;
    // Coarser levels while the range spans many buckets (when the pyramid exists).
    var data = a.level0();
    if (a.done()) for (a.levels.items) |l| {
        if (hi - lo <= 16) break;
        lo /= 4;
        hi = @max(lo + 1, (hi + 3) / 4);
        data = l;
    };
    var m: f32 = 0;
    for (data[lo..@min(hi, data.len)]) |x| m = @max(m, x);
    return m;
}

fn run(a: *GpuAudio) void {
    a.result = a.work();
    a.finished.store(true, .release);
}

fn work(a: *GpuAudio) !void {
    const ctx = a.ctx;
    const dec = try AudioDecoder.open(a.gpa, a.path, .{ .rate = rate, .channels = 2 }, null);
    defer dec.close();
    var rec = try gpu.Recorder.init(ctx, a.gpa, ctx.main);
    defer rec.deinit(ctx);
    const shader = try gpu.Shader.create(ctx, spirv.@"wave_peaks.comp");
    defer gpu.Shader.destroy(ctx, shader);
    var pack: std.ArrayList(u32) = .empty;
    defer pack.deinit(a.gpa);
    var done_frames: u64 = 0; // uploaded and peaked
    while (true) {
        if (a.stop.load(.acquire)) return;
        const c = try dec.next();
        if (c) |ch| {
            var i: usize = 0;
            while (i + 1 < ch.samples.len) : (i += 2) {
                const l: f16 = @floatCast(ch.samples[i]);
                const r: f16 = @floatCast(ch.samples[i + 1]);
                try pack.append(a.gpa, @as(u32, @as(u16, @bitCast(l))) | (@as(u32, @as(u16, @bitCast(r))) << 16));
            }
        }
        // A chunk is full (or the file ended): upload, peak, read back.
        while (pack.items.len >= chunk_frames or (c == null and pack.items.len > 0)) {
            const n: u32 = @intCast(@min(pack.items.len, chunk_frames));
            const total_cap = a.buckets * bucket_frames;
            if (done_frames + n > total_cap) return; // longer than the container said: stop at the envelope's end
            const dst = ctx.resources.get(.buffer, a.samples);
            const at: u64 = if (a.kept) done_frames else 0;
            const cmd = try rec.begin(ctx);
            try rec.copyToBuffer(ctx, cmd, dst, at * 4, std.mem.sliceAsBytes(pack.items[0..n]), .{ .stage = .{ .compute_shader = true }, .access = .{ .shader_storage_read = true } });
            gpu.Shader.bindCompute(cmd, shader);
            gpu.Heap.push(cmd, &extern struct { frames: u64, peaks: u64, first: u32, count: u32, bucket0: u32 }{
                .frames = dst.address,
                .peaks = ctx.resources.get(.buffer, a.peaks).address,
                .first = @intCast(at),
                .count = n,
                .bucket0 = @intCast(done_frames / bucket_frames),
            });
            const nb = (n + bucket_frames - 1) / bucket_frames;
            cmd.dispatch((nb + 63) / 64, 1, 1);
            gpu.barrier(cmd, gpu.Scope.compute_write, .{ .stage = .{ .host = true }, .access = .{ .host_read = true } });
            try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
            done_frames += n;
            a.frames.store(done_frames, .release);
            a.ready.store(@intCast(done_frames / bucket_frames), .release);
            std.mem.copyForwards(u32, pack.items[0 .. pack.items.len - n], pack.items[n..]);
            pack.items.len -= n;
        }
        if (c == null) break;
    }
    a.ready.store(@intCast((done_frames + bucket_frames - 1) / bucket_frames), .release);
    // The pyramid: each level the max of 4 below, down to a handful.
    var below: []const f32 = a.level0()[0..a.ready.load(.acquire)];
    while (below.len > 4) {
        const up = try a.gpa.alloc(f32, (below.len + 3) / 4);
        for (up, 0..) |*u, j| {
            var m: f32 = 0;
            for (below[j * 4 .. @min(below.len, j * 4 + 4)]) |x| m = @max(m, x);
            u.* = m;
        }
        try a.levels.append(a.gpa, up);
        below = up;
    }
}

test "gpu audio: kept on the GPU, peaks from it, silence past the end" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    // 2 s of a 1 kHz sine (amplitude 1/8, upmixed to stereo: 1/8/√2 per channel),
    // envelope sized for 3 s.
    const a = try start(gpa, &single.ctx, @import("test_media").av, 3 * std.time.ns_per_s);
    defer a.destroy();
    while (!a.done()) std.atomic.spinLoopHint();
    try a.result;
    const ms = std.time.ns_per_ms;
    const loud = a.peak(500 * ms, 1500 * ms);
    const after = a.peak(2200 * ms, 2900 * ms);
    const whole = a.peak(0, 3000 * ms); // through the pyramid
    std.debug.print("gpu audio: {d} frames kept={} ; peak 0.5–1.5 s {d:.3}, after {d:.3}, whole {d:.3}, levels {d}\n", .{ a.framesDecoded(), a.kept, loud, after, whole, a.levels.items.len });
    try std.testing.expect(a.kept and a.sampleBuffer() != null);
    try std.testing.expectApproxEqAbs(@as(f64, 2 * rate), @as(f64, @floatFromInt(a.framesDecoded())), 2048);
    try std.testing.expectApproxEqAbs(@as(f32, 0.125 / std.math.sqrt2), loud, 0.005);
    try std.testing.expectEqual(@as(f32, 0), after);
    // The whole range, read through the pyramid: at least the steady peak (the
    // codec's onset transient overshoots a little).
    try std.testing.expect(whole >= loud and whole < 0.15);
}
