//! Frame queue: maps decoded frames (by pts) onto display vsyncs. Modelled on
//! libplacebo's pl_queue (src/utils/frame_queue.c):
//!
//!   * frames are pushed in pts order; `update(target)` takes the pts the next vsync
//!     should represent (monotonically increasing), culls frames that can no longer
//!     contribute, and returns a `Mix`;
//!   * `nearest` (zero-order hold) when the source fps is within
//!     `interpolation_threshold` of the vsync rate — no blur on matched content;
//!   * otherwise `oversample` (pl_queue's radius-0 mixer): the two frames straddling
//!     the vsync, weighted by how much of the vsync interval each would occupy —
//!     removes judder on mismatched rates (30 fps on 75 Hz) with at most one blended
//!     vsync per source frame;
//!   * fps and vsync duration are estimated from pts/target deltas (EMA), and the
//!     last frame is held for one frame duration after EOF.
//!
//! Pure timing logic over opaque payload ids: no GPU, no threads. It is the boundary
//! a decode thread feeds.
const FrameQueue = @This();
const std = @import("std");

pub const capacity = 8;

pub const Entry = struct { pts: i64, id: u32 };

pub const Mix = struct {
    count: u2 = 0,
    ids: [2]u32 = undefined,
    weights: [2]f32 = undefined,
    /// pts the mix represents (for diagnostics/sync measurement).
    pts: i64 = 0,
    /// pts of `ids` (two-frame mixes: the earlier, then the later).
    src_pts: [2]i64 = .{ 0, 0 },
};

pub const Status = enum {
    /// `mix` is valid.
    ok,
    /// Need more frames pushed before this target can be served.
    more,
    /// Past the last frame (+ its duration) after `finish`.
    eof,
};

entries: [capacity]Entry = undefined,
len: usize = 0,
/// Estimated frame duration / vsync duration (ns), 0 = unknown.
fps_ns: i64 = 0,
vsync_ns: i64 = 0,
last_target: ?i64 = null,
last_pushed: ?i64 = null,
finished: bool = false,
/// See pl_queue_params.interpolation_threshold.
interpolation_threshold: f64 = 0.01,
/// Between two frames, mix both by time position (the renderer interpolates
/// motion) instead of oversampling.
motion: bool = false,

/// Drop every frame (seek): their ids go to `culled`; estimates are kept.
pub fn reset(q: *FrameQueue, culled: *std.ArrayList(u32), gpa: std.mem.Allocator) !void {
    for (q.entries[0..q.len]) |e| try culled.append(gpa, e.id);
    q.len = 0;
    q.last_target = null;
    q.last_pushed = null;
    q.finished = false;
}

pub fn full(q: *const FrameQueue) bool {
    return q.len == capacity;
}

/// Push the next frame (pts ascending). Returns false if full.
pub fn push(q: *FrameQueue, e: Entry) bool {
    if (q.full()) return false;
    if (q.last_pushed) |prev| if (e.pts > prev) estimate(&q.fps_ns, e.pts - prev);
    q.last_pushed = e.pts;
    q.entries[q.len] = e;
    q.len += 1;
    return true;
}

/// No more frames will be pushed.
pub fn finish(q: *FrameQueue) void {
    q.finished = true;
}

/// Payload ids that `update` culled since the last call can be recycled by the
/// caller once the GPU is done with them; `culled` receives them.
pub fn update(q: *FrameQueue, target: i64, culled: *std.ArrayList(u32), gpa: std.mem.Allocator) !struct { Status, Mix } {
    if (q.last_target) |prev| if (target > prev) estimate(&q.vsync_ns, target - prev);
    q.last_target = target;

    // Cull everything but the last frame at or before `target`.
    var drop: usize = 0;
    if (q.len > 1) for (1..q.len) |i| {
        if (q.entries[i].pts <= target) drop = i;
    };
    for (q.entries[0..drop]) |e| try culled.append(gpa, e.id);
    std.mem.copyForwards(Entry, q.entries[0 .. q.len - drop], q.entries[drop..q.len]);
    q.len -= drop;

    if (q.len == 0) return .{ if (q.finished) .eof else .more, .{} };
    const first = q.entries[0];

    // EOF: hold the last frame for one frame duration, then stop.
    if (q.len == 1 and q.finished) {
        // Unknown frame rate (a one-frame stream): held for a vsync instead.
        const hold = if (q.fps_ns > 0) q.fps_ns else q.vsync_ns;
        if (hold == 0 or target < first.pts + hold) return .{ .ok, single(first) };
        try culled.append(gpa, first.id);
        q.len = 0;
        return .{ .eof, .{} };
    }
    // Not visible yet: nothing to show (caller keeps what's on screen).
    if (first.pts > target) return .{ .ok, .{} };
    // Need the frame after target to decide.
    if (q.len < 2) return .{ .more, single(first) };
    const next = q.entries[1];

    if (q.fps_ns == 0 or q.vsync_ns == 0 or q.matched()) {
        // Zero-order hold on the nearest frame.
        return .{ .ok, single(if (next.pts - target < target - first.pts) next else first) };
    }

    // Motion: every vsync between two frames gets both, weighted by where it falls
    // between them in time — a renderer that synthesizes motion (frame
    // interpolation) draws the moment itself; one that can't blends.
    if (q.motion) {
        const span: f64 = @floatFromInt(next.pts - first.pts);
        const t: f32 = @floatCast(std.math.clamp(@as(f64, @floatFromInt(target - first.pts)) / span, 0, 1));
        if (t <= 0.001) return .{ .ok, single(first) };
        if (t >= 0.999) return .{ .ok, single(next) };
        return .{ .ok, .{ .count = 2, .ids = .{ first.id, next.id }, .weights = .{ 1 - t, t }, .pts = target, .src_pts = .{ first.pts, next.pts } } };
    }

    // Oversample: frame `next` becomes current at (next.pts - target) into this vsync.
    const v: f64 = @floatFromInt(q.vsync_ns);
    const into: f64 = @floatFromInt(next.pts - target);
    const w_next: f32 = @floatCast(std.math.clamp((v - into) / v, 0, 1));
    if (w_next <= 0) return .{ .ok, single(first) };
    if (w_next >= 1) return .{ .ok, single(next) };
    return .{ .ok, .{ .count = 2, .ids = .{ first.id, next.id }, .weights = .{ 1 - w_next, w_next }, .pts = target, .src_pts = .{ first.pts, next.pts } } };
}

/// Source fps within the threshold of the vsync rate → hold instead of blending.
pub fn matched(q: *const FrameQueue) bool {
    if (q.fps_ns == 0 or q.vsync_ns == 0) return false;
    const ratio = @as(f64, @floatFromInt(q.fps_ns)) / @as(f64, @floatFromInt(q.vsync_ns));
    return @abs(ratio - 1.0) <= q.interpolation_threshold;
}

fn single(e: Entry) Mix {
    return .{ .count = 1, .ids = .{ e.id, 0 }, .weights = .{ 1, 0 }, .pts = e.pts };
}

/// EMA like pl_queue's update_estimate: start from the first sample, then smooth;
/// a sample far off (>50%) — a seek or jump — resets the estimate.
fn estimate(est: *i64, sample: i64) void {
    if (est.* == 0 or @abs(sample - est.*) * 2 > est.*) {
        est.* = sample;
    } else {
        est.* += @divTrunc(sample - est.*, 8);
    }
}

fn vsyncs(q: *FrameQueue, gpa: std.mem.Allocator, culled: *std.ArrayList(u32), start: i64, step: i64, n: usize, out: []Mix) !void {
    for (0..n) |i| {
        const st, const m = try q.update(start + @as(i64, @intCast(i)) * step, culled, gpa);
        try std.testing.expectEqual(Status.ok, st);
        out[i] = m;
    }
}

test "matched rate: zero-order hold, no blending" {
    const gpa = std.testing.allocator;
    var culled: std.ArrayList(u32) = .empty;
    defer culled.deinit(gpa);
    var q: FrameQueue = .{};
    const f: i64 = 16_666_667; // 60 fps on 60 Hz
    for (0..8) |i| _ = q.push(.{ .pts = @as(i64, @intCast(i)) * f, .id = @intCast(i) });
    var mixes: [6]Mix = undefined;
    try q.vsyncs(gpa, &culled, 0, f, 6, &mixes);
    for (mixes, 0..) |m, i| {
        try std.testing.expectEqual(@as(u2, 1), m.count);
        try std.testing.expectEqual(@as(u32, @intCast(i)), m.ids[0]);
    }
    try std.testing.expect(culled.items.len >= 4);
}

test "30 fps on 75 Hz: oversample blends exactly the boundary vsyncs" {
    const gpa = std.testing.allocator;
    var culled: std.ArrayList(u32) = .empty;
    defer culled.deinit(gpa);
    var q: FrameQueue = .{};
    const f: i64 = 33_333_333;
    const v: i64 = 13_333_333; // 75 Hz
    for (0..8) |i| _ = q.push(.{ .pts = @as(i64, @intCast(i)) * f, .id = @intCast(i) });
    // Warm the vsync estimate.
    _ = try q.update(0, &culled, gpa);
    var mixes: [10]Mix = undefined;
    try q.vsyncs(gpa, &culled, v, v, 10, &mixes);
    var blended: usize = 0;
    for (mixes) |m| {
        if (m.count == 2) {
            blended += 1;
            try std.testing.expectApproxEqAbs(@as(f32, 1), m.weights[0] + m.weights[1], 1e-5);
            try std.testing.expectEqual(m.ids[0] + 1, m.ids[1]);
        }
    }
    // 10 vsyncs span 133 ms = 4 frame boundaries, each straddled by one vsync
    // unless it lands exactly on a vsync edge.
    try std.testing.expect(blended >= 2 and blended <= 4);
}

test "eof holds the last frame one frame duration, then reports eof" {
    const gpa = std.testing.allocator;
    var culled: std.ArrayList(u32) = .empty;
    defer culled.deinit(gpa);
    var q: FrameQueue = .{};
    const f: i64 = 40_000_000;
    _ = q.push(.{ .pts = 0, .id = 0 });
    _ = q.push(.{ .pts = f, .id = 1 });
    q.finish();
    const st1, const m1 = try q.update(f + 10, &culled, gpa);
    try std.testing.expectEqual(Status.ok, st1);
    try std.testing.expectEqual(@as(u32, 1), m1.ids[0]);
    const st2, _ = try q.update(2 * f + 10, &culled, gpa);
    try std.testing.expectEqual(Status.eof, st2);
}

test "a one-frame stream (no frame rate) shows its frame, then reports eof" {
    const gpa = std.testing.allocator;
    var culled: std.ArrayList(u32) = .empty;
    defer culled.deinit(gpa);
    var q: FrameQueue = .{};
    _ = q.push(.{ .pts = 0, .id = 7 });
    q.finish();
    const v: i64 = 16_666_667;
    const st0, const m0 = try q.update(0, &culled, gpa);
    try std.testing.expectEqual(Status.ok, st0);
    try std.testing.expectEqual(@as(u32, 7), m0.ids[0]);
    _ = try q.update(v / 2, &culled, gpa);
    const st, _ = try q.update(v / 2 + v, &culled, gpa);
    try std.testing.expectEqual(Status.eof, st);
}

test "update on an empty queue (after a seek reset) is safe" {
    const gpa = std.testing.allocator;
    var culled: std.ArrayList(u32) = .empty;
    defer culled.deinit(gpa);
    var q: FrameQueue = .{};
    _ = q.push(.{ .pts = 0, .id = 0 });
    _ = q.push(.{ .pts = 33_000_000, .id = 1 });
    try q.reset(&culled, gpa);
    try std.testing.expectEqual(@as(usize, 2), culled.items.len);
    const st, const m = try q.update(5_000_000_000, &culled, gpa);
    try std.testing.expectEqual(Status.more, st);
    try std.testing.expectEqual(@as(u2, 0), m.count);
    // Frames from the new position arrive later; the queue works again.
    _ = q.push(.{ .pts = 5_000_000_000, .id = 2 });
    _ = q.push(.{ .pts = 5_033_000_000, .id = 3 });
    const st2, const m2 = try q.update(5_010_000_000, &culled, gpa);
    try std.testing.expectEqual(Status.ok, st2);
    try std.testing.expectEqual(@as(u32, 2), m2.ids[0]);
}

test "motion: every vsync between two frames mixes both by time position" {
    const gpa = std.testing.allocator;
    var q: FrameQueue = .{ .motion = true };
    var culled: std.ArrayList(u32) = .empty;
    defer culled.deinit(gpa);
    // 24 fps on 120 Hz: 5 vsyncs per frame.
    const f: i64 = 41_666_667;
    const v: i64 = 8_333_333;
    for (0..8) |i| try std.testing.expect(q.push(.{ .pts = @as(i64, @intCast(i)) * f, .id = @intCast(i) }));
    var mixes: usize = 0;
    var t: i64 = 0;
    while (t < 3 * f) : (t += v) {
        const st, const m = try q.update(t, &culled, gpa);
        try std.testing.expectEqual(Status.ok, st);
        if (m.count == 2) {
            mixes += 1;
            const want: f32 = @floatCast(@as(f64, @floatFromInt(t - m.src_pts[0])) / @as(f64, @floatFromInt(m.src_pts[1] - m.src_pts[0])));
            try std.testing.expectApproxEqAbs(want, m.weights[1], 1e-4);
        }
    }
    // All but the vsyncs that land on a frame (≈ 1 in 5) are synthesized moments.
    try std.testing.expect(mixes >= 11);
}
