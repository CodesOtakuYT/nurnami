//! Audio tracks mixed: each lane is an AudioPlayback (its files, gaps silent,
//! starting exactly at the restart time), and the mix sums equal blocks of every
//! lane — gain applied, muted lanes skipped — into one timeline-stamped stream.
//! Lanes that end early count as silence; the mix ends when all have.
const AudioMix = @This();
const std = @import("std");
const AudioDecoder = @import("AudioDecoder.zig");
const AudioPlayback = @import("AudioPlayback.zig");
const EditList = @import("EditList.zig");

pub const block_frames = 1024;

pub const Lane = struct {
    /// Decoder of the lane's source 0 (owned; the playback borrows it).
    first: *AudioDecoder,
    play: AudioPlayback,
    gain: f32 = 1,
    muted: bool = false,
    /// Decoded samples not mixed yet (timeline-continuous from the mix's position).
    pending: std.ArrayList(f32) = .empty,
    ended: bool = false,
};

gpa: std.mem.Allocator,
out: AudioDecoder.Output,
lanes: std.ArrayList(*Lane) = .empty,
mixed: []f32,
/// Timeline time of the next block.
pts: i64 = 0,

pub fn init(gpa: std.mem.Allocator, out: AudioDecoder.Output) !AudioMix {
    return .{ .gpa = gpa, .out = out, .mixed = try gpa.alloc(f32, block_frames * out.channels) };
}

pub fn deinit(m: *AudioMix) void {
    for (m.lanes.items) |l| m.freeLane(l);
    m.lanes.deinit(m.gpa);
    m.gpa.free(m.mixed);
}

fn freeLane(m: *AudioMix, l: *Lane) void {
    l.play.deinit();
    l.first.close();
    l.pending.deinit(m.gpa);
    m.gpa.destroy(l);
}

/// A lane playing `list` over `paths` (its first file must have audio).
pub fn addLane(m: *AudioMix, paths: []const []const u8, list: EditList, looping: bool) !*Lane {
    const l = try m.gpa.create(Lane);
    errdefer m.gpa.destroy(l);
    const first = try AudioDecoder.open(m.gpa, paths[0], m.out, null);
    errdefer first.close();
    l.* = .{ .first = first, .play = try AudioPlayback.initFiles(m.gpa, first, paths, list, looping) };
    errdefer l.play.deinit();
    try m.lanes.append(m.gpa, l);
    return l;
}

pub fn removeLanes(m: *AudioMix) void {
    for (m.lanes.items) |l| m.freeLane(l);
    m.lanes.clearRetainingCapacity();
}

pub fn setLooping(m: *AudioMix, on: bool) void {
    for (m.lanes.items) |l| l.play.looping = on;
}

/// Every lane from timeline time `at` (passes included) on.
pub fn restart(m: *AudioMix, at: i64) !void {
    m.pts = at;
    for (m.lanes.items) |l| {
        l.pending.clearRetainingCapacity();
        l.ended = false;
        try l.play.restart(at);
    }
}

/// The next mixed block (timeline-stamped; valid until the next call), or null
/// once every lane has ended.
pub fn next(m: *AudioMix) !?AudioDecoder.Chunk {
    const ch = m.out.channels;
    const want = block_frames * ch;
    var any = false;
    for (m.lanes.items) |l| {
        while (l.pending.items.len < want and !l.ended) {
            const c = try l.play.next() orelse {
                l.ended = true;
                break;
            };
            try l.pending.appendSlice(m.gpa, c.samples);
        }
        if (l.pending.items.len > 0) any = true;
    }
    if (!any) return null;
    @memset(m.mixed, 0);
    for (m.lanes.items) |l| {
        const n = @min(want, l.pending.items.len);
        if (!l.muted) for (m.mixed[0..n], l.pending.items[0..n]) |*o, x| {
            o.* += x * l.gain;
        };
        // Consumed either way (a muted lane keeps time).
        std.mem.copyForwards(f32, l.pending.items[0 .. l.pending.items.len - n], l.pending.items[n..]);
        l.pending.items.len -= n;
    }
    const at = m.pts;
    m.pts += @divTrunc(@as(i64, block_frames) * std.time.ns_per_s, m.out.rate);
    return .{ .samples = m.mixed, .frames = block_frames, .pts_ns = at };
}

test "audio mix: lanes line up to the millisecond; a gap is silence; gain scales" {
    const gpa = std.testing.allocator;
    const av = @import("test_media").av; // a 1 kHz sine
    const ms = std.time.ns_per_ms;
    const la = try EditList.init(gpa, &.{.{ .in = 0, .out = 1000 * ms }});
    defer la.deinit(gpa);
    const lb = try EditList.init(gpa, &.{ .{ .source = EditList.gap, .in = 0, .out = 500 * ms }, .{ .in = 500 * ms, .out = 1000 * ms } });
    defer lb.deinit(gpa);
    const Run = struct {
        /// RMS over [0.55, 0.95) s, the first audible frame (ms), frames in all.
        fn mix(g: std.mem.Allocator, lanes: []const struct { list: EditList, gain: f32 }) !struct { rms: f64, onset_ms: f64, frames: u64 } {
            var m = try init(g, .{});
            defer m.deinit();
            for (lanes) |x| (try m.addLane(&.{@import("test_media").av}, x.list, false)).gain = x.gain;
            try m.restart(0);
            var sq: f64 = 0;
            var n: u64 = 0;
            var frames: u64 = 0;
            var onset: ?u64 = null;
            while (try m.next()) |c| {
                var i: usize = 0;
                while (i < c.samples.len) : (i += 2) {
                    const f = frames + i / 2;
                    if (onset == null and @abs(c.samples[i]) > 1e-3) onset = f;
                    if (f >= 26400 and f < 45600) {
                        sq += c.samples[i] * c.samples[i];
                        n += 1;
                    }
                }
                frames += c.frames;
            }
            return .{ .rms = @sqrt(sq / @as(f64, @floatFromInt(n))), .onset_ms = @as(f64, @floatFromInt(onset orelse 0)) / 48, .frames = frames };
        }
    };
    _ = av;
    const full = try Run.mix(gpa, &.{.{ .list = la, .gain = 1 }});
    const half = try Run.mix(gpa, &.{.{ .list = la, .gain = 0.5 }});
    const late = try Run.mix(gpa, &.{.{ .list = lb, .gain = 1 }});
    std.debug.print("audio mix: rms {d:.4} at gain 1, {d:.4} at 0.5; lane after a 500 ms gap starts at {d:.2} ms; {d} frames\n", .{ full.rms, half.rms, late.onset_ms, late.frames });
    try std.testing.expectApproxEqAbs(@as(f64, 48000), @as(f64, @floatFromInt(full.frames)), block_frames);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), half.rms / full.rms, 0.01);
    // Silent through the gap, sound within a millisecond of where it's placed.
    try std.testing.expectApproxEqAbs(@as(f64, 500), late.onset_ms, 1);
    try std.testing.expectApproxEqAbs(full.rms, late.rms, full.rms * 0.02);
}
