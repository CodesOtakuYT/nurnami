//! Decoded audio for an EditList, in timeline time: the spans in order (a seek at
//! each join — audio seeks are cheap and sample-exact after trimming), each trimmed
//! to its span, and any gap in the timestamps filled with silence (a stream shorter
//! than its span, a late start): the timeline — the audio clock — never skips.
//! Looping, the first span follows the last in the next pass.
const AudioPlayback = @This();
const std = @import("std");
const AudioDecoder = @import("AudioDecoder.zig");
const EditList = @import("EditList.zig");

const Chunk = AudioDecoder.Chunk;

gpa: std.mem.Allocator,
adec: *AudioDecoder,
list: EditList,
looping: bool,
/// The span being decoded, and the timeline time its pass begins at.
span: usize = 0,
pass: i64 = 0,
/// Timeline time before which audio is dropped (trims the packet a seek lands in).
from: i64 = 0,
/// Timeline time just after the last chunk handed out; a later chunk waits in
/// `held` while silence fills up to it.
next_pts: ?i64 = null,
held: ?Chunk = null,
silence: []f32 = &.{},

const silence_frames = 2048;

/// `adec` is borrowed; `list` copied.
pub fn init(gpa: std.mem.Allocator, adec: *AudioDecoder, list: EditList, looping: bool) !AudioPlayback {
    return .{ .gpa = gpa, .adec = adec, .list = try list.clone(gpa), .looping = looping };
}

pub fn deinit(p: *AudioPlayback) void {
    p.list.deinit(p.gpa);
    p.gpa.free(p.silence);
}

/// Play `list` from now on (restart at a time in it after).
pub fn setList(p: *AudioPlayback, list: EditList) !void {
    const own = try list.clone(p.gpa);
    p.list.deinit(p.gpa);
    p.list = own;
}

/// Decode from timeline time `at` (passes included) on.
pub fn restart(p: *AudioPlayback, at: i64) !void {
    const l = p.list.locate(at);
    p.span = l.span;
    p.pass = l.pass;
    p.next_pts = null;
    p.held = null;
    p.from = at;
    try p.adec.seek(@max(0, l.source));
}

fn framesNs(p: *const AudioPlayback, frames: usize) i64 {
    return @divTrunc(@as(i64, @intCast(frames)) * std.time.ns_per_s, p.adec.out.rate);
}

fn nsFrames(p: *const AudioPlayback, ns: i64) usize {
    return @intCast(@max(0, @divTrunc(ns * p.adec.out.rate, std.time.ns_per_s)));
}

/// The next chunk (timeline-stamped), or null at the end (not looping). Valid
/// until the next call.
pub fn next(p: *AudioPlayback) !?Chunk {
    const ch = p.adec.out.channels;
    while (true) {
        // A gap before the held chunk: silence up to it first.
        if (p.held) |h| {
            const at = p.next_pts.?;
            const gap = h.pts_ns - at;
            if (gap <= std.time.ns_per_ms) {
                p.held = null;
                p.next_pts = h.pts_ns + p.framesNs(h.frames);
                return h;
            }
            if (p.silence.len == 0) {
                p.silence = try p.gpa.alloc(f32, silence_frames * ch);
                @memset(p.silence, 0);
            }
            const frames = @min(silence_frames, @max(1, p.nsFrames(gap)));
            p.next_pts = at + p.framesNs(frames);
            return .{ .samples = p.silence[0 .. frames * ch], .frames = @intCast(frames), .pts_ns = at };
        }
        const sp = p.list.spans[p.span];
        const c = try p.adec.next() orelse {
            if (!try p.advance()) return null;
            continue;
        };
        if (c.pts_ns >= sp.out) {
            if (!try p.advance()) return null;
            continue;
        }
        var samples = c.samples;
        // Past the span's end: cut there.
        if (c.pts_ns + p.framesNs(samples.len / ch) > sp.out) samples = samples[0 .. p.nsFrames(sp.out - c.pts_ns) * ch];
        var pts = p.list.timelineOf(p.pass, p.span, c.pts_ns);
        if (pts < p.from) {
            const skip = @min(samples.len / ch, p.nsFrames(p.from - pts) + 1);
            samples = samples[skip * ch ..];
            pts += p.framesNs(skip);
        }
        if (samples.len == 0) continue;
        const chunk: Chunk = .{ .samples = samples, .frames = @intCast(samples.len / ch), .pts_ns = pts };
        if (p.next_pts) |n| if (pts > n + std.time.ns_per_ms) {
            p.held = chunk;
            continue;
        };
        p.next_pts = pts + p.framesNs(chunk.frames);
        return chunk;
    }
}

/// On to the next span (the next pass's first when looping): seek there, trim
/// what decodes before it. False at the end.
fn advance(p: *AudioPlayback) !bool {
    const n = p.list.next(p.pass, p.span, p.looping) orelse return false;
    p.span = n.span;
    p.pass = n.pass;
    const in = p.list.spans[n.span].in;
    try p.adec.seek(in);
    p.from = p.list.timelineOf(n.pass, n.span, in);
    return true;
}

test "audio playback: spans in order, gaps silent, loops continuous" {
    const gpa = std.testing.allocator;
    const adec = try AudioDecoder.open(gpa, @import("test_media").av, .{}, null); // 2 s of a 1 kHz sine
    defer adec.close();
    const ms = std.time.ns_per_ms;
    // Span 0 inside the audio; span 1 runs 0.4 s past its end (silence there).
    const list = try EditList.init(gpa, &.{ .{ .in = 500 * ms, .out = 1000 * ms }, .{ .in = 1800 * ms, .out = 2400 * ms } });
    defer list.deinit(gpa);
    var p = try init(gpa, adec, list, true);
    defer p.deinit();
    try p.restart(0);
    var t: i64 = 0; // where the next chunk should start
    var frames: u64 = 0;
    var silent: u64 = 0;
    var loud_in_gap: u64 = 0;
    // Two passes of 1.1 s.
    while (t < 2 * list.total) {
        const c = (try p.next()) orelse return error.EndedEarly;
        // Continuous: each chunk starts where the last ended (to a frame).
        try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(t)), @as(f64, @floatFromInt(c.pts_ns)), 21_000 + 1_000_000);
        var zero: u64 = 0;
        var i: usize = 0;
        while (i < c.samples.len) : (i += 2) zero += @intFromBool(c.samples[i] == 0);
        const w = @mod(c.pts_ns, list.total);
        // In the gap (timeline 0.7–1.1 s of each pass: source 2.0–2.4 s) only silence.
        if (w >= 760 * ms) {
            silent += zero;
            loud_in_gap += c.frames - zero;
        }
        frames += c.frames;
        t = c.pts_ns + p.framesNs(c.frames);
    }
    std.debug.print("audio playback: {d} frames over 2 passes, {d} silent in the gaps, {d} loud there\n", .{ frames, silent, loud_in_gap });
    // 2 × 1.1 s of frames (to a chunk); in the gaps, the chunks from 0.76 s
    // (≤ 0.34 s of each) are counted: all silent.
    try std.testing.expectApproxEqAbs(@as(f64, 2 * 1.1 * 48000), @as(f64, @floatFromInt(frames)), 2048);
    try std.testing.expect(silent > 2 * 0.3 * 48000);
    try std.testing.expectEqual(@as(u64, 0), loud_in_gap);
}
