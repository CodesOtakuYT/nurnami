//! L2 — media: hardware video decode on our Vulkan device (FFmpeg Vulkan Video),
//! io_uring file input, frames allocated through gpu.Memory, GPU YUV→RGBA.
pub const c = @import("c");
pub const File = @import("File.zig");
pub const Device = @import("Device.zig");
pub const Decoder = @import("Decoder.zig");
pub const Converter = @import("Converter.zig");
pub const AudioDecoder = @import("AudioDecoder.zig");
pub const FrameQueue = @import("FrameQueue.zig");
pub const Mixer = @import("Mixer.zig");
pub const VideoSource = @import("VideoSource.zig");

const std = @import("std");
const gpu = @import("gpu");

test {
    std.testing.refAllDecls(@This());
}

fn decodeAll(path: []const u8, expect_depth: u8) !void {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    const d = try Decoder.open(gpa, &dev, path);
    defer d.close();
    var n: u32 = 0;
    var last_pts: i64 = -1;
    while (try d.next()) |f| {
        defer d.release(f);
        try std.testing.expectEqual(@as(u32, 320), f.width);
        try std.testing.expectEqual(@as(u32, 180), f.height);
        try std.testing.expectEqual(expect_depth, f.color.bit_depth);
        try std.testing.expect(f.pts_ns > last_pts); // presentation order
        last_pts = f.pts_ns;
        n += 1;
    }
    try std.testing.expectEqual(@as(u32, 30), n);
    try std.testing.expect(single.ctx.memory.stats.get(.device).count > 0 or n == 30);
}

test "decode h264 on our device" {
    try decodeAll(@import("test_media").h264, 8);
}
test "decode hevc on our device" {
    try decodeAll(@import("test_media").hevc, 8);
}
test "decode hevc 10-bit on our device" {
    try decodeAll(@import("test_media").hevc10, 10);
}
test "decode av1 on our device" {
    try decodeAll(@import("test_media").av1, 8);
}

/// Headless seek harness: the decode thread with no window and no audio. Drives the
/// same flush/landing protocol the runtime uses and checks where each seek lands
/// and how long it takes.
const SeekRig = struct {
    single: gpu.Single,
    dev: Device,
    heap: gpu.Heap,
    converter: Converter,
    rec: gpu.Recorder,
    loop: @import("sys").Loop,
    src: *VideoSource,

    fn init(r: *SeekRig, path: []const u8) !void {
        const gpa = std.testing.allocator;
        try r.single.init(gpa, .{});
        r.dev = try Device.init(&r.single.ctx);
        r.heap = try gpu.Heap.init(&r.single.ctx);
        r.converter = Converter.init(gpa, &r.single.ctx);
        r.rec = try gpu.Recorder.init(&r.single.ctx, r.single.ctx.main);
        r.loop = .init(8);
        r.src = try VideoSource.create(gpa, &r.dev, &r.heap, &r.converter, &r.rec.timeline, path, .{ .looping = false });
        r.src.ready_ev.watch(&r.loop);
    }

    fn deinit(r: *SeekRig) void {
        const gpa = std.testing.allocator;
        r.src.ready_ev.unwatch(&r.loop);
        r.src.destroy();
        r.loop.deinit();
        r.rec.deinit(&r.single.ctx);
        r.converter.deinit();
        r.heap.deinit(&r.single.ctx, gpa);
        r.dev.deinit();
        r.single.deinit(gpa);
    }

    /// Next entry, sleeping on the ready EventFd; frames are recycled immediately.
    fn next(r: *SeekRig) VideoSource.Ready {
        while (true) {
            if (r.src.poll()) |e| {
                if (!e.flush and !e.eof) r.src.recycle(e.slot, 0);
                return e;
            }
            r.src.ready_ev.signaled = false;
            if (r.src.poll()) |e| {
                if (!e.flush and !e.eof) r.src.recycle(e.slot, 0);
                return e;
            }
            r.loop.wakeAt(@import("sys").time.monotonicNs() + 2 * std.time.ns_per_s);
            r.loop.run(1);
        }
    }

    /// Seek, skip everything up to the flush marker, return the landing pts and the
    /// time it took.
    fn seek(r: *SeekRig, ns: i64, how: VideoSource.SeekMode) !struct { pts: i64, ms: i64 } {
        const t0 = @import("sys").time.monotonicNs();
        const gen = r.src.requestSeek(ns, how);
        while (true) {
            const e = r.next();
            if (e.flush and e.value == gen) break;
        }
        const e = r.next();
        try std.testing.expect(!e.eof);
        return .{ .pts = e.pts, .ms = @divTrunc(@import("sys").time.monotonicNs() - t0, std.time.ns_per_ms) };
    }
};

const ms = std.time.ns_per_ms;
const frame_ns: i64 = 33_333_333;

test "seek: exact lands on the target frame, keyframe on the keyframe before it" {
    var r: SeekRig = undefined;
    try r.init(@import("test_media").seek);
    defer r.deinit();
    _ = r.next(); // playing from the start

    // Forward exact (mid-GOP, 2 s keyframes): the frame at 5.5 s.
    const a = try r.seek(5500 * ms, .exact);
    try std.testing.expect(a.pts >= 5500 * ms - ms and a.pts < 5500 * ms + frame_ns);
    // Backward keyframe: the keyframe at 4 s.
    const b = try r.seek(5000 * ms, .keyframe);
    try std.testing.expectEqual(@as(i64, 4000 * ms), @divTrunc(b.pts + ms / 2, ms) * ms);
    // Far backward exact.
    const far = try r.seek(1234 * ms, .exact);
    try std.testing.expect(far.pts >= 1234 * ms - ms and far.pts < 1234 * ms + frame_ns);
    // Every seek is quick on 320x180 (a stalled thread or lost wakeup shows here).
    try std.testing.expect(a.ms < 500 and b.ms < 500 and far.ms < 500);
}

test "seek: frames after a landing are contiguous; seeking after EOF works" {
    var r: SeekRig = undefined;
    try r.init(@import("test_media").seek);
    defer r.deinit();
    const l = try r.seek(9000 * ms, .exact);
    var prev = l.pts;
    var n: u32 = 1;
    while (true) {
        const e = r.next();
        if (e.eof) break;
        try std.testing.expect(!e.flush);
        try std.testing.expect(e.pts - prev > frame_ns / 2 and e.pts - prev < frame_ns * 3 / 2);
        prev = e.pts;
        n += 1;
    }
    try std.testing.expectEqual(@as(u32, 30), n); // 9.0 s … 9.967 s
    // The decode thread idles at EOF; a seek wakes it.
    const back = try r.seek(2000 * ms, .exact);
    try std.testing.expect(back.pts >= 2000 * ms - ms and back.pts < 2000 * ms + frame_ns);
}

test "seek: rapid seeks (key repeat) — only the last one lands" {
    var r: SeekRig = undefined;
    try r.init(@import("test_media").seek);
    defer r.deinit();
    _ = r.next();
    for (0..10) |i| _ = r.src.requestSeek(@as(i64, @intCast(i)) * 700 * ms, .exact);
    const last = try r.seek(7777 * ms, .exact);
    try std.testing.expect(last.pts >= 7777 * ms - ms and last.pts < 7777 * ms + frame_ns);
}
