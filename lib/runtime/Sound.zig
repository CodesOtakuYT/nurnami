//! A Player's audio: decoded once, fanned out to any number of outputs (PipeWire
//! streams, each optionally on a specific sink). Each output keeps its own read
//! position into the current decoded chunk and its own anchors (stream frame ↔
//! media time), so its clock maps to media time; the first output is the master.
//! A file without audio has no Sound (the Player then clocks off the system).
const Sound = @This();
const std = @import("std");
const rt_mod = @import("root.zig");
const media = @import("media");
const audio = @import("audio");

rt: *rt_mod.Runtime,
/// One file's decoder (null for a project's mix).
adec: ?*media.AudioDecoder,
/// Heap-allocated: PipeWire listeners hold their address.
outs: std.ArrayList(*Out) = .empty,
/// The decoded chunk being distributed (valid until the next decode) and its media
/// time; every output takes all of it before the next chunk is decoded.
chunk: []const f32 = &.{},
chunk_pts: i64 = 0,
/// What's heard, in timeline time: one file's edit list (spans, trims, silence
/// in gaps, loops), or a project's audio tracks mixed (owned).
src: union(enum) {
    file: media.AudioPlayback,
    mix: *media.AudioMix,
},
done: bool = false,
/// Playback speed; ≠ 1 routes decoded audio through `tempo` (pitch kept). Media
/// time per output frame is `speed / rate`; anchors carry it.
speed: f32 = 1,
chunk_speed: f32 = 1,
tempo: ?*media.Tempo = null,
tempo_flushed: bool = false,
/// Follow a speed that changes continuously (`setLiveSpeed`, no restarts): the
/// unclocked mode, where video leads and audio follows.
live: bool = false,

pub const OutputOptions = struct {
    /// PipeWire node name/serial to play on (null = the default sink, follows it).
    target: ?[:0]const u8 = null,
    /// PipeWire node latency (frames at 48 kHz).
    latency_frames: u32 = 1024,
};

/// One audio output: a PipeWire stream fed from the shared decode.
pub const Out = struct {
    stream: audio.Stream,
    /// Frames of the current chunk already pushed into this stream.
    taken: usize = 0,
    /// Anchors: stream frame index ↔ media time of that frame, recorded only where
    /// media time is discontinuous with the previous anchor (start, loop, gaps).
    anchors: [64]struct { frame: u64, media_ns: i64, speed: f32 } = undefined,
    anchor_count: u64 = 0,

    /// Media time audible on this output at monotonic `t`.
    pub fn mediaAt(o: *const Out, t: i64) ?i64 {
        if (o.anchor_count == 0) return null;
        const cl = o.stream.clockAt(t) orelse return null;
        var i = o.anchor_count;
        const oldest = if (o.anchor_count > o.anchors.len) o.anchor_count - o.anchors.len else 0;
        while (i > oldest) {
            i -= 1;
            const a = o.anchors[i % o.anchors.len];
            const af: i64 = @intCast(a.frame);
            if (af <= cl.heard) return a.media_ns + @as(i64, @intFromFloat(@as(f64, @floatFromInt(@divTrunc((cl.heard - af) * std.time.ns_per_s, cl.rate))) * a.speed));
        }
        return null;
    }

    fn reset(o: *Out) void {
        o.stream.clear();
        o.taken = 0;
        o.anchor_count = 0;
    }

    /// Push the rest of `chunk` (media time `pts` at its start, `speed` media-seconds
    /// per output second); false if it didn't fit.
    fn feed(o: *Out, chunk: []const f32, pts: i64, speed: f32) bool {
        const rate = o.stream.format.rate;
        const ch = o.stream.format.channels;
        while (o.taken * ch < chunk.len) {
            const at = o.stream.write;
            const media_ns = pts + @as(i64, @intFromFloat(@as(f64, @floatFromInt(@divTrunc(o.taken * std.time.ns_per_s, rate))) * speed));
            const n = o.stream.push(chunk[o.taken * ch ..]);
            if (n == 0) return false;
            const contiguous = if (o.anchor_count == 0) false else blk: {
                const last = o.anchors[(o.anchor_count - 1) % o.anchors.len];
                const expected = last.media_ns + @as(i64, @intFromFloat(@as(f64, @floatFromInt(@divTrunc((at - last.frame) * std.time.ns_per_s, rate))) * last.speed));
                break :blk last.speed == speed and @abs(expected - media_ns) < std.time.ns_per_ms;
            };
            if (!contiguous) {
                o.anchors[o.anchor_count % o.anchors.len] = .{ .frame = at, .media_ns = media_ns, .speed = speed };
                o.anchor_count += 1;
            }
            o.taken += n;
        }
        return true;
    }
};

/// The file's audio with one output, or null when the file has no audio track.
/// `track`: container stream index (null = the best audio stream).
pub fn open(rt: *rt_mod.Runtime, path: []const u8, looping: bool, list: media.EditList, first: OutputOptions, stream: ?u32) !?*Sound {
    const adec = media.AudioDecoder.open(rt.gpa, path, .{}, stream) catch |e| switch (e) {
        error.NoAudioStream => return null,
        else => return e,
    };
    errdefer adec.close();
    const s = try rt.gpa.create(Sound);
    errdefer rt.gpa.destroy(s);
    s.* = .{ .rt = rt, .adec = adec, .src = .{ .file = try media.AudioPlayback.init(rt.gpa, adec, list, looping) } };
    errdefer s.src.file.deinit();
    _ = try s.addOutput(first, false);
    return s;
}

pub fn close(s: *Sound) void {
    for (s.outs.items) |o| {
        o.stream.deinit();
        s.rt.gpa.destroy(o);
    }
    s.outs.deinit(s.rt.gpa);
    if (s.tempo) |t| t.deinit();
    switch (s.src) {
        .file => |*f| f.deinit(),
        .mix => |m| {
            m.deinit();
            s.rt.gpa.destroy(m);
        },
    }
    if (s.adec) |a| a.close();
    s.rt.gpa.destroy(s);
}

/// A project's audio: `mix` (taken over: closed with the Sound), one output.
pub fn openMix(rt: *rt_mod.Runtime, mix: *media.AudioMix, first: OutputOptions) !*Sound {
    const s = try rt.gpa.create(Sound);
    errdefer rt.gpa.destroy(s);
    s.* = .{ .rt = rt, .adec = null, .src = .{ .mix = mix } };
    _ = try s.addOutput(first, false);
    return s;
}

/// A project changed: its new mix (taken over) replaces the old one; outputs stay
/// (restart after).
pub fn replaceMix(s: *Sound, mix: *media.AudioMix) void {
    const old = s.src.mix;
    old.deinit();
    s.rt.gpa.destroy(old);
    s.src = .{ .mix = mix };
}

pub fn setLooping(s: *Sound, on: bool) void {
    switch (s.src) {
        .file => |*f| f.looping = on,
        .mix => |m| m.setLooping(on),
    }
}

/// Another output of the same audio (e.g. a second sink); joins at the next chunk.
pub fn addOutput(s: *Sound, o: OutputOptions, playing: bool) !*Out {
    const rt = s.rt;
    try s.outs.ensureUnusedCapacity(rt.gpa, 1);
    const out = try rt.gpa.create(Out);
    errdefer rt.gpa.destroy(out);
    out.* = .{ .stream = undefined };
    // 0.5 s of queued audio ahead of the device.
    try out.stream.init(rt.gpa, try rt.audioBackend(), .{ .name = "nurnami", .ring_frames = 24000, .latency_frames = o.latency_frames, .target = o.target });
    errdefer out.stream.deinit();
    out.taken = s.chunk.len / out.stream.format.channels;
    if (playing) out.stream.start();
    s.outs.appendAssumeCapacity(out);
    return out;
}

/// The master output (its clock drives the video).
pub fn master(s: *const Sound) *Out {
    return s.outs.items[0];
}

pub fn mediaAt(s: *const Sound, t: i64) ?i64 {
    return s.master().mediaAt(t);
}

pub fn start(s: *Sound) void {
    for (s.outs.items) |o| o.stream.start();
}

pub fn pause(s: *Sound) void {
    for (s.outs.items) |o| o.stream.pause();
}

/// Seek began: silence, drop everything queued.
pub fn stop(s: *Sound) void {
    for (s.outs.items) |o| {
        o.stream.pause();
        o.reset();
    }
}

/// Play `list` from now on (the caller restarts at a time in it).
pub fn setEditList(s: *Sound, list: media.EditList) !void {
    try s.src.file.setList(list);
}

/// Decode from timeline time `at` on (after a seek landed there, or a speed change).
pub fn restart(s: *Sound, at: i64) !void {
    switch (s.src) {
        .file => |*f| try f.restart(at),
        .mix => |m| try m.restart(at),
    }
    for (s.outs.items) |o| o.reset();
    s.chunk = &.{};
    s.done = false;
    for (s.outs.items) |o| o.stream.finished = false;
    // A fresh stretcher: the old one holds audio from before `at`.
    if (s.tempo) |t| t.deinit();
    s.tempo = null;
    s.tempo_flushed = false;
    if (s.live) {
        s.tempo = try media.Tempo.init(s.rt.gpa, s.master().stream.format.rate, s.master().stream.format.channels, s.speed, .live);
    } else if (s.speed != 1) s.tempo = try media.Tempo.init(s.rt.gpa, s.master().stream.format.rate, s.master().stream.format.channels, s.speed, .fixed);
}

/// Change speed; takes effect from `at` (the caller stopped the outputs and starts
/// them again after: queued audio at the old speed is dropped).
pub fn setSpeed(s: *Sound, speed: f32, at: i64) !void {
    s.speed = speed;
    try s.restart(at);
}

/// Enter/leave live speed (takes effect from `at`; caller stops/starts outputs).
pub fn setLive(s: *Sound, on: bool, at: i64) !void {
    s.live = on;
    try s.restart(at);
}

/// Live mode: follow `speed` now (clamped to the live range); no gap.
pub fn setLiveSpeed(s: *Sound, speed: f32) !void {
    std.debug.assert(s.live);
    s.speed = std.math.clamp(speed, media.Tempo.live_min, media.Tempo.live_max);
    try s.tempo.?.setSpeed(s.speed);
}

/// The next chunk to distribute (media-time stamped, speed applied), or null at the
/// end of a non-looping stream.
fn nextChunk(s: *Sound) !?media.AudioDecoder.Chunk {
    const t = s.tempo orelse return s.decodeTrimmed();
    while (true) {
        if (try t.pull()) |ch| return ch;
        if (s.tempo_flushed) return null;
        if (try s.decodeTrimmed()) |ch| try t.push(ch.samples, ch.pts_ns) else {
            try t.flush();
            s.tempo_flushed = true;
        }
    }
}

/// Decoded audio in timeline time (media.AudioPlayback).
fn decodeTrimmed(s: *Sound) !?media.AudioDecoder.Chunk {
    return switch (s.src) {
        .file => |*f| f.next(),
        .mix => |m| m.next(),
    };
}

/// Run the outputs' virtual devices (headless; see audio.Stream.pump).
pub fn pump(s: *Sound) void {
    for (s.outs.items) |o| o.stream.pump();
}

/// Decode and distribute: a chunk goes to every output; the next is decoded once all
/// have taken it (so the slowest output's ring paces decoding).
pub fn fill(s: *Sound) !void {
    while (!s.done) {
        var all = true;
        for (s.outs.items) |o| if (!o.feed(s.chunk, s.chunk_pts, s.chunk_speed)) {
            all = false;
        };
        if (!all) return;
        const c = try s.nextChunk() orelse {
            s.done = true;
            // Nothing more comes: once played out, time goes on in silence.
            for (s.outs.items) |o| o.stream.finished = true;
            return;
        };
        s.chunk = c.samples;
        s.chunk_pts = c.pts_ns;
        s.chunk_speed = if (s.tempo) |t| t.speed else 1;
        for (s.outs.items) |o| o.taken = 0;
    }
}

/// The track being played (container stream index).
pub fn track(s: *const Sound) ?u32 {
    return if (s.adec) |a| @intCast(a.stream) else null;
}

pub fn setVolume(s: *Sound, v: f32) void {
    for (s.outs.items) |o| o.stream.gain = std.math.clamp(v, 0, 2);
}
