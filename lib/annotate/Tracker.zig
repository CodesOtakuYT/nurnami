//! Motion tracking for a stroke, on its own thread: decode from the stroke's first
//! frame on, measure motion between consecutive frames with the optical flow
//! accelerator (media.Interpolator's flow: the same estimation the interpolation
//! uses), and move each point along the flow at its position. The CPU reads only
//! the small vector grid per frame. The result is the stroke's Track (its points
//! per frame); Annotations.setTrack attaches it.
//!
//! Stops at the stroke's end, the end of the video, or `max_ns` of tracking —
//! and where the target is lost, which ends the stroke there (Track.lost_at): a
//! scene cut, points tearing apart, or all of them pushed out of the frame. A cut
//! is a pair whose forward and backward vectors stop agreeing (under 25 % of grid
//! cells, codotaka2's reliability gate — on BBB normal pairs sit at a median of
//! 0.999, p10 0.973) and the next pair agreeing again; a run of disagreeing pairs
//! is hard motion (blur, whip pans), which tracking rides through.
const Tracker = @This();
const std = @import("std");
const gpu = @import("gpu");
const media = @import("media");
const root = @import("root.zig");

pub const Options = struct {
    /// Track at most this long (ns).
    max_ns: i64 = 30 * std.time.ns_per_s,
    /// Flow estimation width (object motion: coarser than interpolation needs).
    max_width: u32 = 960,
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
heap: *gpu.Heap,
path: []u8,
id: u64,
t0: i64,
t1: i64,
points: [][2]f32,
o: Options,
thread: std.Thread = undefined,
/// Progress: media time tracked so far (ns past t0), and when done.
tracked_ns: std.atomic.Value(i64) = .init(0),
finished: std.atomic.Value(bool) = .init(false),
stop: std.atomic.Value(bool) = .init(false),
/// The track so far (frames and positions), published as it grows: `partial`.
lock: @import("sys").SpinLock = .{},
frames: std.ArrayList(i64) = .empty,
at: std.ArrayList([2]f32) = .empty,
lost_at: ?i64 = null,
/// Frames tracked (`frames.items.len`, readable without the lock).
count: std.atomic.Value(usize) = .init(0),
result: anyerror!root.Track = error.NotFinished,

/// Track `stroke` (copied) in the video at `path`.
pub fn start(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, path: []const u8, stroke: *const root.Stroke, o: Options) !*Tracker {
    const j = try gpa.create(Tracker);
    errdefer gpa.destroy(j);
    const pts = try gpa.alloc([2]f32, stroke.points.len);
    errdefer gpa.free(pts);
    for (pts, stroke.points) |*d, p| d.* = p.at;
    j.* = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .path = try gpa.dupe(u8, path), .id = stroke.id, .t0 = stroke.t0, .t1 = stroke.t1, .points = pts, .o = o };
    j.thread = try std.Thread.spawn(.{}, run, .{j});
    return j;
}

/// Ask the job to stop early (it finishes with what it tracked so far).
pub fn cancel(j: *Tracker) void {
    j.stop.store(true, .release);
}

pub fn done(j: *const Tracker) bool {
    return j.finished.load(.acquire);
}

pub const Result = struct { id: u64, track: anyerror!root.Track };

/// A copy of the track so far (null until two frames are in): the stroke can
/// follow while tracking goes on.
pub fn partial(j: *Tracker, gpa: std.mem.Allocator) !?root.Track {
    j.lock.lock();
    defer j.lock.unlock();
    if (j.frames.items.len < 2) return null;
    const frames = try gpa.dupe(i64, j.frames.items);
    errdefer gpa.free(frames);
    return .{ .frames = frames, .at = try gpa.dupe([2]f32, j.at.items) };
}

/// Media time tracked so far (ns past the stroke's start).
pub fn progressNs(j: *const Tracker) i64 {
    return j.tracked_ns.load(.acquire);
}

/// Wait, free the job; the stroke id and its track (or the error).
pub fn join(j: *Tracker) Result {
    j.thread.join();
    const out: Result = .{ .id = j.id, .track = j.result };
    j.frames.deinit(j.gpa);
    j.at.deinit(j.gpa);
    j.gpa.free(j.path);
    j.gpa.free(j.points);
    j.gpa.destroy(j);
    return out;
}

/// Forget the last frame tracked (a cut was confirmed one frame late: the frame
/// after it belongs to the other shot).
fn dropLast(j: *Tracker) void {
    j.lock.lock();
    defer j.lock.unlock();
    if (j.frames.items.len == 0) return;
    j.frames.items.len -= 1;
    j.at.items.len -= j.points.len;
    j.count.store(j.frames.items.len, .release);
}

fn run(j: *Tracker) void {
    j.result = j.work();
    j.finished.store(true, .release);
}

fn work(j: *Tracker) !root.Track {
    const gpa = j.gpa;
    const ctx = j.ctx;
    var dev = try media.Device.init(ctx);
    defer dev.deinit();
    const dec = try media.Decoder.open(gpa, &dev, j.path);
    defer dec.close();
    try dec.seek(@max(0, j.t0));
    var conv = media.Converter.init(gpa, ctx);
    defer conv.deinit();
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);

    const cur = try gpa.dupe([2]f32, j.points);
    defer gpa.free(cur);

    const Slot = struct { id: gpu.ImageId, sampled: gpu.Heap.Index, storage: gpu.Heap.Index };
    var slots: [2]?Slot = .{ null, null };
    defer for (slots) |sl| if (sl) |x| {
        j.heap.release(x.sampled);
        j.heap.release(x.storage);
        ctx.resources.destroy(ctx, .image, x.id);
    };
    var interp: ?media.Interpolator = null;
    defer if (interp) |*it| it.deinit();
    var grid: []([2]i16) = &.{};
    defer gpa.free(grid);
    var fwd: []([2]i16) = &.{};
    defer gpa.free(fwd);

    var k: u32 = 0;
    // A pair that disagreed, awaiting the next to tell a cut from hard motion.
    var suspect: ?i64 = null;
    // The stroke was drawn on the frame shown at t0 (a half frame early: spans
    // start half a frame before their frame).
    while (try dec.next()) |f| {
        defer dec.release(f);
        if (f.pts_ns < j.t0) continue;
        if (f.pts_ns >= j.t1 or f.pts_ns - j.t0 > j.o.max_ns or j.stop.load(.acquire)) break;
        if (slots[0] == null) {
            for (&slots) |*sl| {
                const id = try ctx.resources.createImage(ctx, "annotate: tracking frame", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = f.width, .height = f.height }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
                const img = ctx.resources.get(.image, id);
                sl.* = .{ .id = id, .sampled = try j.heap.image(ctx, .sampled, img.handle, img.format), .storage = try j.heap.image(ctx, .storage, img.handle, img.format) };
            }
            interp = try media.Interpolator.init(gpa, ctx, j.heap, .{ .width = f.width, .height = f.height, .slots = 2, .max_width = j.o.max_width });
            const g = interp.?.of.grid_size;
            grid = try gpa.alloc([2]i16, g[0] * g[1]);
            fwd = try gpa.alloc([2]i16, g[0] * g[1]);
            const cmd = try rec.begin(ctx);
            for (slots) |sl| ctx.resources.get(.image, sl.?.id).initBarrier(cmd, gpu.Scope.compute_write);
            try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
        }
        const it = &interp.?;
        const sl = slots[k].?;
        var cmd = try rec.begin(ctx);
        j.heap.bind(cmd);
        const sync = try conv.record(cmd, j.heap, f, sl.storage);
        try rec.wait(ctx, try rec.submit(ctx, &.{sync.wait}, &.{sync.signal}));
        conv.submitted(f);
        cmd = undefined;
        const first = j.count.load(.acquire) == 0;
        try rec.wait(ctx, try it.flow(&rec, k, sl.sampled, f.pts_ns, first, f.color.space));
        if (!first) {
            // The backward output: where the previous frame's pixels are in this
            // one — move every point along it.
            try it.outputs[k].backward.image.readback(ctx, std.mem.sliceAsBytes(grid));
            try it.outputs[k].forward.image.readback(ctx, std.mem.sliceAsBytes(fwd));
            const est = it.est;
            const g = it.of.grid_size;
            // A cut: frames of different shots share no content, so the forward
            // and backward vectors stop agreeing almost everywhere — for one pair.
            // Decide a pair later: agreeing again after a single drop = that drop
            // was a cut; still disagreeing = hard motion, keep going.
            const ok = consistent(grid, fwd, g) >= 0.25;
            if (suspect) |cut_pts| {
                if (ok) {
                    j.lost_at = cut_pts;
                    j.dropLast(); // the frame after the cut belongs to the other shot
                    break;
                }
            }
            suspect = if (ok) null else f.pts_ns;
            var moved: f32 = 0;
            var spread: f32 = 0;
            const before = try gpa.dupe([2]f32, cur);
            defer gpa.free(before);
            for (cur) |*p| {
                const x = p[0] * @as(f32, @floatFromInt(est[0]));
                const y = p[1] * @as(f32, @floatFromInt(est[1]));
                const v = flowAt(grid, g, x, y);
                p.* = .{ std.math.clamp((x + v[0]) / @as(f32, @floatFromInt(est[0])), 0, 1), std.math.clamp((y + v[1]) / @as(f32, @floatFromInt(est[1])), 0, 1) };
                moved += @sqrt(v[0] * v[0] + v[1] * v[1]);
            }
            // A cut: neighbouring points of one stroke suddenly move apart (their
            // vectors no longer describe one object). Compare each segment's
            // length change with the stroke's mean motion.
            moved /= @floatFromInt(cur.len);
            for (1..cur.len) |i| {
                const d0 = dist(before[i - 1], before[i]);
                const d1 = dist(cur[i - 1], cur[i]);
                spread = @max(spread, @abs(d1 - d0) * @as(f32, @floatFromInt(est[0])));
            }
            var at_edge: usize = 0;
            for (cur) |p| at_edge += @intFromBool(p[0] <= 0.001 or p[0] >= 0.999 or p[1] <= 0.001 or p[1] >= 0.999);
            if ((spread > 48 and spread > 4 * moved) or at_edge == cur.len) {
                j.lost_at = f.pts_ns;
                break;
            }
        }
        {
            j.lock.lock();
            defer j.lock.unlock();
            try j.frames.append(gpa, f.pts_ns);
            try j.at.appendSlice(gpa, cur);
            j.count.store(j.frames.items.len, .release);
        }
        j.tracked_ns.store(f.pts_ns - j.t0, .release);
        k ^= 1;
    }
    j.lock.lock();
    defer j.lock.unlock();
    if (j.frames.items.len == 0) return error.NothingTracked;
    const frames = try gpa.dupe(i64, j.frames.items);
    errdefer gpa.free(frames);
    return .{ .frames = frames, .at = try gpa.dupe([2]f32, j.at.items), .lost_at = j.lost_at };
}

/// Bilinear flow (estimation pixels) at estimation position (x, y) from the
/// S10.5 grid (4×4 cells).
fn flowAt(grid: []const [2]i16, g: [2]u32, x: f32, y: f32) [2]f32 {
    const gx = x / 4 - 0.5;
    const gy = y / 4 - 0.5;
    const x0: i32 = @intFromFloat(@floor(gx));
    const y0: i32 = @intFromFloat(@floor(gy));
    const fx = gx - @as(f32, @floatFromInt(x0));
    const fy = gy - @as(f32, @floatFromInt(y0));
    var out: [2]f32 = .{ 0, 0 };
    for (0..2) |dy| for (0..2) |dx| {
        const cx: usize = @intCast(std.math.clamp(x0 + @as(i32, @intCast(dx)), 0, @as(i32, @intCast(g[0])) - 1));
        const cy: usize = @intCast(std.math.clamp(y0 + @as(i32, @intCast(dy)), 0, @as(i32, @intCast(g[1])) - 1));
        const w = (if (dx == 1) fx else 1 - fx) * (if (dy == 1) fy else 1 - fy);
        const v = grid[cy * g[0] + cx];
        out[0] += w * @as(f32, @floatFromInt(v[0])) / 32;
        out[1] += w * @as(f32, @floatFromInt(v[1])) / 32;
    };
    return out;
}

/// Fraction of grid cells whose vectors agree both ways: following a→b (`back`)
/// then b→a (`fwd`) returns within 1.5 px (the cells' S10.5 values, grid units 4 px).
fn consistent(back: []const [2]i16, fwd: []const [2]i16, g: [2]u32) f32 {
    var ok: usize = 0;
    for (0..g[1]) |y| for (0..g[0]) |x| {
        const v = back[y * g[0] + x];
        const vx = @as(f32, @floatFromInt(v[0])) / 32;
        const vy = @as(f32, @floatFromInt(v[1])) / 32;
        const px = (@as(f32, @floatFromInt(x)) + 0.5) * 4 + vx;
        const py = (@as(f32, @floatFromInt(y)) + 0.5) * 4 + vy;
        const w = flowAt(fwd, g, px, py);
        ok += @intFromBool(@sqrt((vx + w[0]) * (vx + w[0]) + (vy + w[1]) * (vy + w[1])) < 1.5);
    };
    return @as(f32, @floatFromInt(ok)) / @as(f32, @floatFromInt(g[0] * g[1]));
}

fn dist(a: [2]f32, b: [2]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]));
}

test "tracking: a stroke drawn on a scrolling texture follows it" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    // The clip scrolls up-left by 0.005 of the frame per frame (60 fps, 24
    // frames; ffmpeg's scroll moves content toward negative x and y): a point
    // drawn at frame 0 drifts by −0.005 per frame on each axis.
    var pts = [_]root.Point{ .{ .at = .{ 0.3, 0.4 } }, .{ .at = .{ 0.5, 0.5 } }, .{ .at = .{ 0.6, 0.45 } } };
    const stroke: root.Stroke = .{ .id = 7, .t0 = 0, .t1 = std.math.maxInt(i64), .brush = .{ .color = .{ 1, 0, 0, 1 }, .width = 0.01 }, .points = &pts };
    const j = try start(gpa, &single.ctx, &heap, @import("test_media").motion60, &stroke, .{});
    const r = j.join();
    const track = try r.track;
    defer track.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 7), r.id);
    try std.testing.expect(track.frames.len >= 20);
    const last = track.frames.len - 1;
    for (0..pts.len) |i| {
        const p = track.at[last * pts.len + i];
        const want: [2]f32 = .{ pts[i].at[0] - 0.005 * @as(f32, @floatFromInt(last)), pts[i].at[1] - 0.005 * @as(f32, @floatFromInt(last)) };
        std.debug.print("point {d}: tracked ({d:.4}, {d:.4}) want ({d:.4}, {d:.4})\n", .{ i, p[0], p[1], want[0], want[1] });
        try std.testing.expectApproxEqAbs(want[0], p[0], 0.01);
        try std.testing.expectApproxEqAbs(want[1], p[1], 0.01);
    }
}

// Concurrent jobs share the accelerator (gpu.OpticalFlow serializes recording):
// this crashed the driver before.
test "several trackers at once" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    var pts = [_]root.Point{ .{ .at = .{ 0.3, 0.4 } }, .{ .at = .{ 0.5, 0.5 } } };
    const stroke: root.Stroke = .{ .id = 1, .t0 = 0, .t1 = std.math.maxInt(i64), .brush = .{ .color = .{ 1, 0, 0, 1 }, .width = 0.01 }, .points = &pts };
    var jobs: [3]*Tracker = undefined;
    for (&jobs) |*j| j.* = try start(gpa, &single.ctx, &heap, @import("test_media").motion60, &stroke, .{});
    for (jobs) |j| {
        const r = j.join();
        const t = try r.track;
        t.deinit(gpa);
    }
}

test "tracking: the stroke ends at a scene cut" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    var pts = [_]root.Point{ .{ .at = .{ 0.4, 0.4 } }, .{ .at = .{ 0.5, 0.5 } } };
    const stroke: root.Stroke = .{ .id = 3, .t0 = 0, .t1 = std.math.maxInt(i64), .brush = .{ .color = .{ 1, 0, 0, 1 }, .width = 0.01 }, .points = &pts };
    const j = try start(gpa, &single.ctx, &heap, @import("test_media").cut60, &stroke, .{});
    const r = j.join();
    const track = try r.track;
    defer track.deinit(gpa);
    // 12 frames of the first shot tracked; lost at the 13th (the cut, 200 ms).
    std.debug.print("tracked {d} frames, lost at {?d} ms\n", .{ track.frames.len, if (track.lost_at) |t| @divTrunc(t, std.time.ns_per_ms) else null });
    try std.testing.expectEqual(@as(usize, 12), track.frames.len);
    try std.testing.expectApproxEqAbs(@as(f64, 200), @as(f64, @floatFromInt(@divTrunc(track.lost_at.?, std.time.ns_per_ms))), 1);
    // Attached: the stroke ends there.
    var a = root.Annotations.init(gpa);
    defer a.deinit();
    a.begin(0, std.math.maxInt(i64), stroke.brush);
    try a.add(&pts);
    try a.end();
    a.setTrack(a.last().?.id, try track.clone(gpa));
    try std.testing.expect(a.drawnIn(150 * std.time.ns_per_ms, 150 * std.time.ns_per_ms));
    try std.testing.expect(!a.drawnIn(205 * std.time.ns_per_ms, 400 * std.time.ns_per_ms));
}
