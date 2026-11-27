//! Playback with A/V sync: a video stream (any number of views), optional audio
//! (`Sound`), and one master clock.
//!
//! The clock's source is the audio when the file has it (what you hear is the
//! truth; video follows it) and the system monotonic clock when it doesn't. Both
//! sit behind the same state machine, so seeking, pausing and landing behave the
//! same for video-only files.
//!
//! A project (createProject) plays several video tracks — lanes, each a stream
//! with an off-screen view, fitted into one canvas, transparent where its track
//! has nothing — composited on the GPU into one layer (Compositor: each clip's
//! transform applied as it's shown), and its audio tracks mixed
//! (media.AudioMix). Every lane follows the one clock; a seek lands when every
//! lane has its frame.
const Player = @This();
/// A project's lanes keep 4 decoded frames each (not 8): a canvas-sized slot is
/// tens of MB at 4K, and a project may stack many tracks.
const project_ring = 4;

pub const Status = struct {
    pub const Phase = enum { landing, playing, paused, ended };
    phase: Phase = .landing,
    /// Where the playhead is (timeline time): what a seek lands on while it
    /// lands, the clock while playing, where it's paused, the end once ended.
    playhead: i64 = 0,
    /// The frame on screen (timeline time) — once it's one of the current
    /// position (not left from before a seek).
    frame: ?i64 = null,
    duration: i64 = 0,
};
const std = @import("std");
const sys = @import("sys");
const rt_mod = @import("root.zig");
const media = @import("media");
const Video = @import("Video.zig");
const VideoStream = @import("VideoStream.zig");
pub const Sound = @import("Sound.zig");
const log = std.log.scoped(.player);

rt: *rt_mod.Runtime,
/// The decoded video (shared by all views) and the view created with the Player:
/// a project's bottom track.
video: *VideoStream,
view: *Video,
/// A project's other video tracks, bottom → top above `video`.
upper: std.ArrayList(Lane) = .empty,
/// A project's picture: its lanes composited (`view` is the bottom lane, off-screen).
comp: ?*@import("Compositor.zig") = null,
/// Where lanes are created (a project).
lane_parent: ?struct { layer: *rt_mod.Layer, letterbox: ?@import("flex").Node, canvas: [2]u32, deep: bool, paths: [][]u8, mode: rt_mod.Mode, width: u32, height: u32 } = null,
/// The file's audio; null for video-only files.
sound: ?*Sound,
/// System clock source (no sound), set on every entry into `playing`: media time
/// `media` was at monotonic `at`.
system: ?struct { at: i64, media: i64 } = null,
looping: bool,
/// What plays (see `position`); owned.
list: media.EditList,
path: []const u8,
/// The file's audio and subtitle streams (labels for menus).
tracks: media.tracks.List,
/// Playback speed (both clock sources); see setSpeed.
speed: f32 = 1,
/// Unclocked: no clock — every vsync shows the newest decoded frame, so playback
/// runs as fast as decoding; the audio follows the video's measured rate (pitch
/// kept) and is re-synced when it drifts. See setUnclocked.
unclocked: bool = false,
/// The first audio output's options: a Sound opened again (another audio track,
/// a project whose audio comes back) plays where the first did.
output: OutputOptions = .{},
/// When the current landing began (monotonic ns): a landing to play doesn't wait
/// for its frame past `land_deadline_ns` — the clock starts at the target and
/// frames show as they come (the playhead never waits on decoding).
landing_since: i64 = 0,
/// The frame on screen when the last seek began: until a newer one is drawn it
/// says nothing about where playback is.
stale_drawn: ?i64 = null,
/// Where playback last started (media time): the position until the clock
/// answers (the audio starting up).
play_from: i64 = 0,
/// What the player tells the world — computed in one place (`publish`) at
/// every state change, seek and tick; everyone reads this, nobody derives.
status_: Status = .{},

/// The video's measured rate (media s per wall s) in unclocked mode, smoothed.
rate: f32 = 1,
rate_probe: ?struct { at: i64, pos: i64 } = null,
volume: f32 = 1,
/// A seek requested while the previous one is still landing: issued the moment it
/// lands (scrubbing shows every landing instead of none).
pending: ?struct { t: i64, how: media.VideoSource.SeekMode } = null,
/// Scrubbing: what to do after the drag ends (playing or paused, as before it
/// began). Scrub landings hold their frame — playing on between them made the
/// picture run forward and jump back to the next keyframe.
scrub_then: ?@FieldType(@FieldType(State, "landing"), "then") = null,
/// Scrubbing: the landing in flight is the exact refine of a keyframe landing
/// (the pointer rested long enough for it); a new scrub interrupts it at once.
refining: bool = false,
/// Scrubbing: the last scrub target (repeats of it are no-ops).
scrub_target: ?i64 = null,


state: State = .{ .landing = .{ .target = 0, .then = .playing } },

/// The playback state machine. Every transition is in `update` or a command below.
///
///   landing ──(video drew its first frame at the target: `landed`)──► playing | paused
///   playing ──setPaused(true)──► paused ──setPaused(false)──► playing
///   playing ──(audio (if any) and video both ended)──► ended
///   any ──seek(t)──► landing{t, then = playing or paused (kept)}
///
/// landing: video decodes to the target and holds there; audio is silent. Once the
///   landing frame is known, the clock starts exactly there (audio restarts at it,
///   or the system clock is anchored to it).
/// playing: the video follows the clock.
/// paused:  the video holds its last frame; audio is inactive; the clock is frozen.
pub const State = union(enum) {
    landing: struct { target: i64, then: enum { playing, paused } },
    playing,
    paused: i64,
    ended,
};

pub const OutputOptions = Sound.OutputOptions;

pub const Lane = struct { video: *VideoStream, view: *Video };

/// A project's audio track: what plays on it, its gain, muted or not.
pub const AudioTrack = struct { list: media.EditList, gain: f32 = 1, muted: bool = false };

pub const ProjectOptions = struct {
    /// The files tracks name (span.source indexes it).
    paths: []const []const u8,
    /// Video tracks, bottom → top (at least one; a track with nothing is all gap).
    /// All tracks (audio too) should have the project's length.
    video: []const media.EditList,
    audio: []const AudioTrack,
    canvas: [2]u32,
    /// A file is deeper than 8 bits (canvas slots keep it; else 8-bit: half
    /// the memory).
    deep: bool = true,
    width: u32,
    height: u32,
    mode: rt_mod.Mode = .desync,
    /// The cell the composited picture is letterboxed in.
    letterbox: @import("flex").Node,
    output: OutputOptions = .{},
    /// Each lane's clip transform at a time (asked every composite).
    transforms: @import("Compositor.zig").Transforms,
};

/// A project: its video tracks as stacked lanes, its audio tracks mixed (the
/// clock), one state machine. Starts landing at 0.
pub fn createProject(rt: *rt_mod.Runtime, parent: *rt_mod.Layer, o: ProjectOptions) !*Player {
    std.debug.assert(o.video.len > 0);
    try rt.players.ensureUnusedCapacity(rt.gpa, 1);
    const gpa = rt.gpa;
    const p = try gpa.create(Player);
    errdefer gpa.destroy(p);
    // A project may have no files yet (its lanes are all gap).
    const first: []const u8 = if (o.paths.len > 0) o.paths[0] else "";
    var tracks = if (o.paths.len > 0) try media.tracks.list(gpa, first) else media.tracks.none(gpa);
    errdefer tracks.deinit();
    const path = try gpa.dupe(u8, first);
    errdefer gpa.free(path);
    const paths = try gpa.alloc([]u8, o.paths.len);
    for (paths) |*x| x.* = &.{};
    errdefer {
        for (paths) |x| gpa.free(x);
        gpa.free(paths);
    }
    for (paths, o.paths) |*d, x| d.* = try gpa.dupe(u8, x);
    p.* = .{ .rt = rt, .video = undefined, .view = undefined, .sound = null, .looping = false, .path = path, .tracks = tracks, .list = try o.video[0].clone(gpa) };
    errdefer p.list.deinit(gpa);
    p.lane_parent = .{ .layer = parent, .letterbox = o.letterbox, .canvas = o.canvas, .deep = o.deep, .paths = paths, .mode = o.mode, .width = o.width, .height = o.height };
    p.video = try VideoStream.create(rt, parent.device, .{ .path = first, .looping = false, .free_running = false, .list = o.video[0], .paths = o.paths, .canvas = o.canvas, .deep = o.deep, .ring = project_ring });
    p.video.on_destroy = .{ .ctx = p, .f = videoGone };
    errdefer {
        p.video.on_destroy = null;
        p.video.destroy();
    }
    p.view = try Video.createOffscreen(p.video, .{ .width = o.canvas[0], .height = o.canvas[1] });
    const comp = try @import("Compositor.zig").create(rt, parent, o.letterbox, o.canvas, o.transforms);
    p.comp = comp;
    comp.on_destroy = .{ .ctx = p, .f = compositorGone };
    // A failure from here: the compositor goes (without calling back into `p`),
    // then the upper lanes; the bottom one goes with `p.video` above.
    errdefer {
        comp.on_destroy = null;
        comp.destroy();
        p.comp = null;
        while (p.upper.pop()) |l| l.view.destroy();
        p.upper.deinit(gpa);
    }
    try comp.addLane(p.view);
    for (o.video[1..]) |l| try p.addLane(l);
    p.output = o.output;
    try p.setAudioTracks(o.audio, o.output);
    rt.players.appendAssumeCapacity(p);
    return p;
}

/// A video lane on top (a project).
fn addLane(p: *Player, list: media.EditList) !void {
    const lp = p.lane_parent.?;
    const v = try VideoStream.create(p.rt, lp.layer.device, .{ .path = if (lp.paths.len > 0) lp.paths[0] else "", .looping = p.looping, .free_running = false, .list = list, .paths = @ptrCast(lp.paths), .canvas = lp.canvas, .deep = lp.deep, .ring = project_ring });
    errdefer v.destroy();
    const view = try Video.createOffscreen(v, .{ .width = lp.canvas[0], .height = lp.canvas[1] });
    // Listed only once the compositor has it (a failure leaves nothing dangling).
    try p.upper.ensureUnusedCapacity(p.rt.gpa, 1);
    try p.comp.?.addLane(view);
    p.upper.appendAssumeCapacity(.{ .video = v, .view = view });
}

fn hasMedia(list: media.EditList) bool {
    for (list.spans) |sp| if (!sp.isGap()) return true;
    return false;
}

/// The audio tracks (a project), replacing any: mixed into one Sound (the clock);
/// none: the system clock.
fn setAudioTracks(p: *Player, audio: []const AudioTrack, output: OutputOptions) !void {
    const lp = p.lane_parent.?;
    // Tracks with nothing but gaps sound like nothing: no lane (and no file to
    // open for them — a project may have none yet).
    var sounding: usize = 0;
    for (audio) |t| sounding += @intFromBool(hasMedia(t.list));
    if (sounding == 0) {
        if (p.sound) |s| s.close();
        p.sound = null;
        return;
    }
    const mix = try p.rt.gpa.create(media.AudioMix);
    mix.* = media.AudioMix.init(p.rt.gpa, .{}) catch |e| {
        p.rt.gpa.destroy(mix);
        return e;
    };
    errdefer {
        mix.deinit();
        p.rt.gpa.destroy(mix);
    }
    for (audio) |t| if (hasMedia(t.list)) {
        const lane = try mix.addLane(@ptrCast(lp.paths), t.list, p.looping);
        lane.gain = t.gain;
        lane.muted = t.muted;
    };
    // The outputs stay across edits (a new PipeWire stream each time would gap).
    if (p.sound) |s| {
        s.replaceMix(mix);
        return;
    }
    const s = try Sound.openMix(p.rt, mix, output);
    s.setVolume(p.volume);
    s.speed = p.speed;
    s.live = p.unclocked; // the landing that follows (re)starts it in that mode
    p.sound = s;
}

/// A project changed: these tracks (over these files — the old ones plus any
/// imported since) play from now on, landing at timeline time `at`.
pub fn setProject(p: *Player, paths: []const []const u8, video: []const media.EditList, audio: []const AudioTrack, at: i64) !void {
    std.debug.assert(video.len > 0 and p.lane_parent != null);
    const gpa = p.rt.gpa;
    if (paths.len != p.lane_parent.?.paths.len) {
        const own = try gpa.alloc([]u8, paths.len);
        for (own) |*x| x.* = &.{};
        errdefer {
            for (own) |x| gpa.free(x);
            gpa.free(own);
        }
        for (own, paths) |*d, x| d.* = try gpa.dupe(u8, x);
        try p.video.source.setPaths(paths);
        for (p.upper.items) |l| try l.video.source.setPaths(paths);
        for (p.lane_parent.?.paths) |x| gpa.free(x);
        gpa.free(p.lane_parent.?.paths);
        p.lane_parent.?.paths = own;
    }
    const list = try video[0].clone(gpa);
    errdefer list.deinit(gpa);
    // Lanes: as many as tracks (new ones on top, gone ones from the top).
    while (p.upper.items.len > video.len - 1) {
        const l = p.upper.pop().?;
        _ = p.comp.?.popLane();
        l.view.destroy(); // off-screen: the stream goes with its last view
    }
    p.comp.?.invalidate();
    try p.video.source.setEditList(video[0]);
    for (p.upper.items, video[1 .. 1 + p.upper.items.len]) |l, v| try l.video.source.setEditList(v);
    while (p.upper.items.len < video.len - 1) try p.addLane(video[p.upper.items.len + 1]);
    try p.setAudioTracks(audio, p.output);
    p.list.deinit(gpa);
    p.list = list;
    try p.landAt(at);
}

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
    /// The first audio output (the master clock), if the file has audio.
    output: OutputOptions = .{},
    /// Audio stream to play (container index; null = the best one).
    audio_track: ?u32 = null,
};

/// The Player lives as long as its video has views: destroying the Player, or the
/// last view's layer (or an ancestor / the window), destroys both.
pub fn create(rt: *rt_mod.Runtime, parent: *rt_mod.Layer, o: Options) !*Player {
    try rt.players.ensureUnusedCapacity(rt.gpa, 1);
    const p = try rt.gpa.create(Player);
    errdefer rt.gpa.destroy(p);
    var tracks = try media.tracks.list(rt.gpa, o.path);
    errdefer tracks.deinit();
    const path = try rt.gpa.dupe(u8, o.path);
    errdefer rt.gpa.free(path);
    p.* = .{ .rt = rt, .video = undefined, .view = undefined, .sound = null, .looping = o.looping, .path = path, .tracks = tracks, .list = undefined };
    p.video = try VideoStream.create(rt, parent.device, .{ .path = o.path, .looping = o.looping, .free_running = false });
    p.video.on_destroy = .{ .ctx = p, .f = videoGone };
    errdefer {
        p.video.on_destroy = null; // the errdefers above free the rest
        p.video.destroy();
    }
    // The whole file plays (the container's duration: one length for every stream).
    p.list = try media.EditList.whole(rt.gpa, p.video.durationNs());
    errdefer p.list.deinit(rt.gpa);
    p.output = o.output;
    p.sound = try Sound.open(rt, o.path, o.looping, p.list, o.output, o.audio_track);
    errdefer if (p.sound) |s| s.close();
    p.view = try p.video.addView(parent, .{ .x = o.x, .y = o.y, .width = o.width, .height = o.height, .layer_mode = o.mode, .letterbox = o.letterbox });
    rt.players.appendAssumeCapacity(p);
    return p;
}

pub fn destroy(p: *Player) void {
    // A project: the compositor's layer goes, and with it the lanes (compositorGone).
    if (p.comp) |c| return c.destroy();
    p.video.destroy(); // views, then the stream → videoGone
}

/// The compositor's layer went (destroyed, or its window): the lanes' off-screen
/// views go, the top ones first; the bottom one's stream takes the Player with it.
fn compositorGone(ctx: *anyopaque) void {
    const p: *Player = @ptrCast(@alignCast(ctx));
    p.comp = null;
    while (p.upper.pop()) |l| l.view.destroy();
    p.view.destroy(); // → its stream → videoGone (frees p)
}

/// A project: transforms changed (composite again on the next vsync).
pub fn invalidate(p: *Player) void {
    if (p.comp) |c| c.invalidate();
}

/// A project's view of its canvas (an infinite canvas): zoom about a window
/// point, pan by logical units, back to fitted. No-ops for a single file.
pub fn zoomAt(p: *Player, at: [2]f32, factor: f32) void {
    if (p.comp) |c| c.zoomAt(at, factor);
}
pub fn pan(p: *Player, d: [2]f32) void {
    if (p.comp) |c| c.pan(d);
}
pub fn fitView(p: *Player) void {
    if (p.comp) |c| c.fitView();
}

/// Where the picture is in the window (logical x, y, w, h).
pub fn placement(p: *const Player) ?[4]f32 {
    if (p.comp) |c| return c.placement();
    const pl = p.view.placement() orelse return null;
    return pl.rect;
}

/// Every lane has its first frame at the landing target: when (the bottom lane's).
fn landed(p: *const Player) ?i64 {
    for (p.upper.items) |l| if (l.video.landed == null) return null;
    return p.video.landed;
}

fn seekLanes(p: *Player, m: i64, how: media.VideoSource.SeekMode) !void {
    try p.video.seek(m, how);
    for (p.upper.items) |l| try l.video.seek(m, how);
}

/// Every lane reported its end since the last seek.
fn lanesEnded(p: *const Player) bool {
    for (p.upper.items) |l| if (!l.video.eof) return false;
    return p.video.eof;
}

fn lanesFinished(p: *const Player) bool {
    for (p.upper.items) |l| if (!l.video.finished()) return false;
    return p.video.finished();
}

fn videoGone(ctx: *anyopaque) void {
    const p: *Player = @ptrCast(@alignCast(ctx));
    const rt = p.rt;
    for (rt.players.items, 0..) |x, i| if (x == p) {
        _ = rt.players.swapRemove(i);
        break;
    };
    if (p.sound) |s| s.close();
    // Upper lanes are layers of the same parent: destroy() took them down first, or
    // the parent (window) is destroying them all.
    p.upper.deinit(rt.gpa);
    if (p.lane_parent) |lp| {
        for (lp.paths) |x| rt.gpa.free(x);
        rt.gpa.free(lp.paths);
    }
    p.list.deinit(rt.gpa);
    p.tracks.deinit();
    rt.gpa.free(p.path);
    rt.gpa.destroy(p);
}

/// Another audio output of the same playback (e.g. a second sink).
pub fn addAudioOutput(p: *Player, o: OutputOptions) !*Sound.Out {
    const s = p.sound orelse return error.NoAudio;
    return s.addOutput(o, p.state == .playing);
}

/// Another view of this player's video (another window, output, or place).
pub fn addView(p: *Player, parent: *rt_mod.Layer, o: Video.Options) !*Video {
    return p.video.addView(parent, o);
}

/// The master clock: media time at monotonic `t` while playing (the video holds
/// otherwise).
fn mediaAt(ctx: *anyopaque, t: i64) ?i64 {
    const p: *Player = @ptrCast(@alignCast(ctx));
    if (p.state != .playing) return null;
    if (p.unclocked) {
        // The newest decoded frame: the view draws it and culls everything older.
        const q = &p.view.queue;
        return if (q.len > 0) q.entries[q.len - 1].pts else p.view.last_drawn;
    }
    if (p.sound) |s| return s.mediaAt(t);
    const b = p.system.?;
    return b.media + @as(i64, @intFromFloat(@as(f64, @floatFromInt(t - b.at)) * p.speed));
}

fn clock(p: *Player) VideoStream.Clock {
    return .{ .ctx = p, .at = mediaAt };
}

/// Per tick, before videos: advance the state machine, keep the audio fed.
pub fn update(p: *Player) !void {
    if (p.sound) |s| s.pump();
    if (p.comp) |c| c.update();
    switch (p.state) {
        // Landed — or every lane ran out with nothing to show there (an empty
        // stretch): done landing all the same, else the next seek waits forever.
        .landing => |l| if (p.landed() orelse (if (p.lanesEnded() or p.landingLate(l.then == .playing)) l.target else null)) |at| if (p.pending) |next| {
            p.pending = null;
            p.refining = false;
            try p.seekLanes(next.t, next.how);
            log.debug("landed {d} ms, next seek {d} ms", .{ @divTrunc(at, std.time.ns_per_ms), @divTrunc(next.t, std.time.ns_per_ms) });
        } else if (p.scrub_then != null and !p.refining and at != l.target) {
            // Scrubbing and the keyframe is on screen with nothing newer asked:
            // refine to the exact frame under the pointer (interrupted by the next
            // scrub). The keyframe stays shown meanwhile.
            p.refining = true;
            try p.seekLanes(l.target, .exact);
            log.debug("scrub landed {d} ms, refining to {d} ms", .{ @divTrunc(at, std.time.ns_per_ms), @divTrunc(l.target, std.time.ns_per_ms) });
        } else {
            p.refining = false;
            // Video is on its first frame at the new position: the clock starts there.
            if (p.sound) |s| try s.restart(at);
            switch (l.then) {
                .playing => p.play(at),
                .paused => p.to(.{ .paused = at }),
            }
        },
        // Ended by the clock (the timeline's end) — or every source ran out.
        .playing => if ((!p.looping and p.mediaPosition() >= p.duration()) or ((p.sound == null or p.sound.?.done) and p.lanesFinished())) {
            p.to(.ended);
        } else if (p.unclocked) try p.followVideo(),
        .paused, .ended => {},
    }
    if (p.state != .landing) if (p.sound) |s| try s.fill();
    p.publish();
}

const land_deadline_ns = 250 * std.time.ns_per_ms;

/// Landing to play and no frame yet past the deadline (decoding behind, nothing
/// to show there): go on without it.
fn landingLate(p: *const Player, to_play: bool) bool {
    return to_play and sys.time.monotonicNs() - p.landing_since > land_deadline_ns;
}

fn to(p: *Player, s: State) void {
    if (s == .landing) {
        p.landing_since = sys.time.monotonicNs();
        p.stale_drawn = p.view.last_drawn;
        // The deadline is a moment to act on: the loop comes back for it.
        p.rt.loop.wakeAt(p.landing_since + land_deadline_ns + 1);
    }
    defer p.publish();
    log.debug("{t} → {t} (position {d} ms)", .{ p.state, s, @divTrunc(p.position(), std.time.ns_per_ms) });
    p.state = s;
}

/// Enter `playing` with media time `at` on screen now.
fn play(p: *Player, at: i64) void {
    p.play_from = at;
    if (p.sound) |s| s.start() else p.system = .{ .at = sys.time.monotonicNs(), .media = at };
    p.to(.playing);
    p.video.follow(p.clock());
    for (p.upper.items) |l| l.video.follow(p.clock());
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

/// Timeline time (ns) on screen / in the ears now.
///
/// What plays is an edit list (`list`: spans of the file end to end; the whole
/// file by default), on a timeline from 0. Looping, decoding goes on past the end
/// with increasing timestamps (media time: the clocks stay continuous, joins and
/// loops have no gap). Everything the player exposes — position, the frame shown,
/// seek targets — is timeline time within a pass; media time stays inside.
/// The playhead (the published status's).
pub fn position(p: *const Player) i64 {
    return p.status_.playhead;
}

/// Media time → timeline time (within a pass).
pub fn fileTime(p: *const Player, media_ns: i64) i64 {
    const dur = p.duration();
    return if (dur > 0) @mod(media_ns, dur) else media_ns;
}

/// The player's published status (see `Status`).
pub fn status(p: *const Player) Status {
    return p.status_;
}

/// The frame on screen (timeline time), once it's of the current position.
pub fn shown(p: *const Player) ?i64 {
    return p.status_.frame;
}

/// Compute the status: the one place the player's state becomes what others see.
fn publish(p: *Player) void {
    const dur = p.duration();
    var st: Status = .{ .duration = dur };
    switch (p.state) {
        .landing => |l| {
            st.phase = .landing;
            st.playhead = p.fileTime(l.target);
        },
        .paused => |at| {
            st.phase = .paused;
            st.playhead = p.fileTime(at);
        },
        .ended => {
            st.phase = .ended;
            st.playhead = dur;
        },
        .playing => {
            st.phase = .playing;
            st.playhead = std.math.clamp(p.fileTime(p.mediaPosition()), 0, dur);
            // The end is a moment to act on: the loop comes back for it.
            if (!p.looping and st.playhead < dur) p.rt.loop.wakeAt(sys.time.monotonicNs() + (dur - st.playhead) + 1);
        },
    }
    if (p.state != .landing) if (p.view.last_drawn) |t| {
        const fresh = if (p.stale_drawn) |old| old != t else true;
        if (fresh) st.frame = p.fileTime(t);
    };
    p.status_ = st;
}

/// Timeline time → the file's time (where in the source it plays).
pub fn sourceAt(p: *const Player, t: i64) i64 {
    return p.list.locate(t).source;
}

/// Play `spans` of the file (the timeline changes: durations, positions, seeks
/// are in it from now on), landing at timeline time `at`. No gaps at its joins
/// (media.VideoSource prerolls each next span).
pub fn setEditList(p: *Player, spans: []const media.EditList.Span, at: i64) !void {
    const list = try media.EditList.init(p.rt.gpa, spans);
    errdefer list.deinit(p.rt.gpa);
    try p.video.source.setEditList(list);
    if (p.sound) |s| try s.setEditList(list);
    p.list.deinit(p.rt.gpa);
    p.list = list;
    try p.landAt(at);
}

/// A landing at `at` in the timeline's first pass (media time restarts there);
/// whatever was in flight is moot.
fn landAt(p: *Player, at: i64) !void {
    const then: @FieldType(@FieldType(State, "landing"), "then") = if (p.paused()) .paused else .playing;
    const t = std.math.clamp(at, 0, p.list.total - 1);
    p.pending = null;
    p.refining = false;
    p.scrub_then = null;
    p.scrub_target = null;
    if (p.sound) |snd| snd.stop();
    try p.seekLanes(t, .exact);
    p.to(.{ .landing = .{ .target = t, .then = then } });
}

/// The whole file again.
pub fn clearEditList(p: *Player, at: i64) !void {
    try p.setEditList(&.{.{ .in = 0, .out = @max(1, p.video.durationNs()) }}, at);
}

/// Loop on/off, any time: seamless (the decoders rewind and decode on; no seek).
pub fn setLooping(p: *Player, on: bool) !void {
    p.looping = on;
    p.video.source.looping.store(on, .release);
    for (p.upper.items) |l| l.video.source.looping.store(on, .release);
    if (p.sound) |s| s.setLooping(on);
    // Already ended (both decoders stopped): start over.
    if (on and p.state == .ended) try p.seek(0, .exact);
}

fn mediaPosition(p: *Player) i64 {
    return switch (p.state) {
        .landing => |l| l.target,
        .paused => |at| at,
        .ended => p.duration(),
        // Unclocked, the clock is the newest decoded frame; what's on screen is the
        // last drawn one.
        .playing => if (p.unclocked) p.view.last_drawn orelse p.video.landed orelse p.play_from else mediaAt(p, sys.time.monotonicNs()) orelse p.play_from,
    };
}

/// The last `out.len` samples heard (mono, the first output), for analysis
/// (a spectrum); false when there's no audio or not enough heard yet.
pub fn heardSamples(p: *const Player, out: []f32) bool {
    const s = p.sound orelse return false;
    if (s.outs.items.len == 0) return false;
    return s.outs.items[0].stream.recent(sys.time.monotonicNs(), out);
}

/// The timeline's length (the whole file's by default).
pub fn duration(p: *const Player) i64 {
    return p.list.total;
}

pub fn setPaused(p: *Player, on: bool) void {
    switch (p.state) {
        .playing => if (on) {
            const at = p.mediaPosition(); // media time, like every state's
            if (p.sound) |s| s.pause();
            p.video.hold();
            for (p.upper.items) |l| l.video.hold();
            p.to(.{ .paused = at });
        },
        .paused => |at| if (!on) p.play(at),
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
    // In media time: this pass of the loop (0 unless it has looped).
    const raw = if (p.state == .ended) 0 else p.mediaPosition();
    const m = raw - p.fileTime(raw) + t;
    const how: media.VideoSource.SeekMode = switch (mode) {
        .auto => if (t < p.position()) .keyframe else .exact,
        .scrub => .keyframe,
        .exact => .exact,
    };
    // A scrub to where we're already landing (the pointer held still: drags
    // report every frame) changes nothing — and mustn't cancel the exact refine.
    // Tracked for the whole drag: once the refine settles (paused there), the
    // same report must not start over from the keyframe.
    if (mode == .scrub and p.scrub_then != null and p.scrub_target == t) return;
    p.scrub_target = if (mode == .scrub) t else null;
    const Then = @FieldType(@FieldType(State, "landing"), "then");
    // Entering a scrub: remember where playback goes after it.
    if (mode == .scrub and p.scrub_then == null) p.scrub_then = switch (p.state) {
        .landing => |l| l.then,
        .paused => .paused,
        else => .playing,
    };
    const then: Then = if (mode == .scrub) .paused else if (p.scrub_then) |st| st else if (p.paused()) .paused else .playing;
    if (mode != .scrub) p.scrub_then = null;
    if (p.state == .landing and p.landed() == null and !p.refining) {
        p.pending = .{ .t = m, .how = how };
        p.state.landing.target = m;
        p.state.landing.then = then;
        p.publish();
        return;
    }
    p.pending = null;
    p.refining = false;
    if (p.sound) |s| s.stop();
    try p.seekLanes(m, how);
    p.to(.{ .landing = .{ .target = m, .then = then } });
}

/// Linear volume, 0..2, on every output (kept across audio track switches).
pub fn setVolume(p: *Player, v: f32) void {
    p.volume = std.math.clamp(v, 0, 2);
    if (p.sound) |s| s.setVolume(p.volume);
}

/// Playback speed, `media.Tempo.min_speed`..`max_speed` (audio pitch is kept). The
/// clock continues from the current position at the new rate.
pub fn setSpeed(p: *Player, speed: f32) !void {
    const r = std.math.clamp(speed, media.Tempo.min_speed, media.Tempo.max_speed);
    if (r == p.speed) return;
    switch (p.state) {
        .playing => {
            const at = p.mediaPosition();
            p.speed = r;
            if (p.sound) |s| {
                s.stop();
                try s.setSpeed(r, at);
                s.start();
            } else p.system = .{ .at = sys.time.monotonicNs(), .media = at };
        },
        .paused => |at| {
            p.speed = r;
            if (p.sound) |s| try s.setSpeed(r, at);
        },
        // The landing restarts the audio with the speed set here.
        .landing, .ended => {
            p.speed = r;
            if (p.sound) |s| s.speed = r;
        },
    }
    log.debug("speed {d}", .{r});
}

/// Unclocked mode on/off (see `unclocked`). Off returns to `speed` on the clock.
pub fn setUnclocked(p: *Player, on: bool) !void {
    if (on == p.unclocked) return;
    const at = p.mediaPosition();
    p.unclocked = on;
    p.rate = 1;
    p.rate_probe = null;
    if (p.sound) |s| {
        const playing = p.state == .playing;
        if (playing) s.stop();
        if (!on) s.speed = p.speed;
        try s.setLive(on, at);
        if (playing) s.start();
    }
    if (!on and p.state == .playing and p.sound == null) p.system = .{ .at = sys.time.monotonicNs(), .media = at };
    log.debug("unclocked {}", .{on});
}

/// Unclocked, per tick: measure the video's rate, have the audio follow it, and
/// re-sync the audio if it drifted (it can't keep up past the stretcher's range).
fn followVideo(p: *Player) !void {
    const now = sys.time.monotonicNs();
    const pos = p.view.last_drawn orelse return;
    const probe = p.rate_probe orelse {
        p.rate_probe = .{ .at = now, .pos = pos };
        return;
    };
    const dt = now - probe.at;
    if (dt < 200 * std.time.ns_per_ms) return;
    const measured: f32 = @floatCast(@as(f64, @floatFromInt(pos - probe.pos)) / @as(f64, @floatFromInt(dt)));
    p.rate = std.math.clamp(p.rate * 0.6 + measured * 0.4, media.Tempo.live_min, media.Tempo.live_max);
    p.rate_probe = .{ .at = now, .pos = pos };
    const s = p.sound orelse return;
    try s.setLiveSpeed(p.rate);
    const heard = s.mediaAt(now) orelse return;
    if (@abs(heard - pos) > 400 * std.time.ns_per_ms) {
        s.stop();
        try s.restart(pos);
        s.start();
        log.debug("unclocked: audio re-synced ({d} ms off)", .{@divTrunc(heard - pos, std.time.ns_per_ms)});
    }
}

/// The audio stream playing (container index), or null without audio.
pub fn audioTrack(p: *const Player) ?u32 {
    return if (p.sound) |s| s.track() else null;
}

/// Switch to another audio stream of the file, continuing at the current position.
pub fn setAudioTrack(p: *Player, index: u32) !void {
    if (p.audioTrack() == index) return;
    const old = p.sound;
    const at = p.mediaPosition();
    const s = (try Sound.open(p.rt, p.path, p.looping, p.list, p.output, index)) orelse return error.NoAudio;
    errdefer s.close();
    s.speed = p.speed;
    s.live = p.unclocked; // unclocked: it follows the video's rate (followVideo)
    s.setVolume(p.volume);
    switch (p.state) {
        .playing => {
            try s.restart(at);
            s.start();
        },
        .paused => try s.restart(at),
        .landing, .ended => {}, // the landing (re)starts it
    }
    if (old) |o| o.close();
    p.sound = s;
    log.debug("audio track {d}", .{index});
}
