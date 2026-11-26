//! Audio + video playback with A/V sync.
//!
//! Audio is decoded once and fanned out to any number of outputs (PipeWire streams,
//! each optionally targeting a specific sink). Each output keeps its own read
//! position into the current decoded chunk and its own anchors (stream frame ↔ media
//! time), so its clock maps to media time. The first output is the master clock;
//! the video stream follows it in `playing`, and any number of views show the video.
const Player = @This();
const std = @import("std");
const rt_mod = @import("root.zig");
const media = @import("media");
const audio = @import("audio");
const Video = @import("Video.zig");
const VideoStream = @import("VideoStream.zig");
const log = std.log.scoped(.player);

rt: *rt_mod.Runtime,
/// The decoded video (shared by all views) and the view created with the Player.
video: *VideoStream,
view: *Video,
adec: *media.AudioDecoder,
/// Audio outputs; `outs.items[0]` is the master clock. Heap-allocated: PipeWire
/// listeners hold their address.
outs: std.ArrayList(*AudioOut) = .empty,
/// The decoded chunk being distributed (valid until the next decode) and its media
/// time; every output takes all of it before the next chunk is decoded.
chunk: []const f32 = &.{},
chunk_pts: i64 = 0,
pts_offset: i64 = 0,
looping: bool,
/// Audio before this media time is dropped (trims the keyframe-aligned audio packet
/// a seek lands in to the frame video landed on).
audio_from: i64 = 0,
audio_done: bool = false,
/// A seek requested while the previous one is still landing: issued the moment it
/// lands (scrubbing shows every landing instead of none).
pending: ?struct { t: i64, how: media.VideoSource.SeekMode } = null,
state: State = .{ .landing = .{ .target = 0, .then = .playing } },

/// One audio output: a PipeWire stream fed from the shared decode.
pub const AudioOut = struct {
    stream: audio.Stream,
    /// Frames of the current chunk already pushed into this stream.
    taken: usize = 0,
    /// Anchors: stream frame index ↔ media time of that frame, recorded only where
    /// media time is discontinuous with the previous anchor (start, loop, gaps).
    anchors: [64]struct { frame: u64, media_ns: i64 } = undefined,
    anchor_count: u64 = 0,

    /// Media time audible on this output at monotonic `t`.
    pub fn mediaAt(o: *const AudioOut, t: i64) ?i64 {
        if (o.anchor_count == 0) return null;
        const cl = o.stream.clockAt(t) orelse return null;
        var i = o.anchor_count;
        const oldest = if (o.anchor_count > o.anchors.len) o.anchor_count - o.anchors.len else 0;
        while (i > oldest) {
            i -= 1;
            const a = o.anchors[i % o.anchors.len];
            const af: i64 = @intCast(a.frame);
            if (af <= cl.heard) return a.media_ns + @divTrunc((cl.heard - af) * std.time.ns_per_s, cl.rate);
        }
        return null;
    }

    fn reset(o: *AudioOut) void {
        o.stream.clear();
        o.taken = 0;
        o.anchor_count = 0;
    }

    /// Push the rest of `chunk` (media time `pts` at its start); false if it didn't fit.
    fn feed(o: *AudioOut, chunk: []const f32, pts: i64) bool {
        const rate = o.stream.format.rate;
        const ch = o.stream.format.channels;
        while (o.taken * ch < chunk.len) {
            const at = o.stream.write;
            const media_ns = pts + @as(i64, @intCast(@divTrunc(o.taken * std.time.ns_per_s, rate)));
            const n = o.stream.push(chunk[o.taken * ch ..]);
            if (n == 0) return false;
            const contiguous = if (o.anchor_count == 0) false else blk: {
                const last = o.anchors[(o.anchor_count - 1) % o.anchors.len];
                const expected = last.media_ns + @as(i64, @intCast(@divTrunc((at - last.frame) * std.time.ns_per_s, rate)));
                break :blk @abs(expected - media_ns) < std.time.ns_per_ms;
            };
            if (!contiguous) {
                o.anchors[o.anchor_count % o.anchors.len] = .{ .frame = at, .media_ns = media_ns };
                o.anchor_count += 1;
            }
            o.taken += n;
        }
        return true;
    }
};

pub const OutputOptions = struct {
    /// PipeWire node name/serial to play on (null = the default sink, follows it).
    target: ?[:0]const u8 = null,
    /// PipeWire node latency (frames at 48 kHz).
    latency_frames: u32 = 1024,
};

/// The playback state machine. Every transition is in `update` or a command below.
///
///   landing ──(video drew its first frame at the target: `landed`)──► playing | paused
///   playing ──setPaused(true)──► paused ──setPaused(false)──► playing
///   playing ──(audio and video both ended)──► ended
///   any ──seek(t)──► landing{t, then = playing or paused (kept)}
///
/// landing: video decodes to the target and holds there; audio is silent. Once the
///   landing frame is known, audio restarts exactly at it — so the audio clock and the
///   video frames start from the same media time, whatever the seek cost.
/// playing: the video follows the audio clock.
/// paused:  the video holds its last frame; the stream is inactive.
pub const State = union(enum) {
    landing: struct { target: i64, then: enum { playing, paused } },
    playing,
    paused: i64,
    ended,
};

pub const Options = struct {
    path: []const u8,
    x: i32 = 0,
    y: i32 = 0,
    width: u32,
    height: u32,
    looping: bool = true,
    mode: rt_mod.Mode = .desync,
    /// See Video.Options.letterbox.
    letterbox: ?@import("flex").Node = null,
    /// The first audio output (the master clock); add more with `addAudioOutput`.
    output: OutputOptions = .{},
};

/// The Player lives as long as its video has views: destroying the Player, or the
/// last view's layer (or an ancestor / the window), destroys both.
pub fn create(rt: *rt_mod.Runtime, parent: *rt_mod.Layer, o: Options) !*Player {
    try rt.players.ensureUnusedCapacity(rt.gpa, 1);
    const p = try rt.gpa.create(Player);
    errdefer rt.gpa.destroy(p);
    const adec = try media.AudioDecoder.open(rt.gpa, o.path, .{});
    errdefer adec.close();
    p.* = .{ .rt = rt, .video = undefined, .view = undefined, .adec = adec, .looping = o.looping };
    _ = try p.addAudioOutput(o.output);
    errdefer p.freeOutputs();
    p.video = try VideoStream.create(rt, parent.device, .{ .path = o.path, .looping = o.looping, .free_running = false });
    p.video.on_destroy = .{ .ctx = p, .f = videoGone };
    errdefer {
        p.video.on_destroy = null; // the errdefers above free the rest
        p.video.destroy();
    }
    p.view = try p.video.addView(parent, .{ .x = o.x, .y = o.y, .width = o.width, .height = o.height, .layer_mode = o.mode, .letterbox = o.letterbox });
    rt.players.appendAssumeCapacity(p);
    return p;
}

pub fn destroy(p: *Player) void {
    p.video.destroy(); // views, then the stream → videoGone
}

fn videoGone(ctx: *anyopaque) void {
    const p: *Player = @ptrCast(@alignCast(ctx));
    const rt = p.rt;
    for (rt.players.items, 0..) |x, i| if (x == p) {
        _ = rt.players.swapRemove(i);
        break;
    };
    p.freeOutputs();
    p.adec.close();
    rt.gpa.destroy(p);
}

fn freeOutputs(p: *Player) void {
    for (p.outs.items) |o| {
        o.stream.deinit();
        p.rt.gpa.destroy(o);
    }
    p.outs.deinit(p.rt.gpa);
}

/// Another audio output of the same playback (e.g. a second sink). It joins at the
/// next chunk; until its first audio plays it is silent.
pub fn addAudioOutput(p: *Player, o: OutputOptions) !*AudioOut {
    const rt = p.rt;
    try p.outs.ensureUnusedCapacity(rt.gpa, 1);
    const out = try rt.gpa.create(AudioOut);
    errdefer rt.gpa.destroy(out);
    out.* = .{ .stream = undefined };
    // 0.5 s of queued audio ahead of the device.
    try out.stream.init(rt.gpa, try rt.pipewireSession(), .{ .name = "nurnami", .ring_frames = 24000, .latency_frames = o.latency_frames, .target = o.target });
    errdefer out.stream.deinit();
    out.taken = p.chunk.len / out.stream.format.channels; // joins at the next chunk
    if (p.state == .playing) out.stream.start();
    p.outs.appendAssumeCapacity(out);
    return out;
}

/// The master output (its clock drives the video).
pub fn master(p: *const Player) *AudioOut {
    return p.outs.items[0];
}

/// Media time audible at monotonic `t` on the master output (playing only; the
/// video holds otherwise).
fn mediaAt(ctx: *anyopaque, t: i64) ?i64 {
    const p: *Player = @ptrCast(@alignCast(ctx));
    if (p.state != .playing) return null;
    return p.master().mediaAt(t);
}

/// Another view of this player's video (another window, output, or place).
pub fn addView(p: *Player, parent: *rt_mod.Layer, o: Video.Options) !*Video {
    return p.video.addView(parent, o);
}

fn clock(p: *Player) VideoStream.Clock {
    return .{ .ctx = p, .at = mediaAt };
}

/// Per tick, before videos: advance the state machine, keep the audio ring full.
pub fn update(p: *Player) !void {
    switch (p.state) {
        .landing => |l| if (p.video.landed) |at| if (p.pending) |next| {
            p.pending = null;
            try p.video.seek(next.t, next.how);
            log.debug("landed {d} ms, next seek {d} ms", .{ @divTrunc(at, std.time.ns_per_ms), @divTrunc(next.t, std.time.ns_per_ms) });
        } else {
            // Video is on its first frame at the new position: start audio there.
            try p.restartAudio(at);
            switch (l.then) {
                .playing => p.play(),
                .paused => p.to(.{ .paused = at }),
            }
        },
        .playing => if (p.audio_done and p.video.finished()) {
            p.to(.ended);
        },
        .paused, .ended => {},
    }
    if (p.state != .landing) try p.fill();
}

fn to(p: *Player, s: State) void {
    log.debug("{t} → {t} (position {d} ms)", .{ p.state, s, @divTrunc(p.position(), std.time.ns_per_ms) });
    p.state = s;
}

fn play(p: *Player) void {
    p.to(.playing);
    for (p.outs.items) |o| o.stream.start();
    p.video.follow(p.clock());
}

/// Drop all queued audio and decode from media time `at` on.
fn restartAudio(p: *Player, at: i64) !void {
    try p.adec.seek(@max(0, at - p.pts_offset));
    for (p.outs.items) |o| o.reset();
    p.chunk = &.{};
    p.audio_done = false;
    p.audio_from = at;
}

/// Decode and distribute: a chunk goes to every output; the next is decoded once all
/// have taken it (so the slowest output's ring paces decoding).
fn fill(p: *Player) !void {
    const rate: i64 = p.master().stream.format.rate;
    const ch = p.master().stream.format.channels;
    while (!p.audio_done) {
        var all = true;
        for (p.outs.items) |o| if (!o.feed(p.chunk, p.chunk_pts)) {
            all = false;
        };
        if (!all) return;
        const c = try p.adec.next() orelse {
            if (!p.looping) {
                p.audio_done = true;
                return;
            }
            p.pts_offset += p.adec.durationNs();
            try p.adec.rewind();
            continue;
        };
        var samples = c.samples;
        var pts = c.pts_ns + p.pts_offset;
        if (pts < p.audio_from) {
            // Before the landing point: drop those samples.
            const skip: usize = @intCast(@min(samples.len / ch, @divTrunc((p.audio_from - pts) * rate, std.time.ns_per_s) + 1));
            samples = samples[skip * ch ..];
            pts += @intCast(@divTrunc(@as(i64, @intCast(skip)) * std.time.ns_per_s, rate));
        }
        p.chunk = samples;
        p.chunk_pts = pts;
        for (p.outs.items) |o| o.taken = 0;
    }
}

pub fn finished(p: *const Player) bool {
    return p.state == .ended;
}

pub fn paused(p: *const Player) bool {
    return switch (p.state) {
        .paused => true,
        .landing => |l| l.then == .paused,
        else => false,
    };
}

/// Media time on screen / in the ears now.
pub fn position(p: *Player) i64 {
    return switch (p.state) {
        .landing => |l| l.target,
        .paused => |at| at,
        .ended => p.duration(),
        .playing => mediaAt(p, @import("sys").time.monotonicNs()) orelse p.video.landed orelse 0,
    };
}

pub fn duration(p: *const Player) i64 {
    return p.adec.durationNs();
}

pub fn setPaused(p: *Player, on: bool) void {
    switch (p.state) {
        .playing => if (on) {
            const at = p.position();
            for (p.outs.items) |o| o.stream.pause();
            p.video.hold();
            p.to(.{ .paused = at });
        },
        .paused => if (!on) p.play(),
        .landing => |*l| l.then = if (on) .paused else .playing,
        .ended => {},
    }
}

pub const SeekMode = enum {
    /// Backward: keyframe at or before (instant); forward: exact (a keyframe landing
    /// could fall behind where we are).
    auto,
    /// Keyframe landings only: fast continuous seeking (drag, key repeat).
    scrub,
    exact,
};

/// Seek to media time `ns` (clamped to the stream). While a seek is still landing,
/// a new one replaces any pending one and runs as soon as it lands.
pub fn seek(p: *Player, ns: i64, mode: SeekMode) !void {
    const dur = p.duration();
    const t = std.math.clamp(ns, 0, if (dur > 0) dur - 1 else ns);
    const how: media.VideoSource.SeekMode = switch (mode) {
        .auto => if (t < p.position()) .keyframe else .exact,
        .scrub => .keyframe,
        .exact => .exact,
    };
    if (p.state == .landing and p.video.landed == null) {
        p.pending = .{ .t = t, .how = how };
        p.state.landing.target = t;
        return;
    }
    p.pending = null;
    const then: @FieldType(@FieldType(State, "landing"), "then") = if (p.paused()) .paused else .playing;
    for (p.outs.items) |o| {
        o.stream.pause();
        o.reset();
    }
    try p.video.seek(t, how);
    p.to(.{ .landing = .{ .target = t, .then = then } });
}

/// Linear volume, 0..2, on every output.
pub fn setVolume(p: *Player, v: f32) void {
    for (p.outs.items) |o| o.stream.gain = std.math.clamp(v, 0, 2);
}
