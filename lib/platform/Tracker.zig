//! Commit → scanout tracking for one surface: pairs each commit (by the feedback
//! sequence number the surface's `commit` returned) with its presentation
//! result, learns the commit→scanout latency, and keeps (tag, scanout time) samples
//! so callers can measure e.g. A/V error against a media clock.
//!
//! Every presenter uses this one component (layers, video) — it is the only place
//! presentation feedback is interpreted.
const Tracker = @This();
const std = @import("std");
const sys = @import("sys");
const platform = @import("root.zig");

pub const Sample = struct { tag: i64, scanout_ns: i64 };

pending: [32]struct { seq: u64, commit_ns: i64, tag: i64 } = undefined,
pending_head: u64 = 0,
pending_tail: u64 = 0,
log_seen: u64 = 0,
/// Learned commit → scanout latency; starts at one 60 Hz frame.
latency: sys.time.Ema(3) = .{ .value = 16_666_667 },
samples: [256]Sample = undefined,
samples_total: u64 = 0,
presented: u64 = 0,
discarded: u64 = 0,
/// Commits the surface could not ask feedback for (too many in flight).
dropped: u64 = 0,

/// Record a commit made with feedback sequence `seq` (null = no feedback this time).
/// `tag` is caller data, e.g. the media time the frame represents.
pub fn committed(t: *Tracker, seq: ?u64, commit_ns: i64, tag: i64) void {
    const s = seq orelse return;
    if (t.pending_tail - t.pending_head == t.pending.len) t.pending_head += 1; // oldest never answered
    t.pending[t.pending_tail % t.pending.len] = .{ .seq = s, .commit_ns = commit_ns, .tag = tag };
    t.pending_tail += 1;
}

/// Consume new feedback from a surface's feedback ring (`total` results so far;
/// call once per tick).
pub fn update(t: *Tracker, fl: platform.FeedbackLog) void {
    const log = fl.log;
    const total = fl.total;
    t.dropped = fl.dropped;
    if (total > t.log_seen + platform.log_len) t.log_seen = total - platform.log_len;
    while (t.log_seen < total) : (t.log_seen += 1) {
        const ev = log[t.log_seen % platform.log_len];
        // Feedback arrives in commit order; skip pending commits it doesn't answer
        // (commits made by others without going through this tracker).
        while (t.pending_head < t.pending_tail and t.pending[t.pending_head % t.pending.len].seq < ev.seq) t.pending_head += 1;
        if (t.pending_head == t.pending_tail) continue;
        const p = t.pending[t.pending_head % t.pending.len];
        if (p.seq != ev.seq) continue; // not one of ours
        t.pending_head += 1;
        const pr = ev.presented orelse {
            t.discarded += 1;
            continue;
        };
        t.presented += 1;
        const scanout: i64 = @intCast(pr.time_ns);
        const lat = scanout - p.commit_ns;
        if (lat > 0 and lat < 200 * std.time.ns_per_ms) t.latency.addSmooth(lat);
        t.samples[t.samples_total % t.samples.len] = .{ .tag = p.tag, .scanout_ns = scanout };
        t.samples_total += 1;
    }
}

/// Samples recorded so far (most recent `samples.len`), oldest first not guaranteed.
pub fn recent(t: *const Tracker) []const Sample {
    return t.samples[0..@min(t.samples_total, t.samples.len)];
}

test "matches feedback by sequence, ignoring foreign commits" {
    var t: Tracker = .{};
    var log: [platform.log_len]platform.Feedback = undefined;
    t.committed(1, 1000, 11);
    t.committed(3, 2000, 33);
    // seq 2 was someone else's commit; 1 presented, 2 presented, 3 discarded
    const pr = platform.Presented{ .time_ns = 21000, .refresh_ns = 0, .seq = 0, .flags = 0 };
    log[0] = .{ .seq = 1, .presented = pr };
    log[1] = .{ .seq = 2, .presented = pr };
    log[2] = .{ .seq = 3, .presented = null };
    t.update(.{ .log = &log, .total = 3 });
    try std.testing.expectEqual(@as(u64, 1), t.presented);
    try std.testing.expectEqual(@as(u64, 1), t.discarded);
    try std.testing.expectEqual(@as(i64, 11), t.recent()[0].tag);
    // One 20 µs sample pulls the 16.7 ms prior down by 1/8 of the difference.
    try std.testing.expectEqual(@as(i64, 16_666_667 + ((20_000 - 16_666_667) >> 3)), t.latency.value);
}
