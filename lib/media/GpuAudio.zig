//! A file's audio on the GPU: decoded once on its own thread (the decode is the
//! CPU's part: there's no GPU audio decoder) to 48 kHz stereo, uploaded as half
//! floats a second at a time, and kept there for further work (spectrograms,
//! stem separation, mixing) while the process-wide budget allows (`budget_bytes`;
//! past it, each chunk is processed and dropped — streaming).
//!
//! Peaks are computed on the GPU per chunk (wave_peaks.comp: the largest |sample|
//! of each 256-frame bucket) into a GPU buffer, and waveforms are drawn from them
//! on the GPU (`recordDraw`, wave_draw.comp) — nothing comes back to the CPU.
const GpuAudio = @This();
const std = @import("std");
const sys = @import("sys");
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
/// Bucket peaks (GPU only: written per chunk, read by the waveform draw).
peaks: gpu.Resources.BufferId,
buckets: usize,
/// Frames decoded and peaks computed so far (`ready` buckets are final).
frames: std.atomic.Value(u64) = .init(0),
ready: std.atomic.Value(usize) = .init(0),
thread: sys.thread.Thread = undefined,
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
    const peaks = try ctx.resources.createDeviceBuffer(ctx, "media: audio peaks", buckets * 4);
    errdefer ctx.resources.destroy(ctx, .buffer, peaks);
    a.* = .{ .gpa = gpa, .ctx = ctx, .path = try gpa.dupe(u8, path), .samples = samples, .kept = kept, .kept_bytes = if (kept) bytes else 0, .peaks = peaks, .buckets = buckets };
    errdefer gpa.free(a.path);
    a.thread = try sys.thread.spawn("gpu audio", run, .{a});
    return a;
}

pub fn destroy(a: *GpuAudio) void {
    a.stop.store(true, .release);
    a.thread.join();
    a.ctx.resources.destroy(a.ctx, .buffer, a.samples);
    a.ctx.resources.destroy(a.ctx, .buffer, a.peaks);
    _ = used_bytes.fetchSub(a.kept_bytes, .acq_rel);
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

/// The waveform shader `recordDraw` takes (one per user; destroy with
/// gpu.Shader.destroy).
pub fn createDrawShader(ctx: *const gpu.Context) !gpu.Shader.Ref {
    return gpu.Shader.create(ctx, spirv.@"wave_draw.comp");
}

/// Bucket index of source time `t`, fractional.
pub fn bucketAt(t: i64) f32 {
    return @floatCast(@as(f64, @floatFromInt(t)) * rate / (@as(f64, bucket_frames) * std.time.ns_per_s));
}

/// Draw the waveform of source time [t0, t1) into the storage image `dst` of
/// `size` (premultiplied `color` within each column's peak of the middle,
/// transparent elsewhere). Records into `cmd` (the heap bound); buckets not
/// computed yet draw as silence.
pub fn recordDraw(a: *const GpuAudio, cmd: gpu.vk.CommandBufferProxy, shader: gpu.Shader.Ref, t0: i64, t1: i64, dst: gpu.Heap.Index, size: [2]u32, color: [4]f32) void {
    gpu.Shader.bindCompute(cmd, shader);
    gpu.Heap.push(cmd, &extern struct { peaks: u64, size: [2]u32, dst: u32, ready: u32, b0: f32, b1: f32, color: [4]f32 }{
        .peaks = a.ctx.resources.get(.buffer, a.peaks).address,
        .size = size,
        .dst = dst.slot(),
        .ready = @intCast(a.ready.load(.acquire)),
        .b0 = bucketAt(t0),
        .b1 = bucketAt(t1),
        .color = color,
    });
    cmd.dispatch((size[0] + 15) / 16, (size[1] + 7) / 8, 1);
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
            // The peaks are read by later waveform draws (other submissions, ordered
            // by the wait below).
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
}

test "gpu audio: kept on the GPU; a waveform drawn there — loud where it plays, empty after" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    // 2 s of a 1 kHz sine (amplitude 1/8, upmixed to stereo: 1/8/√2 per channel),
    // envelope sized for 3 s.
    const a = try start(gpa, ctx, @import("test_media").av, 3 * std.time.ns_per_s);
    defer a.destroy();
    while (!a.done()) std.atomic.spinLoopHint();
    try a.result;
    try std.testing.expect(a.kept and a.sampleBuffer() != null);
    try std.testing.expectApproxEqAbs(@as(f64, 2 * rate), @as(f64, @floatFromInt(a.framesDecoded())), 2048);
    // 0–3 s across 60×40 px: columns 0–39 hold the sine, 40+ nothing.
    const W = 60;
    const H = 40;
    const id = try ctx.resources.createImage(ctx, "test: waveform", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, id);
    const img = ctx.resources.get(.image, id);
    const st = try heap.image(ctx, .storage, img.handle, img.format);
    defer heap.release(st);
    const shader = try gpu.Shader.create(ctx, spirv.@"wave_draw.comp");
    defer gpu.Shader.destroy(ctx, shader);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    const cmd = try rec.begin(ctx);
    img.initBarrier(cmd, gpu.Scope.compute_write);
    heap.bind(cmd);
    a.recordDraw(cmd, shader, 0, 3 * std.time.ns_per_s, st, .{ W, H }, .{ 1, 1, 1, 1 });
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    var px: [W * H][4]u8 = undefined;
    try img.readback(ctx, std.mem.sliceAsBytes(&px));
    // Lit rows per column: sqrt(0.088) ≈ 0.30 of the half height each way → ~12 rows.
    const lit = struct {
        fn f(p: []const [4]u8, x: usize) usize {
            var n: usize = 0;
            for (0..H) |y| n += @intFromBool(p[y * W + x][3] > 0);
            return n;
        }
    }.f;
    std.debug.print("waveform drawn on the GPU: column 20 lit {d} rows, column 50 {d}\n", .{ lit(&px, 20), lit(&px, 50) });
    try std.testing.expect(lit(&px, 20) >= 10 and lit(&px, 20) <= 14);
    try std.testing.expectEqual(@as(usize, 0), lit(&px, 50));
}
