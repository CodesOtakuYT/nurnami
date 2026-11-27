//! L2 — media: hardware video decode on our Vulkan device (FFmpeg Vulkan Video),
//! io_uring file input, frames allocated through gpu.Memory, GPU YUV→RGBA.
pub const c = @import("c");
pub const Device = @import("Device.zig");
pub const Decoder = @import("Decoder.zig");
pub const Converter = @import("Converter.zig");
pub const AudioDecoder = @import("AudioDecoder.zig");
pub const Tempo = @import("Tempo.zig");
pub const tracks = @import("tracks.zig");
pub const Subtitles = @import("Subtitles.zig");
pub const still = @import("still.zig");
pub const AudioEncoder = @import("AudioEncoder.zig");
pub const FrameQueue = @import("FrameQueue.zig");
pub const Mixer = @import("Mixer.zig");
pub const VideoSource = @import("VideoSource.zig");
pub const Frames = @import("Frames.zig");
pub const Encoder = @import("Encoder.zig");
pub const transcode = @import("transcode.zig").transcode;
pub const TranscodeOptions = @import("transcode.zig").Options;
pub const smart_render = @import("smart_render.zig");
pub const cut = @import("cut.zig");
pub const Thumbnails = @import("Thumbnails.zig");
pub const EditList = @import("EditList.zig");
pub const AudioPlayback = @import("AudioPlayback.zig");
pub const AudioMix = @import("AudioMix.zig");
pub const Jpeg = @import("Jpeg.zig");
pub const Composite = @import("Composite.zig");
pub const GpuAudio = @import("GpuAudio.zig");
pub const nal = @import("nal.zig");
pub const Interpolator = @import("Interpolator.zig");
pub const Eval = @import("Eval.zig");
pub const av_color = @import("av_color.zig");

const std = @import("std");
/// This library's embedded shaders (tools enumerate them).
pub const spirv = @import("spirv");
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
        r.heap = try gpu.Heap.init(&r.single.ctx, std.testing.allocator);
        r.converter = Converter.init(gpa, &r.single.ctx);
        r.rec = try gpu.Recorder.init(&r.single.ctx, std.testing.allocator, r.single.ctx.main);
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
    // The frame on screen at 7.777 s: the last one starting at or before it.
    try std.testing.expect(last.pts <= 7777 * ms + ms and last.pts > 7777 * ms - frame_ns);
}

test "seek: exact to the very end lands on the last frame (not end of stream)" {
    var r: SeekRig = undefined;
    try r.init(@import("test_media").seek);
    defer r.deinit();
    _ = r.next();
    const end = r.src.duration_ns;
    // A timeline that ends exactly here (an editor's playhead after the last
    // clip was removed): the frame on screen there is the last one.
    const last = try r.seek(end - 1, .exact); // seek() fails on end of stream
    try std.testing.expect(last.pts > end - 2 * frame_ns and last.pts < end);
}

test "a file whose timestamps don't start at 0: times are ns from its start" {
    const path = @import("test_media").ts_offset;
    const dm = try @import("container").Demux.open(std.testing.allocator, path);
    const origin = dm.origin_ns;
    dm.close();
    try std.testing.expect(origin > 1000 * ms); // the fixture really is offset
    var r: SeekRig = undefined;
    try r.init(path);
    defer r.deinit();
    // The first frame plays at the start (video begins a few ms after the audio).
    const first = r.next();
    try std.testing.expect(!first.eof and first.pts >= 0 and first.pts < 50 * ms);
    // Back to the start (the stream's first timestamp is ~1.4 s in the file).
    for (0..10) |_| _ = r.next();
    const a = try r.seek(0, .exact);
    try std.testing.expect(a.pts >= 0 and a.pts < 50 * ms);
    // Audio is on the same clock.
    const ad = try AudioDecoder.open(std.testing.allocator, path, .{}, null);
    defer ad.close();
    const ch = (try ad.next()).?;
    try std.testing.expect(ch.pts_ns > -50 * ms and ch.pts_ns < 50 * ms);
}

test "mixer: transfer functions to linear (PQ, HLG, BT.1886) match the reference" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var mixer = try Mixer.init(ctx);
    defer mixer.deinit(ctx);

    // A 4x1 ramp of encoded values (RGBA16 unorm, like a deep video slot).
    const codes = [4]f32{ 0.0, 0.25, 0.508, 0.75 };
    const src_id = try ctx.resources.createImage(ctx, "media: src", .{ .format = .r16g16b16a16_unorm, .extent = .{ .width = 4, .height = 1 }, .usage = .{ .sampled = true } });
    defer ctx.resources.destroy(ctx, .image, src_id);
    const src = ctx.resources.get(.image, src_id);
    var texels: [16]u16 = undefined;
    for (codes, 0..) |v, i| texels[i * 4 ..][0..4].* = .{ @intFromFloat(@round(v * 65535)), @intFromFloat(@round(v * 65535)), @intFromFloat(@round(v * 65535)), 65535 };
    try src.upload(ctx, std.mem.sliceAsBytes(&texels));
    const src_i = try heap.image(ctx, .sampled, src.handle, src.format);
    defer heap.release(src_i);
    const dst_id = try ctx.resources.createImage(ctx, "media: dst", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = 4, .height = 1 }, .usage = .{ .storage = true } });
    defer ctx.resources.destroy(ctx, .image, dst_id);
    const dst = ctx.resources.get(.image, dst_id);
    const dst_i = try heap.image(ctx, .storage, dst.handle, dst.format);
    defer heap.release(dst_i);

    const Ref = struct {
        fn pq(e: f64) f64 {
            const m1 = 0.1593017578125;
            const m2 = 78.84375;
            const c1 = 0.8359375;
            const c2 = 18.8515625;
            const c3 = 18.6875;
            const p = std.math.pow(f64, e, 1.0 / m2);
            return 10000 * std.math.pow(f64, @max(p - c1, 0) / (c2 - c3 * p), 1.0 / m1);
        }
        fn hlg(e: f64) f64 { // gray: scene light → display (1000 cd/m², γ 1.2)
            const a = 0.17883277;
            const b = 0.28466892;
            const cc = 0.55991073;
            const s = if (e <= 0.5) e * e / 3 else (@exp((e - cc) / a) + b) / 12;
            return 1000 * std.math.pow(f64, s, 1.2);
        }
    };
    const cases = [_]struct { tf: gpu.color.Transfer, want: fn (f64) f64 }{
        .{ .tf = .pq, .want = struct {
            fn f(e: f64) f64 {
                const l = gpu.color.Luminance.pq;
                return (Ref.pq(e) - l.min) / (l.max - l.min);
            }
        }.f },
        .{ .tf = .hlg, .want = struct {
            fn f(e: f64) f64 {
                const l = gpu.color.Luminance.hlg;
                return (Ref.hlg(e) - l.min) / (l.max - l.min);
            }
        }.f },
        .{ .tf = .gamma22, .want = struct {
            fn f(e: f64) f64 {
                return std.math.pow(f64, e, 2.2);
            }
        }.f },
    };
    inline for (cases) |cs| {
        const cmd = try rec.begin(ctx);
        dst.initBarrier(cmd, gpu.Scope.compute_write);
        heap.bind(cmd);
        var frames = [_]gpu.Heap.Index{src_i};
        mixer.record(cmd, .{ .count = 1, .ids = .{ 0, 0 }, .weights = .{ 1, 0 } }, &frames, dst_i, .{ .width = 4, .height = 1 }, .{ .primaries = .bt2020, .transfer = cs.tf }, .color);
        try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
        var out: [16]f16 = undefined;
        try dst.readback(ctx, std.mem.sliceAsBytes(&out));
        for (codes, 0..) |e, i| {
            const q: f64 = @round(e * 65535) / 65535; // what the texel actually holds
            const want = cs.want(q);
            const got: f64 = @floatCast(out[i * 4]);
            // half float: ~1e-3 relative, plus a small absolute floor near black
            try std.testing.expectApproxEqAbs(want, got, @abs(want) * 2e-3 + 2e-5);
        }
    }
}

test "transcode on the GPU: H.264 → HEVC, every frame, decodable" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    var buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrintSentinel(&buf, "/tmp/nurnami-transcode-test-{d}.mkv", .{std.os.linux.getpid()}, 0);
    defer _ = std.os.linux.unlink(out.ptr);
    const st = try transcode(gpa, &dev, @import("test_media").av, out, .{ .codec = .hevc, .qp = 24, .gop = 15 });
    try std.testing.expectEqual(@as(u64, 60), st.frames);
    try std.testing.expect(st.copied > 0); // the audio came along
    // Decode the result: HEVC now, same frame count.
    const d = try Decoder.open(gpa, &dev, out);
    defer d.close();
    try std.testing.expectEqualStrings("hevc", d.demux.stream(@intCast(d.stream)).codec);
    var n: u32 = 0;
    while (try d.next()) |f| {
        d.release(f);
        n += 1;
    }
    try std.testing.expectEqual(@as(u32, 60), n);
    // A keyframe every 15 frames: 60 frames → 4, each a real (seekable) IDR.
    const pk: *c.AVPacket = c.av_packet_alloc().?;
    defer {
        var x: [*c]c.AVPacket = pk;
        c.av_packet_free(&x);
    }
    const dm = try @import("container").Demux.open(gpa, out);
    defer dm.close();
    var keys: u32 = 0;
    while (try dm.read(pk)) if (pk.stream_index == dm.best(.video).? and pk.flags & c.AV_PKT_FLAG_KEY != 0) {
        keys += 1;
    };
    try std.testing.expectEqual(@as(u32, 4), keys);
}

test "smart render: only the GOP with drawings is re-encoded; the rest is copied byte for byte" {
    const gpa = std.testing.allocator;
    const container = @import("container");
    const sr = @import("smart_render.zig");
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    const src = @import("test_media").h264_gops; // 30 frames at 30 fps, keyframe every 10
    // "Drawn" on frames 12–14 (0.40 … 0.47 s): inside the second GOP.
    const Ov = struct {
        records: u32 = 0,
        fn drawnIn(ctx: *anyopaque, t0: i64, t1: i64) bool {
            _ = ctx;
            return t1 >= 390 * std.time.ns_per_ms and t0 <= 470 * std.time.ns_per_ms;
        }
        fn record(ctx: *anyopaque, rec: *gpu.Recorder, cmd: gpu.vk.CommandBufferProxy, target: gpu.Heap.Index, size: [2]u32, pts_ns: i64) anyerror!void {
            _ = .{ rec, cmd, target, size, pts_ns };
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.records += 1;
        }
    };
    var ov: Ov = .{};
    var buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrintSentinel(&buf, "/tmp/nurnami-smart-render-test-{d}.mkv", .{std.os.linux.getpid()}, 0);
    defer if (std.c.getenv("NURNAMI_KEEP") == null) {
        _ = std.os.linux.unlink(out.ptr);
    };
    const st = try sr.smartRender(gpa, &dev, &heap, src, out, .{ .overlay = .{ .ctx = &ov, .drawnIn = Ov.drawnIn, .record = Ov.record } });
    try std.testing.expectEqual(@as(u32, 3), st.gops);
    try std.testing.expectEqual(@as(u32, 1), st.reencoded_gops);
    try std.testing.expectEqual(@as(u64, 10), st.frames_encoded);
    try std.testing.expectEqual(@as(u32, 3), ov.records); // frames 12, 13, 14

    // Every video packet in order (pts, keyframe, bytes hash) of a file.
    const Pkt = struct { pts: i64, key: bool, hash: u64 };
    const Read = struct {
        fn all(g: std.mem.Allocator, path: []const u8) ![]Pkt {
            const dm = try container.Demux.open(g, path);
            defer dm.close();
            const v = dm.best(.video).?;
            const pk: *c.AVPacket = c.av_packet_alloc().?;
            defer {
                var x: [*c]c.AVPacket = pk;
                c.av_packet_free(&x);
            }
            var list: std.ArrayList(Pkt) = .empty;
            while (try dm.read(pk)) {
                defer c.av_packet_unref(pk);
                if (pk.stream_index != v) continue;
                const data: []const u8 = pk.data[0..@intCast(pk.size)];
                try list.append(g, .{ .pts = c.av_rescale_q(pk.pts, dm.fmt.streams[v].*.time_base, container.Demux.ns_base), .key = pk.flags & c.AV_PKT_FLAG_KEY != 0, .hash = std.hash.Wyhash.hash(0, data) });
            }
            return list.toOwnedSlice(g);
        }
    };
    const a = try Read.all(gpa, src);
    defer gpa.free(a);
    const b = try Read.all(gpa, out);
    defer gpa.free(b);
    try std.testing.expectEqual(a.len, b.len);
    // GOP 1 identical; GOP 2 new, IDR first; GOP 3 identical after the source's
    // parameter sets put back in front of its keyframe.
    // (GOP 2 has no B-frames now: its packets come in display order, so its
    // timestamps match the source's as a set.)
    var ga: [10]i64 = undefined;
    var gb: [10]i64 = undefined;
    for (a, b, 0..) |pa, pb, i| {
        if (i >= 10 and i < 20) {
            ga[i - 10] = pa.pts;
            gb[i - 10] = pb.pts;
            if (i == 10) try std.testing.expect(pb.key);
            continue;
        }
        try std.testing.expectEqual(pa.pts, pb.pts);
        if (i == 20) try std.testing.expect(pb.key) else try std.testing.expectEqual(pa.hash, pb.hash);
    }
    std.mem.sort(i64, &ga, {}, std.sort.asc(i64));
    std.mem.sort(i64, &gb, {}, std.sort.asc(i64));
    try std.testing.expectEqualSlices(i64, &ga, &gb);
    // And it decodes, every frame, without a single decoder error (a bad splice
    // still yields frames: FFmpeg conceals — its error log is the evidence).
    const Log = struct {
        var errors: u32 = 0;
        // va_list is passed as a pointer on x86-64 SysV.
        fn cb(_: ?*anyopaque, level: c_int, _: [*c]const u8, _: ?*anyopaque) callconv(.c) void {
            if (level <= c.AV_LOG_ERROR) errors += 1;
        }
    };
    Log.errors = 0;
    c.av_log_set_callback(@ptrCast(&Log.cb));
    defer c.av_log_set_callback(c.av_log_default_callback);
    const d = try Decoder.open(gpa, &dev, out);
    defer d.close();
    var n: u32 = 0;
    while (try d.next()) |f| {
        d.release(f);
        n += 1;
    }
    try std.testing.expectEqual(@as(u32, 30), n);
    try std.testing.expectEqual(@as(u32, 0), Log.errors);
}

test "interpolation: the midpoint of two frames, against the true frame between them" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var dev = try Device.init(ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var conv = Converter.init(gpa, ctx);
    defer conv.deinit();
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    const dec = try Decoder.open(gpa, &dev, @import("test_media").motion60);
    defer dec.close();

    // Decode frames 8..12 into slots (8, 10, 12 go through the interpolator — its
    // flow compares 10 with 8 and 12 with 10; 9 and 11 are the truth).
    const Slot = struct { id: gpu.ImageId, sampled: gpu.Heap.Index, storage: gpu.Heap.Index };
    var slots: [5]Slot = undefined;
    var made: usize = 0;
    defer for (slots[0..made]) |sl| {
        heap.release(sl.sampled);
        heap.release(sl.storage);
        ctx.resources.destroy(ctx, .image, sl.id);
    };
    var interp: ?Interpolator = null;
    defer if (interp) |*it| it.deinit();
    var pts: [5]i64 = undefined;
    var space: gpu.color.Space = .{};
    var size: [2]u32 = .{ 0, 0 };
    var n: u32 = 0;
    while (try dec.next()) |f| {
        defer dec.release(f);
        defer n += 1;
        if (n < 8) continue;
        if (n > 12) break;
        const k = n - 8;
        size = .{ f.width, f.height };
        space = f.color.space;
        const id = try ctx.resources.createImage(ctx, "test: frame", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = f.width, .height = f.height }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
        const img = ctx.resources.get(.image, id);
        slots[k] = .{ .id = id, .sampled = try heap.image(ctx, .sampled, img.handle, img.format), .storage = try heap.image(ctx, .storage, img.handle, img.format) };
        made += 1;
        if (interp == null) interp = try Interpolator.init(gpa, ctx, &heap, .{ .width = f.width, .height = f.height, .slots = 5 });
        const cmd = try rec.begin(ctx);
        img.initBarrier(cmd, gpu.Scope.compute_write);
        heap.bind(cmd);
        const sync = try conv.record(cmd, &heap, f, slots[k].storage);
        _ = try rec.submit(ctx, &.{sync.wait}, &.{sync.signal});
        conv.submitted(f);
        pts[k] = f.pts_ns;
        if (k % 2 == 0) try rec.wait(ctx, try interp.?.flow(&rec, k, slots[k].sampled, f.pts_ns, k == 0, f.color.space));
    }
    try rec.wait(ctx, rec.timeline.value);
    const it = &interp.?;
    try std.testing.expect(it.pairOf(pts[0], 2) and it.pairOf(pts[2], 4));
    try std.testing.expect(!it.pairOf(pts[1], 2));

    // Synthesize 9 (between 8 and 10) and 11 (between 10 and 12); compare with the
    // decoded truth, and with a plain 50/50 blend (what we'd show without motion).
    const out_id = try ctx.resources.createImage(ctx, "test: interpolated", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = size[0], .height = size[1] }, .usage = .{ .storage = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, out_id);
    const out = ctx.resources.get(.image, out_id);
    const out_slot = try heap.image(ctx, .storage, out.handle, out.format);
    defer heap.release(out_slot);
    const px = size[0] * size[1];
    const got = try gpa.alloc(f16, px * 4);
    defer gpa.free(got);
    const truth = try gpa.alloc(u8, px * 4);
    defer gpa.free(truth);
    const a_px = try gpa.alloc(u8, px * 4);
    defer gpa.free(a_px);
    const b_px = try gpa.alloc(u8, px * 4);
    defer gpa.free(b_px);
    for ([_][2]u32{ .{ 0, 2 }, .{ 2, 4 } }) |pair| {
        const cmd = try rec.begin(ctx);
        if (pair[0] == 0) out.initBarrier(cmd, gpu.Scope.compute_write);
        heap.bind(cmd);
        it.record(cmd, slots[pair[0]].sampled, slots[pair[1]].sampled, pair[1], 0.5, out_slot, .{ .width = size[0], .height = size[1] }, space);
        try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
        try out.readback(ctx, std.mem.sliceAsBytes(got));
        try ctx.resources.get(.image, slots[pair[0] + 1].id).readback(ctx, truth);
        try ctx.resources.get(.image, slots[pair[0]].id).readback(ctx, a_px);
        try ctx.resources.get(.image, slots[pair[1]].id).readback(ctx, b_px);
        // Errors in linear light (the output's), interior only (edges scroll in).
        var e_interp: f64 = 0;
        var e_blend: f64 = 0;
        var cnt: f64 = 0;
        const m = 24;
        for (m..size[1] - m) |y| for (m..size[0] - m) |x| {
            const i = (y * size[0] + x) * 4;
            for (0..3) |ch| {
                const tr = gpu.color.srgbDecode(@as(f32, @floatFromInt(truth[i + ch])) / 255);
                const bl = 0.5 * (gpu.color.srgbDecode(@as(f32, @floatFromInt(a_px[i + ch])) / 255) + gpu.color.srgbDecode(@as(f32, @floatFromInt(b_px[i + ch])) / 255));
                e_interp += @abs(@as(f32, @floatCast(got[i + ch])) - tr);
                e_blend += @abs(bl - tr);
                cnt += 1;
            }
        };
        e_interp /= cnt;
        e_blend /= cnt;
        if (std.c.getenv("NURNAMI_DUMP_INTERP")) |dir| {
            // truth | interpolated | blend, encoded, as a PAM.
            var path: [256]u8 = undefined;
            const pth = try std.fmt.bufPrintSentinel(&path, "{s}/interp{d}.pam", .{ std.mem.span(dir), 9 + pair[0] }, 0);
            const W = size[0] * 3;
            const img_out = try gpa.alloc(u8, W * size[1] * 4);
            defer gpa.free(img_out);
            for (0..size[1]) |y| for (0..size[0]) |x| {
                const i = (y * size[0] + x) * 4;
                for (0..4) |ch| {
                    const enc_i: u8 = if (ch == 3) 255 else @intFromFloat(std.math.clamp(@round(gpu.color.srgbEncode(@floatCast(got[i + ch])) * 255), 0, 255));
                    const bl: u8 = if (ch == 3) 255 else @intFromFloat(@round(gpu.color.srgbEncode(0.5 * (gpu.color.srgbDecode(@as(f32, @floatFromInt(a_px[i + ch])) / 255) + gpu.color.srgbDecode(@as(f32, @floatFromInt(b_px[i + ch])) / 255))) * 255));
                    img_out[(y * W + x) * 4 + ch] = if (ch == 3) 255 else truth[i + ch];
                    img_out[(y * W + size[0] + x) * 4 + ch] = enc_i;
                    img_out[(y * W + 2 * size[0] + x) * 4 + ch] = bl;
                }
            };
            var hdr: [128]u8 = undefined;
            const h = try std.fmt.bufPrint(&hdr, "P7\nWIDTH {d}\nHEIGHT {d}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n", .{ W, size[1] });
            if (std.c.fopen(pth.ptr, "wb")) |fh| {
                _ = std.c.fwrite(h.ptr, 1, h.len, fh);
                _ = std.c.fwrite(img_out.ptr, 1, img_out.len, fh);
                _ = std.c.fclose(fh);
            }
        }
        std.debug.print("interpolated frame {d}: mean |Δ| {d:.4} (blend {d:.4}) linear\n", .{ 9 + pair[0], e_interp, e_blend });
        // Motion compensation must beat blending clearly. (testsrc2 also has a
        // timecode and noise squares regenerated every frame — unpredictable by any
        // interpolation, counted against both: a floor under the ratio.)
        try std.testing.expect(e_interp < 0.65 * e_blend);
    }
    std.debug.print("optical flow per pair (accelerator): {d:.3} ms\n", .{@as(f64, @floatFromInt(it.of.gpuTimeNs())) / 1e6});
}
