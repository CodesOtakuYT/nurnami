//! Thumbnails of a video at evenly spaced source times, made on their own thread:
//! a keyframe seek per thumbnail (fast: no decoding up to an exact time — the
//! keyframe at or before each time stands for it), converted and box-filtered down
//! on the GPU (thumb.comp) to linear-light RGBA16F images in the heap.
//!
//! They're keyed by source time, so edits never invalidate them: a view asks for
//! the one nearest a time (`nearest`) and gets it once it's ready.
const Thumbnails = @This();
const std = @import("std");
const sys = @import("sys");
const gpu = @import("gpu");
const spirv = @import("spirv");
const Device = @import("Device.zig");
const Decoder = @import("Decoder.zig");
const Converter = @import("Converter.zig");
const vk = gpu.vk;

pub const Options = struct {
    count: u32 = 48,
    /// Thumbnail width (px); the height keeps the frame's aspect.
    width: u32 = 160,
};

pub const Thumb = struct {
    /// Sampled heap slot (linear-light, premultiplied-opaque RGBA16F).
    sampled: gpu.Heap.Index,
    /// The keyframe's presentation time it shows.
    pts: i64,
    size: [2]u32,
};

const Slot = struct {
    id: gpu.ImageId = undefined,
    thumb: Thumb = undefined,
    ready: std.atomic.Value(bool) = .init(false),
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
heap: *gpu.Heap,
path: []u8,
o: Options,
slots: []Slot,
/// The time each slot stands for (its keyframe may be earlier).
duration: std.atomic.Value(i64) = .init(0),
thread: sys.thread.Thread = undefined,
stop: std.atomic.Value(bool) = .init(false),
finished: std.atomic.Value(bool) = .init(false),
result: anyerror!void = {},

pub fn start(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, path: []const u8, o: Options) !*Thumbnails {
    const t = try gpa.create(Thumbnails);
    errdefer gpa.destroy(t);
    const slots = try gpa.alloc(Slot, o.count);
    errdefer gpa.free(slots);
    for (slots) |*s| s.* = .{};
    t.* = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .path = try gpa.dupe(u8, path), .o = o, .slots = slots };
    errdefer gpa.free(t.path);
    t.thread = try sys.thread.spawn("thumbs", run, .{t});
    return t;
}

/// Stop, wait for the GPU to be done with the images (they may be in a frame
/// being drawn: the caller's views), free everything.
pub fn destroy(t: *Thumbnails) void {
    t.stop.store(true, .release);
    t.thread.join();
    t.ctx.device.deviceWaitIdle() catch {};
    for (t.slots) |*s| if (s.ready.load(.acquire)) {
        t.heap.release(s.thumb.sampled);
        t.ctx.resources.destroy(t.ctx, .image, s.id);
    };
    t.gpa.free(t.slots);
    t.gpa.free(t.path);
    t.gpa.destroy(t);
}

pub fn done(t: *const Thumbnails) bool {
    return t.finished.load(.acquire);
}

/// How many are ready.
pub fn readyCount(t: *const Thumbnails) usize {
    var n: usize = 0;
    for (t.slots) |*s| n += @intFromBool(s.ready.load(.acquire));
    return n;
}

/// The ready thumbnail whose time is nearest `source_ns` (null before any is).
pub fn nearest(t: *const Thumbnails, source_ns: i64) ?Thumb {
    const dur = t.duration.load(.acquire);
    if (dur <= 0) return null;
    const n: i64 = @intCast(t.slots.len);
    const want = std.math.clamp(@divFloor(source_ns * n, dur), 0, n - 1);
    // The slot for that time, else the closest ready one around it.
    var d: i64 = 0;
    while (d < n) : (d += 1) {
        for ([_]i64{ want - d, want + d }) |i| if (i >= 0 and i < n) {
            const s = &t.slots[@intCast(i)];
            if (s.ready.load(.acquire)) return s.thumb;
        };
    }
    return null;
}

fn run(t: *Thumbnails) void {
    t.result = t.work();
    t.finished.store(true, .release);
}

fn work(t: *Thumbnails) !void {
    const gpa = t.gpa;
    const ctx = t.ctx;
    var dev = try Device.init(ctx);
    defer dev.deinit();
    const dec = try Decoder.open(gpa, &dev, t.path);
    defer dec.close();
    const dur = dec.durationNs();
    if (dur <= 0) return error.UnknownDuration;
    t.duration.store(dur, .release);
    var conv = Converter.init(gpa, ctx);
    defer conv.deinit();
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    const shader = try gpu.Shader.create(ctx, spirv.@"thumb.comp");
    defer gpu.Shader.destroy(ctx, shader);

    // The converted frame (full size, reused).
    var scratch: ?struct { id: gpu.ImageId, sampled: gpu.Heap.Index, storage: gpu.Heap.Index, w: u32, h: u32, fmt: vk.Format } = null;
    defer if (scratch) |s| {
        t.heap.release(s.sampled);
        t.heap.release(s.storage);
        ctx.resources.destroy(ctx, .image, s.id);
    };

    const n: i64 = @intCast(t.slots.len);
    for (t.slots, 0..) |*slot, i| {
        if (t.stop.load(.acquire)) return;
        // The middle of its share of the duration.
        const at = @divFloor((2 * @as(i64, @intCast(i)) + 1) * dur, 2 * n);
        try dec.seek(at);
        const f = (try dec.next()) orelse continue;
        defer dec.release(f);
        const fmt: vk.Format = if (f.color.bit_depth > 8) .r16g16b16a16_unorm else .r8g8b8a8_unorm;
        if (scratch) |s| if (s.w != f.width or s.h != f.height or s.fmt != fmt) {
            try rec.wait(ctx, rec.timeline.value);
            t.heap.release(s.sampled);
            t.heap.release(s.storage);
            ctx.resources.destroy(ctx, .image, s.id);
            scratch = null;
        };
        const fresh = scratch == null;
        if (fresh) {
            const id = try ctx.resources.createImage(ctx, "media: thumbnail source", .{ .format = fmt, .extent = .{ .width = f.width, .height = f.height }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
            const img = ctx.resources.get(.image, id);
            scratch = .{ .id = id, .sampled = try t.heap.image(ctx, .sampled, img.handle, fmt), .storage = try t.heap.image(ctx, .storage, img.handle, fmt), .w = f.width, .h = f.height, .fmt = fmt };
        }
        const sc = scratch.?;
        const tw = t.o.width;
        const th: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(tw)) * @as(f32, @floatFromInt(f.height)) / @as(f32, @floatFromInt(f.width))))));
        // Host-transferable (small): readable back (tests, saving one).
        const tid = try ctx.resources.createImage(ctx, "media: thumbnail", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = tw, .height = th }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
        // Until it's in its slot (ready), a failure frees it here.
        errdefer ctx.resources.destroy(ctx, .image, tid);
        const timg = ctx.resources.get(.image, tid);
        const tstore = try t.heap.image(ctx, .storage, timg.handle, timg.format);
        defer t.heap.release(tstore);
        const tsampled = try t.heap.image(ctx, .sampled, timg.handle, timg.format);
        errdefer t.heap.release(tsampled);

        const cmd = try rec.begin(ctx);
        if (fresh) ctx.resources.get(.image, sc.id).initBarrier(cmd, gpu.Scope.compute_write);
        timg.initBarrier(cmd, gpu.Scope.compute_write);
        t.heap.bind(cmd);
        const sync = try conv.record(cmd, t.heap, f, sc.storage);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
        gpu.Shader.bindCompute(cmd, shader);
        const lum = f.color.space.luminance();
        gpu.Heap.push(cmd, &extern struct { size: [2]u32, src: u32, dst: u32, smp: u32, tf: u32, lmin: f32, lmax: f32 }{
            .size = .{ tw, th },
            .src = sc.sampled.slot(),
            .dst = tstore.slot(),
            .smp = t.heap.linear,
            .tf = @intFromEnum(f.color.space.transfer),
            .lmin = lum.min,
            .lmax = lum.max,
        });
        cmd.dispatch((tw + 15) / 16, (th + 7) / 8, 1);
        // Ready for sampling by anyone (the UI draws on the main queue).
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.fragment_sample);
        const point = rec.submit(ctx, &.{sync.wait}, &.{sync.signal}) catch |e| {
            conv.abandon(f);
            return e;
        };
        conv.submitted(f);
        try rec.wait(ctx, point);
        slot.id = tid;
        slot.thumb = .{ .sampled = tsampled, .pts = f.pts_ns, .size = .{ tw, th } };
        slot.ready.store(true, .release);
    }
}

test "thumbnails: one per share of the duration, each from its time, linear and opaque" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    const src = @import("test_media").h264_gops; // 1 s, keyframes at 0, 0.33, 0.67 s
    const t = try start(gpa, &single.ctx, &heap, src, .{ .count = 6, .width = 64 });
    defer t.destroy();
    while (!t.done()) std.atomic.spinLoopHint();
    try t.result;
    try std.testing.expectEqual(@as(usize, 6), t.readyCount());
    // Each shows the keyframe at or before its time: slot 3 (0.58 s) → 0.33 s.
    const th = t.nearest(580 * std.time.ns_per_ms).?;
    try std.testing.expectApproxEqAbs(@as(f64, 333), @as(f64, @floatFromInt(th.pts)) / std.time.ns_per_ms, 2);
    try std.testing.expectEqual(@as(u32, 64), th.size[0]);
    try std.testing.expect(t.nearest(0).?.pts < 2 * std.time.ns_per_ms);
    // Pixels: opaque, in [0, 1], not one flat colour.
    const sz = t.slots[0].thumb.size;
    const px = try gpa.alloc([4]f16, sz[0] * sz[1]);
    defer gpa.free(px);
    try single.ctx.resources.get(.image, t.slots[0].id).readback(&single.ctx, std.mem.sliceAsBytes(px));
    var lo: f32 = 1;
    var hi: f32 = 0;
    for (px) |p| {
        try std.testing.expectEqual(@as(f16, 1), p[3]);
        for (p[0..3]) |v| {
            const x: f32 = v;
            try std.testing.expect(x >= 0 and x <= 1);
            lo = @min(lo, x);
            hi = @max(hi, x);
        }
    }
    std.debug.print("thumbnail {d}×{d}: values {d:.3} … {d:.3}\n", .{ sz[0], sz[1], lo, hi });
    try std.testing.expect(hi - lo > 0.2);
}
