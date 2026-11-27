//! Decoded audio for an EditList, in timeline time: the spans in order (a seek at
//! each join — audio seeks are cheap and sample-exact after trimming), each trimmed
//! to its span, and any gap in the timestamps filled with silence (a stream shorter
//! than its span, a late start): the timeline — the audio clock — never skips.
//! Looping, the first span follows the last in the next pass.
//!
//! Spans may come from several files (decoders opened as their spans come) and
//! may be gaps (silence; so is a file without audio). The output starts exactly at
//! the restart time — silence first if nothing plays there — so lanes of a mix
//! line up.
const AudioPlayback = @This();
const std = @import("std");
const AudioDecoder = @import("AudioDecoder.zig");
const EditList = @import("EditList.zig");

const Chunk = AudioDecoder.Chunk;

gpa: std.mem.Allocator,
/// Source 0's decoder (borrowed); the others are opened as needed (owned).
adec: *AudioDecoder,
/// The files spans name (owned; empty: only source 0, `adec`'s).
paths: [][]u8 = &.{},
decs: []?*AudioDecoder = &.{},
/// Files without audio (their spans are silence).
silent: []bool = &.{},
/// The decoder of the span being played.
cur: *AudioDecoder,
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
/// A chunk with its span's fades applied (they scale a copy).
faded: std.ArrayList(f32) = .empty,
/// The current span decodes (else it's silence: a gap, a file without audio).
playing: bool = false,
silence: []f32 = &.{},

const silence_frames = 2048;

/// `adec` is borrowed; `list` copied.
pub fn init(gpa: std.mem.Allocator, adec: *AudioDecoder, list: EditList, looping: bool) !AudioPlayback {
    return .{ .gpa = gpa, .adec = adec, .cur = adec, .list = try list.clone(gpa), .looping = looping };
}

/// Several files: `paths[i]` is source i (source 0's decoder is `adec`, borrowed,
/// opened on paths[0] at the same output format).
pub fn initFiles(gpa: std.mem.Allocator, adec: *AudioDecoder, paths: []const []const u8, list: EditList, looping: bool) !AudioPlayback {
    var p = try init(gpa, adec, list, looping);
    errdefer p.deinit();
    p.paths = try gpa.alloc([]u8, paths.len);
    for (p.paths) |*x| x.* = &.{};
    for (p.paths, paths) |*d, x| d.* = try gpa.dupe(u8, x);
    p.decs = try gpa.alloc(?*AudioDecoder, paths.len);
    @memset(p.decs, null);
    p.silent = try gpa.alloc(bool, paths.len);
    @memset(p.silent, false);
    return p;
}

pub fn deinit(p: *AudioPlayback) void {
    p.list.deinit(p.gpa);
    p.gpa.free(p.silence);
    p.faded.deinit(p.gpa);
    for (p.decs, 0..) |d, i| if (d) |x| if (i != 0) x.close();
    p.gpa.free(p.decs);
    p.gpa.free(p.silent);
    for (p.paths) |x| p.gpa.free(x);
    p.gpa.free(p.paths);
}

/// Source `source`'s decoder (opened on first use), or null if it has no audio.
fn decoder(p: *AudioPlayback, source: u32) !?*AudioDecoder {
    if (source == 0) return p.adec;
    // `init` (one file) has only source 0; more need `initFiles`.
    std.debug.assert(source < p.paths.len);
    if (p.silent[source]) return null;
    if (p.decs[source]) |d| return d;
    const d = AudioDecoder.open(p.gpa, p.paths[source], p.adec.out, null) catch |e| switch (e) {
        error.NoAudioStream => {
            p.silent[source] = true;
            return null;
        },
        else => return e,
    };
    p.decs[source] = d;
    return d;
}

/// On span `span`: its decoder at source time `src`; false if it plays silence
/// (a gap, a file without audio).
fn enter(p: *AudioPlayback, span: usize, src: i64) !bool {
    const sp = p.list.spans[span];
    if (sp.isGap()) return false;
    const d = try p.decoder(sp.source) orelse return false;
    p.cur = d;
    try d.seek(@max(0, src));
    return true;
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
    // Output starts exactly here (silence first if nothing plays yet).
    p.next_pts = at;
    p.held = null;
    p.from = at;
    p.playing = try p.enter(l.span, l.source);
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
        // A silent span (a gap, a file without audio): silence to its end, then on.
        if (p.held == null and !p.playing) {
            const sp = p.list.spans[p.span];
            const end = p.list.timelineOf(p.pass, p.span, sp.out);
            const at = p.next_pts.?;
            if (at + std.time.ns_per_ms < end) return try p.silent_chunk(at, end - at);
            if (!try p.advance()) return null;
            continue;
        }
        // A gap before the held chunk: silence up to it first.
        if (p.held) |h| {
            const at = p.next_pts.?;
            const gap = h.pts_ns - at;
            if (gap <= std.time.ns_per_ms) {
                p.held = null;
                p.next_pts = h.pts_ns + p.framesNs(h.frames);
                return h;
            }
            return try p.silent_chunk(at, gap);
        }
        const sp = p.list.spans[p.span];
        const c = try p.cur.next() orelse {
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
            // The first frame at or after `from` (sample-exact: ceil, not floor + 1).
            const ahead: usize = @intCast(std.math.divCeil(i64, (p.from - pts) * p.adec.out.rate, std.time.ns_per_s) catch unreachable);
            const skip = @min(samples.len / ch, ahead);
            samples = samples[skip * ch ..];
            pts += p.framesNs(skip);
        }
        if (samples.len == 0) continue;
        var chunk: Chunk = .{ .samples = samples, .frames = @intCast(samples.len / ch), .pts_ns = pts };
        // The span's fades: gain ramps from its start / to its end (timeline).
        if (sp.fade_in > 0 or sp.fade_out > 0) {
            const t0 = p.list.timelineOf(p.pass, p.span, sp.in);
            const t1 = p.list.timelineOf(p.pass, p.span, sp.out);
            try p.faded.resize(p.gpa, samples.len);
            for (0..chunk.frames) |f| {
                const t = pts + p.framesNs(f);
                var g: f32 = 1;
                if (sp.fade_in > 0) g = @min(g, @as(f32, @floatFromInt(t - t0)) / @as(f32, @floatFromInt(sp.fade_in)));
                if (sp.fade_out > 0) g = @min(g, @as(f32, @floatFromInt(t1 - t)) / @as(f32, @floatFromInt(sp.fade_out)));
                g = std.math.clamp(g, 0, 1);
                for (0..ch) |k| p.faded.items[f * ch + k] = samples[f * ch + k] * g;
            }
            chunk.samples = p.faded.items;
        }
        if (p.next_pts) |n| if (pts > n + std.time.ns_per_ms) {
            p.held = chunk;
            continue;
        };
        p.next_pts = pts + p.framesNs(chunk.frames);
        return chunk;
    }
}

/// Up to `len` of silence at timeline time `at` (a chunk at most).
fn silent_chunk(p: *AudioPlayback, at: i64, len: i64) !Chunk {
    const ch = p.adec.out.channels;
    if (p.silence.len == 0) {
        p.silence = try p.gpa.alloc(f32, silence_frames * ch);
        @memset(p.silence, 0);
    }
    const frames = @min(silence_frames, @max(1, p.nsFrames(len)));
    p.next_pts = at + p.framesNs(frames);
    return .{ .samples = p.silence[0 .. frames * ch], .frames = @intCast(frames), .pts_ns = at };
}

/// On to the next span (the next pass's first when looping): seek there, trim
/// what decodes before it. False at the end.
fn advance(p: *AudioPlayback) !bool {
    const n = p.list.next(p.pass, p.span, p.looping) orelse return false;
    p.span = n.span;
    p.pass = n.pass;
    const in = p.list.spans[n.span].in;
    p.from = p.list.timelineOf(n.pass, n.span, in);
    p.playing = try p.enter(n.span, in);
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

test "audio playback: span fades ramp the gain" {
    const gpa = std.testing.allocator;
    const adec = try AudioDecoder.open(gpa, @import("test_media").av, .{}, null);
    defer adec.close();
    const ms = std.time.ns_per_ms;
    // 1 s of the sine, fading in over 500 ms.
    const list = try EditList.init(gpa, &.{.{ .in = 200 * ms, .out = 1200 * ms, .fade_in = 500 * ms }});
    defer list.deinit(gpa);
    var p = try init(gpa, adec, list, false);
    defer p.deinit();
    try p.restart(0);
    var peak: [3]f32 = .{ 0, 0, 0 }; // 0–100 ms, 200–300 ms, 700–800 ms
    while (try p.next()) |c| {
        var i: usize = 0;
        while (i < c.samples.len) : (i += 2) {
            const t = c.pts_ns + p.framesNs(i / 2);
            const k: ?usize = if (t < 100 * ms) 0 else if (t >= 200 * ms and t < 300 * ms) 1 else if (t >= 700 * ms and t < 800 * ms) 2 else null;
            if (k) |j| peak[j] = @max(peak[j], @abs(c.samples[i]));
        }
    }
    std.debug.print("fade-in peaks: {d:.3} {d:.3} {d:.3}\n", .{ peak[0], peak[1], peak[2] });
    // Rising: ≤ 20 % of full by 100 ms, ~50–60 % by 300 ms, full after 500 ms.
    try std.testing.expect(peak[0] < 0.2 * peak[2]);
    try std.testing.expect(peak[1] > 0.4 * peak[2] and peak[1] < 0.7 * peak[2]);
}
