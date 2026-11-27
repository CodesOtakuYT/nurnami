//! A multi-track project: sources (files), and tracks of clips placed freely in
//! time (gaps are black / silence). Video tracks stack — a higher track is drawn
//! over the ones below — and audio tracks mix.
//!
//! Every change is an `Edit` through `apply`, validated first (refused edits
//! change nothing). Clips on a track never overlap (an edit that would is
//! refused: error.Overlap); clips keep stable ids across edits, so selections and
//! views can hold them. Each applied edit snapshots the tracks for undo; a new
//! edit drops redo.
//!
//! Times: timeline ns from 0; source ns are presentation times in a clip's file.
const Project = @This();
const std = @import("std");

pub const SourceId = u32;
pub const ClipId = u64;

pub const Kind = enum { video, audio };

/// A file, or a text (its `path` the words, `text` its style; no audio, any
/// length).
pub const Source = struct {
    path: []u8,
    duration: i64,
    has_video: bool,
    has_audio: bool,
    text: ?TextStyle = null,
    shape: ?ShapeStyle = null,
    /// Taken out of the media bin (with its clips; undoable): kept so ids stay.
    removed: bool = false,

    /// A picture drawn by the editor (a title, a shape), not a file.
    pub fn drawn(s: Source) bool {
        return s.text != null or s.shape != null;
    }
};

pub const ShapeKind = enum { rect, ellipse, line, arrow };

/// A vector shape: its kind, its size (fractions of the canvas: width of the
/// canvas width, height of the canvas height; a line or an arrow goes across
/// its width), fill and stroke (sRGB, straight alpha; stroke width a fraction
/// of the canvas height; 0: none), corner radius (a rectangle's, a fraction of
/// its shorter side, 0 … 0.5). Drawn centred in the canvas: its place, look
/// and motion are the clip's transform and keys.
pub const ShapeStyle = struct {
    kind: ShapeKind = .rect,
    w: f32 = 0.3,
    h: f32 = 0.2,
    fill: [4]f32 = .{ 0.98, 0.56, 0.12, 1 },
    stroke: [4]f32 = .{ 1, 1, 1, 1 },
    stroke_w: f32 = 0,
    radius: f32 = 0,

    pub fn valid(s: ShapeStyle) bool {
        return s.w > 0 and s.w <= 4 and s.h > 0 and s.h <= 4 and s.stroke_w >= 0 and s.stroke_w <= 0.5 and s.radius >= 0 and s.radius <= 0.5;
    }
};

/// How a text clip's words look: size (a fraction of the canvas height), colour
/// (sRGB, straight alpha), a dark box behind them (its opacity; 0: none).
pub const TextStyle = struct {
    size: f32 = 0.08,
    color: [4]f32 = .{ 1, 1, 1, 1 },
    box: f32 = 0,
};

/// How long a text can be placed for (it has no footage limit).
pub const text_duration: i64 = 3600 * std.time.ns_per_s;

/// How a clip appears: where its picture sits in the canvas (centre offset in
/// canvas fractions, scale — 1 is fitted —, rotation in degrees clockwise about
/// the canvas centre, opacity), its look (brightness in stops, contrast,
/// saturation, colour temperature), fades in / out (seconds: opacity, and gain
/// for audio), and a cross-dissolve into the clip right after it on its track
/// (seconds, centred on the cut; needs as much unused footage on both sides).
pub const Transform = struct {
    x: f32 = 0,
    y: f32 = 0,
    scale: f32 = 1,
    rotation: f32 = 0,
    /// Width and height factors on top of `scale` (a shape dragged by one side).
    stretch_x: f32 = 1,
    stretch_y: f32 = 1,
    opacity: f32 = 1,
    brightness: f32 = 0,
    contrast: f32 = 1,
    saturation: f32 = 1,
    temperature: f32 = 0,
    fade_in: f32 = 0,
    fade_out: f32 = 0,
    dissolve: f32 = 0,
    /// Blur radius, a fraction of the canvas height (0: sharp).
    blur: f32 = 0,
    /// A focus region (canvas fractions about the centre; off while its width is
    /// 0): inside stays as is; outside is blurred by `focus_blur` and darkened
    /// by `focus_dim`, over a soft edge `focus_feather` wide; `focus_round` 0 is
    /// a rectangle, 1 an ellipse.
    focus_x: f32 = 0,
    focus_y: f32 = 0,
    focus_w: f32 = 0,
    focus_h: f32 = 0,
    focus_feather: f32 = 0.05,
    focus_round: f32 = 1,
    focus_dim: f32 = 0.6,
    focus_blur: f32 = 0.01,

    pub fn valid(t: Transform) bool {
        return t.scale > 0.01 and t.scale <= 8 and t.stretch_x >= 0.01 and t.stretch_x <= 50 and t.stretch_y >= 0.01 and t.stretch_y <= 50 and t.opacity >= 0 and t.opacity <= 1 and @abs(t.x) <= 4 and @abs(t.y) <= 4 and @abs(t.rotation) <= 3600 and
            @abs(t.brightness) <= 4 and t.contrast >= 0 and t.contrast <= 4 and t.saturation >= 0 and t.saturation <= 4 and @abs(t.temperature) <= 1 and
            t.fade_in >= 0 and t.fade_out >= 0 and t.dissolve >= 0 and t.fade_in <= 600 and t.fade_out <= 600 and t.dissolve <= 30 and
            t.blur >= 0 and t.blur <= 0.2 and t.focus_blur >= 0 and t.focus_blur <= 0.2 and t.focus_w >= 0 and t.focus_h >= 0 and
            t.focus_feather >= 0 and t.focus_dim >= 0 and t.focus_dim <= 1 and t.focus_round >= 0 and t.focus_round <= 1;
    }
};

/// The fields keyframes animate (the timing ones — fades, dissolve — stay the
/// clip's).
pub const animated = [_][]const u8{ "x", "y", "scale", "rotation", "opacity", "brightness", "contrast", "saturation", "temperature", "blur", "focus_x", "focus_y", "focus_w", "focus_h", "focus_feather", "focus_round", "focus_dim", "focus_blur", "stretch_x", "stretch_y" };

/// How a keyframe goes on to the next: a Catmull-Rom spline through its
/// neighbours, a straight line, or holding until the next.
pub const Ease = enum(u8) { spline, linear, hold };

pub const Key = struct {
    /// Source time (ns): keys stay on their footage when the clip is trimmed.
    t: i64,
    xf: Transform,
    ease: Ease = .spline,
    /// Which animated properties this key sets (bit i: `animated[i]`); the
    /// others pass through it. All: a key of the whole picture.
    mask: u32 = all_fields,

    pub fn sets(k: Key, fi: usize) bool {
        return k.mask & (@as(u32, 1) << @intCast(fi)) != 0;
    }
};

/// Every animated property's bit.
pub const all_fields: u32 = (@as(u32, 1) << animated.len) - 1;

/// The index of property `name` in `animated`.
pub fn fieldIndex(comptime name: []const u8) usize {
    inline for (animated, 0..) |f, i| if (comptime std.mem.eql(u8, f, name)) return i;
    @compileError("not an animated property: " ++ name);
}

/// A named point on the timeline (a beat, a cue, a note to come back to).
pub const Marker = struct {
    /// Timeline time (ns).
    t: i64,
    label: [32]u8 = @splat(0),
    /// One of the palette's colours (the interface picks the colours).
    color: u8 = 0,

    pub fn name(m: *const Marker) []const u8 {
        return std.mem.sliceTo(&m.label, 0);
    }

    pub fn named(t: i64, text: []const u8, color: u8) Marker {
        var m: Marker = .{ .t = t, .color = color };
        const n = @min(text.len, m.label.len - 1);
        @memcpy(m.label[0..n], text[0..n]);
        return m;
    }
};

/// The project's markers, by time (inline: snapshots copy them by value).
pub const Markers = struct {
    pub const max = 256;
    n: u16 = 0,
    items: [max]Marker = undefined,

    pub fn slice(m: *const Markers) []const Marker {
        return m.items[0..m.n];
    }

    /// The marker within `tol` of `t`, if any.
    pub fn find(m: *const Markers, t: i64, tol: i64) ?usize {
        for (m.slice(), 0..) |x, i| if (@abs(x.t - t) <= tol) return i;
        return null;
    }

    /// Add (or replace the one within `tol`), kept in time order. False if full.
    pub fn put(m: *Markers, x: Marker, tol: i64) bool {
        if (m.find(x.t, tol)) |i| {
            m.items[i] = x;
            return true;
        }
        if (m.n == max) return false;
        var i: usize = m.n;
        while (i > 0 and m.items[i - 1].t > x.t) : (i -= 1) m.items[i] = m.items[i - 1];
        m.items[i] = x;
        m.n += 1;
        return true;
    }

    pub fn remove(m: *Markers, i: usize) void {
        std.mem.copyForwards(Marker, m.items[i .. m.n - 1], m.items[i + 1 .. m.n]);
        m.n -= 1;
    }

    /// The first marker after `t` (dir > 0) or before it (dir < 0).
    pub fn next(m: *const Markers, t: i64, dir: i32) ?Marker {
        if (dir > 0) {
            for (m.slice()) |x| if (x.t > t) return x;
        } else {
            var i: usize = m.n;
            while (i > 0) {
                i -= 1;
                if (m.items[i].t < t) return m.items[i];
            }
        }
        return null;
    }
};

/// A clip's keyframes, by time (inline: clips stay plain values).
pub const Keys = struct {
    pub const max = 32;
    n: u8 = 0,
    items: [max]Key = undefined,

    pub fn slice(k: *const Keys) []const Key {
        return k.items[0..k.n];
    }

    /// The key at source time `t` (within `tol`), if any.
    pub fn find(k: *const Keys, t: i64, tol: i64) ?usize {
        for (k.slice(), 0..) |x, i| if (@abs(x.t - t) <= tol) return i;
        return null;
    }

    /// Set the key at `t` (replacing one within `tol`), kept in time order.
    /// False if full.
    pub fn put(k: *Keys, key: Key, tol: i64) bool {
        if (k.find(key.t, tol)) |i| {
            // What the new key sets goes into the one there.
            inline for (animated, 0..) |f, fi| if (key.sets(fi)) {
                @field(k.items[i].xf, f) = @field(key.xf, f);
            };
            k.items[i].mask |= key.mask;
            return true;
        }
        if (k.n == max) return false;
        var i: usize = k.n;
        while (i > 0 and k.items[i - 1].t > key.t) : (i -= 1) k.items[i] = k.items[i - 1];
        k.items[i] = key;
        k.n += 1;
        return true;
    }

    pub fn remove(k: *Keys, i: usize) void {
        std.mem.copyForwards(Key, k.items[i .. k.n - 1], k.items[i + 1 .. k.n]);
        k.n -= 1;
    }

    /// The animated fields at source time `t` (over `base`, whose other fields
    /// stay): before the first key its value, after the last key its value;
    /// between, by the earlier key's ease — the spline a non-uniform
    /// Catmull-Rom (tangents from the neighbours over their time span).
    /// Each animated property between the keys that set it (its bit in
    /// `mask`); a property no key sets keeps `base`'s value.
    pub fn eval(k: *const Keys, base: Transform, t: i64) Transform {
        var out = base;
        inline for (animated, 0..) |f, fi| {
            if (k.valueOf(fi, t)) |v| @field(out, f) = v;
        }
        return out;
    }

    /// Property `fi` (index in `animated`) at `t`, from the keys that set it;
    /// null if none does.
    pub fn valueOf(k: *const Keys, fi: usize, t: i64) ?f32 {
        var idx: [max]u8 = undefined;
        var n: usize = 0;
        for (k.slice(), 0..) |key, i| if (key.sets(fi)) {
            idx[n] = @intCast(i);
            n += 1;
        };
        if (n == 0) return null;
        const ks = k.slice();
        const get = struct {
            fn f(key: Key, comptime_fi: usize) f32 {
                inline for (animated, 0..) |name, i| if (i == comptime_fi) return @field(key.xf, name);
                unreachable;
            }
        }.f;
        if (t <= ks[idx[0]].t) return get(ks[idx[0]], fi);
        if (t >= ks[idx[n - 1]].t) return get(ks[idx[n - 1]], fi);
        var i: usize = 0;
        while (ks[idx[i + 1]].t < t) i += 1;
        const a = ks[idx[i]];
        const b = ks[idx[i + 1]];
        const p1 = get(a, fi);
        const p2 = get(b, fi);
        const dt: f32 = @floatFromInt(b.t - a.t);
        const u = @as(f32, @floatFromInt(t - a.t)) / dt;
        return switch (a.ease) {
            .hold => p1,
            .linear => p1 + (p2 - p1) * u,
            .spline => blk: {
                // Tangents (per ns), one-sided at the ends.
                const m1 = if (i > 0) (p2 - get(ks[idx[i - 1]], fi)) / @as(f32, @floatFromInt(b.t - ks[idx[i - 1]].t)) else (p2 - p1) / dt;
                const m2 = if (i + 2 < n) (get(ks[idx[i + 2]], fi) - p1) / @as(f32, @floatFromInt(ks[idx[i + 2]].t - a.t)) else (p2 - p1) / dt;
                const uu = u * u;
                const uuu = uu * u;
                break :blk (2 * uuu - 3 * uu + 1) * p1 + (uuu - 2 * uu + u) * dt * m1 + (-2 * uuu + 3 * uu) * p2 + (uuu - uu) * dt * m2;
            },
        };
    }

    /// Some key sets property `fi` (its stopwatch is on).
    pub fn animates(k: *const Keys, fi: usize) bool {
        for (k.slice()) |key| if (key.sets(fi)) return true;
        return false;
    }

    /// Property `fi` gets value `v` at `t`: in the key there (it now sets it),
    /// else a new key setting only it. False if full.
    pub fn setField(k: *Keys, fi: usize, t: i64, v: f32, tol: i64) bool {
        if (k.find(t, tol)) |i| {
            setXf(&k.items[i].xf, fi, v);
            k.items[i].mask |= bit(fi);
            return true;
        }
        var key: Key = .{ .t = t, .xf = .{}, .mask = bit(fi) };
        setXf(&key.xf, fi, v);
        if (k.n == max) return false;
        var i: usize = k.n;
        while (i > 0 and k.items[i - 1].t > key.t) : (i -= 1) k.items[i] = k.items[i - 1];
        k.items[i] = key;
        k.n += 1;
        return true;
    }

    /// Property `fi` animated no more: out of every key (keys left setting
    /// nothing go).
    pub fn clearField(k: *Keys, fi: usize) void {
        var i: usize = 0;
        while (i < k.n) {
            k.items[i].mask &= ~bit(fi);
            if (k.items[i].mask == 0) k.remove(i) else i += 1;
        }
    }

    /// The key at `t` (within `tol`) that sets property `fi`, if any.
    pub fn fieldKey(k: *const Keys, fi: usize, t: i64, tol: i64) ?usize {
        const i = k.find(t, tol) orelse return null;
        return if (k.items[i].sets(fi)) i else null;
    }

    pub fn bit(fi: usize) u32 {
        return @as(u32, 1) << @intCast(fi);
    }

    fn setXf(xf: *Transform, fi: usize, v: f32) void {
        inline for (animated, 0..) |name, i| if (i == fi) {
            @field(xf, name) = v;
        };
    }
};

/// The virtual camera over the whole picture: `xf`'s x, y (where it looks, canvas
/// fractions from the centre), scale (zoom) and rotation (roll, degrees),
/// animated by keys at timeline times.
pub const Camera = struct {
    xf: Transform = .{},
    keys: Keys = .{},

    pub fn at(c: Camera, t: i64) Transform {
        return c.keys.eval(c.xf, t);
    }
};

pub const Clip = struct {
    id: ClipId,
    xf: Transform = .{},
    /// Keyframes (none: `xf` throughout).
    keys: Keys = .{},
    /// Clips sharing a nonzero link move, trim, split and delete together (a
    /// file's video and audio placed at once).
    link: u64 = 0,
    source: SourceId,
    /// Source span [in, out).
    in: i64,
    out: i64,
    /// Timeline time it starts at.
    at: i64,

    pub fn len(c: Clip) i64 {
        return c.out - c.in;
    }
    /// Its transform at timeline time `t`: `xf`, animated by its keyframes.
    pub fn transformAt(c: Clip, t: i64) Transform {
        return c.keys.eval(c.xf, c.in + (t - c.at));
    }
    pub fn end(c: Clip) i64 {
        return c.at + c.len();
    }
    /// Source time shown at timeline time `t` (inside the clip).
    pub fn sourceAt(c: Clip, t: i64) i64 {
        return c.in + (t - c.at);
    }
};

pub const Track = struct {
    kind: Kind,
    /// Sorted by `at`, never overlapping.
    clips: std.ArrayList(Clip) = .empty,
    muted: bool = false,
    /// Audio gain (linear) / video opacity.
    gain: f32 = 1,

    pub fn clone(t: Track, gpa: std.mem.Allocator) !Track {
        var c = t;
        c.clips = .empty;
        try c.clips.appendSlice(gpa, t.clips.items);
        return c;
    }

    /// The clip under timeline time `t`.
    pub fn clipAt(t: *const Track, at: i64) ?usize {
        for (t.clips.items, 0..) |c, i| if (at >= c.at and at < c.end()) return i;
        return null;
    }

    pub fn find(t: *const Track, id: ClipId) ?usize {
        for (t.clips.items, 0..) |c, i| if (c.id == id) return i;
        return null;
    }

    pub fn end(t: *const Track) i64 {
        return if (t.clips.items.len == 0) 0 else t.clips.items[t.clips.items.len - 1].end();
    }

    /// Would [at, at+len) overlap a clip other than `except`?
    fn overlaps(t: *const Track, at: i64, len: i64, except: ?ClipId) bool {
        for (t.clips.items) |c| {
            if (except != null and c.id == except.?) continue;
            if (at < c.end() and c.at < at + len) return true;
        }
        return false;
    }

    fn insertSorted(t: *Track, gpa: std.mem.Allocator, c: Clip) !void {
        var i: usize = 0;
        while (i < t.clips.items.len and t.clips.items[i].at < c.at) i += 1;
        try t.clips.insert(gpa, i, c);
    }
};

/// Shortest clip an edit may leave (ns).
pub const min_clip: i64 = std.time.ns_per_ms;

/// Where a clip is: its track and index there.
pub const Where = struct { track: usize, index: usize };

pub const Edit = union(enum) {
    add_track: Kind,
    /// Only an empty track.
    remove_track: usize,
    /// A clip of `source` [in, out) on `track` at `at`.
    place: struct { track: usize, source: SourceId, in: i64, out: i64, at: i64, xf: Transform = .{}, link: u64 = 0 },
    /// To `track` (same kind) at `at`.
    move: struct { clip: ClipId, track: usize, at: i64 },
    /// New start in the source; the clip's end stays where it is on the timeline.
    trim_in: struct { clip: ClipId, in: i64 },
    /// New end in the source; the start stays.
    trim_out: struct { clip: ClipId, out: i64 },
    /// Cut the clip in two at timeline time `at` (the right part gets a new id,
    /// and link `right_link`).
    split: struct { clip: ClipId, at: i64, right_link: u64 = 0 },
    /// Delete; `ripple`: later clips on its track move back by its length.
    remove: struct { clip: ClipId, ripple: bool = false },
    set_muted: struct { track: usize, muted: bool },
    set_gain: struct { track: usize, gain: f32 },
    set_transform: struct { clip: ClipId, xf: Transform },
    /// The virtual camera, all at once.
    set_camera: Camera,
    /// The canvas and frame rate.
    set_settings: Settings,
    /// A clip's keyframes, all at once.
    set_keys: struct { clip: ClipId, keys: Keys },
    /// A text clip shows another text (an edit of its words or style).
    set_text: struct { clip: ClipId, source: SourceId },
    /// The markers, all at once.
    set_markers: Markers,
    /// A file out of the media bin (and every clip of it), or back in.
    set_removed: struct { source: SourceId, removed: bool },
};

pub const Error = error{ OutOfRange, TooShort, UnknownSource, UnknownClip, Overlap, WrongKind, TrackNotEmpty, NothingToUndo, NothingToRedo } || std.mem.Allocator.Error;

gpa: std.mem.Allocator,
sources: std.ArrayList(Source) = .empty,
tracks: std.ArrayList(Track) = .empty,
undo_stack: std.ArrayList(Snapshot) = .empty,
redo_stack: std.ArrayList(Snapshot) = .empty,
next_id: ClipId = 1,
camera: Camera = .{},
markers: Markers = .{},
/// Bumped by every change (views and playback rebuild on it).
version: u64 = 0,
/// The picture and the frame rate it's made at (exported at).
settings: Settings = .{},

pub const Settings = struct {
    canvas: [2]u32 = .{ 1920, 1080 },
    fps: u32 = 30,

    pub fn valid(s: Settings) bool {
        return s.canvas[0] >= 16 and s.canvas[1] >= 16 and s.canvas[0] <= 8192 and s.canvas[1] <= 8192 and s.fps >= 1 and s.fps <= 240;
    }
};

const Snapshot = struct {
    tracks: []Track,
    next_id: ClipId,
    camera: Camera,
    settings: Settings,
    markers: Markers,
    /// Per source: out of the bin (sources only grow; this is what changes).
    removed: []bool,

    fn free(s: Snapshot, gpa: std.mem.Allocator) void {
        for (s.tracks) |*t| t.clips.deinit(gpa);
        gpa.free(s.tracks);
        gpa.free(s.removed);
    }
};

pub fn init(gpa: std.mem.Allocator) Project {
    return .{ .gpa = gpa };
}

pub fn deinit(p: *Project) void {
    for (p.sources.items) |s| p.gpa.free(s.path);
    p.sources.deinit(p.gpa);
    for (p.tracks.items) |*t| t.clips.deinit(p.gpa);
    p.tracks.deinit(p.gpa);
    for (p.undo_stack.items) |s| s.free(p.gpa);
    p.undo_stack.deinit(p.gpa);
    for (p.redo_stack.items) |s| s.free(p.gpa);
    p.redo_stack.deinit(p.gpa);
}

/// A copy of its present state (no history): for work on another thread.
pub fn clone(p: *const Project, gpa: std.mem.Allocator) !Project {
    var q = Project.init(gpa);
    errdefer q.deinit();
    for (p.sources.items) |x| {
        var y = x;
        y.path = try gpa.dupe(u8, x.path);
        q.sources.append(gpa, y) catch |e| {
            gpa.free(y.path);
            return e;
        };
    }
    for (p.tracks.items) |t| {
        var c = try t.clone(gpa);
        q.tracks.append(gpa, c) catch |e| {
            c.clips.deinit(gpa);
            return e;
        };
    }
    q.next_id = p.next_id;
    q.camera = p.camera;
    q.settings = p.settings;
    q.markers = p.markers;
    return q;
}

test "clone: the present state, settings included" {
    const gpa = std.testing.allocator;
    var p = Project.init(gpa);
    defer p.deinit();
    p.settings = .{ .canvas = .{ 3840, 2160 }, .fps = 60 };
    p.camera.xf.scale = 2;
    try p.apply(.{ .add_track = .video });
    var q = try p.clone(gpa);
    defer q.deinit();
    try std.testing.expectEqual(p.settings, q.settings);
    try std.testing.expectEqual(p.camera.xf.scale, q.camera.xf.scale);
    try std.testing.expectEqual(p.next_id, q.next_id);
    try std.testing.expectEqual(p.tracks.items.len, q.tracks.items.len);
}

/// Register a file (shared by path). Not an edit: sources outlive their clips.
pub fn addSource(p: *Project, s: struct { path: []const u8, duration: i64, has_video: bool, has_audio: bool }) !SourceId {
    for (p.sources.items, 0..) |x, i| if (!x.drawn() and std.mem.eql(u8, x.path, s.path)) return @intCast(i);
    try p.sources.append(p.gpa, .{ .path = try p.gpa.dupe(u8, s.path), .duration = s.duration, .has_video = s.has_video, .has_audio = s.has_audio });
    return @intCast(p.sources.items.len - 1);
}

/// A text source (the same words and style: the same source).
pub fn addText(p: *Project, words: []const u8, style: TextStyle) !SourceId {
    for (p.sources.items, 0..) |x, i| if (x.text) |st| if (std.meta.eql(st, style) and std.mem.eql(u8, x.path, words)) return @intCast(i);
    try p.sources.append(p.gpa, .{ .path = try p.gpa.dupe(u8, words), .duration = text_duration, .has_video = true, .has_audio = false, .text = style });
    return @intCast(p.sources.items.len - 1);
}

/// A shape source (an existing one when it's the same shape).
pub fn addShape(p: *Project, style: ShapeStyle) !SourceId {
    for (p.sources.items, 0..) |x, i| if (x.shape) |st| if (std.meta.eql(st, style)) return @intCast(i);
    try p.sources.append(p.gpa, .{ .path = try p.gpa.dupe(u8, @tagName(style.kind)), .duration = text_duration, .has_video = true, .has_audio = false, .shape = style });
    return @intCast(p.sources.items.len - 1);
}

/// The project's length: the latest clip end on any track.
pub fn duration(p: *const Project) i64 {
    var d: i64 = 0;
    for (p.tracks.items) |*t| d = @max(d, t.end());
    return d;
}

pub fn find(p: *const Project, id: ClipId) ?Where {
    for (p.tracks.items, 0..) |*t, ti| if (t.find(id)) |i| return .{ .track = ti, .index = i };
    return null;
}

pub fn clip(p: *const Project, id: ClipId) ?Clip {
    const w = p.find(id) orelse return null;
    return p.tracks.items[w.track].clips.items[w.index];
}

pub fn apply(p: *Project, e: Edit) Error!void {
    try p.check(e);
    const before = try p.snapshot();
    errdefer before.free(p.gpa);
    try p.undo_stack.ensureUnusedCapacity(p.gpa, 1);
    try p.change(e);
    p.undo_stack.appendAssumeCapacity(before);
    for (p.redo_stack.items) |s| s.free(p.gpa);
    p.redo_stack.clearRetainingCapacity();
    p.version += 1;
}

/// Several edits as one undo step: applied in order, each validated against the
/// state the ones before left; if any is refused, nothing changes.
pub fn applyAll(p: *Project, edits: []const Edit) Error!void {
    if (edits.len == 0) return;
    const before = try p.snapshot();
    var keep = false;
    defer if (!keep) before.free(p.gpa);
    try p.undo_stack.ensureUnusedCapacity(p.gpa, 1);
    for (edits) |e| {
        (blk: {
            p.check(e) catch |err| break :blk err;
            p.change(e) catch |err| break :blk err;
        }) catch |err| {
            // Back to where the group started (the snapshot moves in).
            p.restoreFrom(before);
            keep = true;
            return err;
        };
    }
    p.undo_stack.appendAssumeCapacity(before);
    keep = true;
    for (p.redo_stack.items) |s| s.free(p.gpa);
    p.redo_stack.clearRetainingCapacity();
    p.version += 1;
}

/// The tracks become `s`'s (taken over).
fn restoreFrom(p: *Project, s: Snapshot) void {
    for (p.tracks.items) |*t| t.clips.deinit(p.gpa);
    p.tracks.clearRetainingCapacity();
    p.tracks.ensureTotalCapacity(p.gpa, s.tracks.len) catch unreachable; // it held them before
    p.tracks.appendSliceAssumeCapacity(s.tracks);
    p.gpa.free(s.tracks);
    p.next_id = s.next_id;
    p.camera = s.camera;
    p.settings = s.settings;
    p.markers = s.markers;
    // (Sources added since the snapshot: as they are.)
    for (s.removed, 0..) |r, i| if (i < p.sources.items.len) {
        p.sources.items[i].removed = r;
    };
    p.gpa.free(s.removed);
}

/// A clip and every clip linked to it.
pub fn group(p: *const Project, gpa: std.mem.Allocator, id: ClipId) ![]ClipId {
    var out: std.ArrayList(ClipId) = .empty;
    errdefer out.deinit(gpa);
    const c = p.clip(id) orelse return out.toOwnedSlice(gpa);
    try out.append(gpa, id);
    if (c.link != 0) for (p.tracks.items) |*t| for (t.clips.items) |o| {
        if (o.link == c.link and o.id != id) try out.append(gpa, o.id);
    };
    return out.toOwnedSlice(gpa);
}

pub fn canUndo(p: *const Project) bool {
    return p.undo_stack.items.len > 0;
}

pub fn canRedo(p: *const Project) bool {
    return p.redo_stack.items.len > 0;
}

pub fn undo(p: *Project) Error!void {
    return p.swap(&p.undo_stack, &p.redo_stack, error.NothingToUndo);
}

pub fn redo(p: *Project) Error!void {
    return p.swap(&p.redo_stack, &p.undo_stack, error.NothingToRedo);
}

/// Forget history (a fresh starting point, e.g. after opening).
pub fn clearHistory(p: *Project) void {
    for (p.undo_stack.items) |s| s.free(p.gpa);
    p.undo_stack.clearRetainingCapacity();
    for (p.redo_stack.items) |s| s.free(p.gpa);
    p.redo_stack.clearRetainingCapacity();
}

fn snapshot(p: *const Project) !Snapshot {
    const ts = try p.gpa.alloc(Track, p.tracks.items.len);
    var made: usize = 0;
    errdefer {
        for (ts[0..made]) |*t| t.clips.deinit(p.gpa);
        p.gpa.free(ts);
    }
    for (ts, p.tracks.items) |*d, t| {
        d.* = try t.clone(p.gpa);
        made += 1;
    }
    const rm = try p.gpa.alloc(bool, p.sources.items.len);
    for (rm, p.sources.items) |*r, x| r.* = x.removed;
    return .{ .tracks = ts, .next_id = p.next_id, .camera = p.camera, .settings = p.settings, .markers = p.markers, .removed = rm };
}

fn swap(p: *Project, from: *std.ArrayList(Snapshot), to: *std.ArrayList(Snapshot), empty: Error) Error!void {
    if (from.items.len == 0) return empty;
    // Everything that can fail first: the swap itself can't.
    try to.ensureUnusedCapacity(p.gpa, 1);
    try p.tracks.ensureTotalCapacity(p.gpa, from.items[from.items.len - 1].tracks.len);
    const now = try p.snapshot();
    // The one restore (everything a snapshot holds comes back, markers too).
    p.restoreFrom(from.pop().?);
    to.appendAssumeCapacity(now);
    p.version += 1;
}

fn checkSpan(p: *const Project, source: SourceId, in: i64, out: i64) Error!void {
    if (source >= p.sources.items.len) return error.UnknownSource;
    if (in < 0 or out > p.sources.items[source].duration) return error.OutOfRange;
    if (out - in < min_clip) return error.TooShort;
}

fn kindFits(p: *const Project, source: SourceId, k: Kind) bool {
    const s = p.sources.items[source];
    return switch (k) {
        .video => s.has_video,
        .audio => s.has_audio,
    };
}

/// Validate without changing anything.
fn check(p: *const Project, e: Edit) Error!void {
    const nt = p.tracks.items.len;
    switch (e) {
        .add_track => {},
        .remove_track => |i| {
            if (i >= nt) return error.OutOfRange;
            if (p.tracks.items[i].clips.items.len > 0) return error.TrackNotEmpty;
        },
        .place => |x| {
            if (x.track >= nt) return error.OutOfRange;
            try p.checkSpan(x.source, x.in, x.out);
            if (!p.kindFits(x.source, p.tracks.items[x.track].kind)) return error.WrongKind;
            if (x.at < 0) return error.OutOfRange;
            if (p.tracks.items[x.track].overlaps(x.at, x.out - x.in, null)) return error.Overlap;
        },
        .move => |x| {
            const c = p.clip(x.clip) orelse return error.UnknownClip;
            if (x.track >= nt) return error.OutOfRange;
            if (p.tracks.items[p.find(x.clip).?.track].kind != p.tracks.items[x.track].kind) return error.WrongKind;
            if (x.at < 0) return error.OutOfRange;
            if (p.tracks.items[x.track].overlaps(x.at, c.len(), c.id)) return error.Overlap;
        },
        .trim_in => |x| {
            const c = p.clip(x.clip) orelse return error.UnknownClip;
            if (x.in < 0) return error.OutOfRange;
            if (c.out - x.in < min_clip) return error.TooShort;
            const at = c.at + (x.in - c.in);
            if (at < 0) return error.OutOfRange;
            const t = &p.tracks.items[p.find(x.clip).?.track];
            if (t.overlaps(at, c.out - x.in, c.id)) return error.Overlap;
        },
        .trim_out => |x| {
            const c = p.clip(x.clip) orelse return error.UnknownClip;
            if (x.out > p.sources.items[c.source].duration) return error.OutOfRange;
            if (x.out - c.in < min_clip) return error.TooShort;
            const t = &p.tracks.items[p.find(x.clip).?.track];
            if (t.overlaps(c.at, x.out - c.in, c.id)) return error.Overlap;
        },
        .split => |x| {
            const c = p.clip(x.clip) orelse return error.UnknownClip;
            if (x.at - c.at < min_clip or c.end() - x.at < min_clip) return error.TooShort;
        },
        .remove => |x| if (p.clip(x.clip) == null) return error.UnknownClip,
        .set_muted => |x| if (x.track >= nt) return error.OutOfRange,
        .set_gain => |x| {
            if (x.track >= nt) return error.OutOfRange;
            if (!(x.gain >= 0 and x.gain <= 4)) return error.OutOfRange;
        },
        .set_transform => |x| {
            if (p.clip(x.clip) == null) return error.UnknownClip;
            if (!x.xf.valid()) return error.OutOfRange;
        },
        .set_settings => |x| if (!x.valid()) return error.OutOfRange,
        .set_removed => |x| if (x.source >= p.sources.items.len) return error.UnknownSource,
        .set_markers => |x| for (x.slice(), 0..) |m, i| {
            if (m.t < 0) return error.OutOfRange;
            if (i > 0 and x.items[i - 1].t > m.t) return error.OutOfRange;
        },
        .set_camera => |x| {
            if (!x.xf.valid()) return error.OutOfRange;
            for (x.keys.slice(), 0..) |k, i| {
                if (!k.xf.valid()) return error.OutOfRange;
                if (i > 0 and x.keys.items[i - 1].t >= k.t) return error.OutOfRange;
            }
        },
        .set_keys => |x| {
            if (p.clip(x.clip) == null) return error.UnknownClip;
            for (x.keys.slice(), 0..) |k, i| {
                if (!k.xf.valid()) return error.OutOfRange;
                if (i > 0 and x.keys.items[i - 1].t >= k.t) return error.OutOfRange;
            }
        },
        .set_text => |x| {
            const c = p.clip(x.clip) orelse return error.UnknownClip;
            if (x.source >= p.sources.items.len) return error.UnknownSource;
            // A drawn picture for another of its kind (words for words, a shape
            // for a shape).
            const a_ = p.sources.items[c.source];
            const b_ = p.sources.items[x.source];
            if (!((a_.text != null and b_.text != null) or (a_.shape != null and b_.shape != null))) return error.WrongKind;
        },
    }
}

/// Checked already; only allocation can fail.
fn change(p: *Project, e: Edit) !void {
    const gpa = p.gpa;
    switch (e) {
        .add_track => |k| try p.tracks.append(gpa, .{ .kind = k }),
        .remove_track => |i| {
            var t = p.tracks.orderedRemove(i);
            t.clips.deinit(gpa);
        },
        .place => |x| {
            try p.tracks.items[x.track].insertSorted(gpa, .{ .id = p.next_id, .source = x.source, .in = x.in, .out = x.out, .at = x.at, .xf = x.xf, .link = x.link });
            p.next_id += 1;
        },
        .move => |x| {
            const w = p.find(x.clip).?;
            var c = p.tracks.items[w.track].clips.orderedRemove(w.index);
            c.at = x.at;
            try p.tracks.items[x.track].insertSorted(gpa, c);
        },
        .trim_in => |x| {
            const w = p.find(x.clip).?;
            const c = &p.tracks.items[w.track].clips.items[w.index];
            c.at += x.in - c.in;
            c.in = x.in;
        },
        .trim_out => |x| {
            const w = p.find(x.clip).?;
            p.tracks.items[w.track].clips.items[w.index].out = x.out;
        },
        .split => |x| {
            const w = p.find(x.clip).?;
            const cl = &p.tracks.items[w.track].clips;
            const c = cl.items[w.index];
            const cut = c.sourceAt(x.at);
            // Both halves keep the keys (source times: each half is animated as
            // the clip was over its own footage).
            try cl.insert(gpa, w.index + 1, .{ .id = p.next_id, .source = c.source, .in = cut, .out = c.out, .at = x.at, .xf = c.xf, .keys = c.keys, .link = x.right_link });
            p.next_id += 1;
            cl.items[w.index].out = cut;
        },
        .remove => |x| {
            const w = p.find(x.clip).?;
            const cl = &p.tracks.items[w.track].clips;
            const c = cl.orderedRemove(w.index);
            if (x.ripple) for (cl.items[w.index..]) |*later| {
                later.at -= c.len();
            };
        },
        .set_muted => |x| p.tracks.items[x.track].muted = x.muted,
        .set_gain => |x| p.tracks.items[x.track].gain = x.gain,
        .set_transform => |x| {
            const w = p.find(x.clip).?;
            p.tracks.items[w.track].clips.items[w.index].xf = x.xf;
        },
        .set_text => |x| {
            const w = p.find(x.clip).?;
            p.tracks.items[w.track].clips.items[w.index].source = x.source;
        },
        .set_camera => |x| p.camera = x,
        .set_settings => |x| p.settings = x,
        .set_markers => |x| p.markers = x,
        .set_removed => |x| {
            p.sources.items[x.source].removed = x.removed;
            // Out of the bin: its clips go too.
            if (x.removed) for (p.tracks.items) |*t| {
                var i: usize = 0;
                while (i < t.clips.items.len) {
                    if (t.clips.items[i].source == x.source) _ = t.clips.orderedRemove(i) else i += 1;
                }
            };
        },
        .set_keys => |x| {
            const w = p.find(x.clip).?;
            p.tracks.items[w.track].clips.items[w.index].keys = x.keys;
        },
    }
}

const testing = std.testing;
const s_ = std.time.ns_per_s;

fn testProject() !Project {
    var p = init(testing.allocator);
    errdefer p.deinit();
    _ = try p.addSource(.{ .path = "a.mkv", .duration = 10 * s_, .has_video = true, .has_audio = true });
    _ = try p.addSource(.{ .path = "music.flac", .duration = 60 * s_, .has_video = false, .has_audio = true });
    try p.apply(.{ .add_track = .video });
    try p.apply(.{ .add_track = .video });
    try p.apply(.{ .add_track = .audio });
    p.clearHistory();
    return p;
}

test "free placement: gaps, stacking, no overlaps on a track" {
    var p = try testProject();
    defer p.deinit();
    try p.apply(.{ .place = .{ .track = 0, .source = 0, .in = 0, .out = 4 * s_, .at = 0 } });
    try p.apply(.{ .place = .{ .track = 0, .source = 0, .in = 6 * s_, .out = 8 * s_, .at = 5 * s_ } }); // a 1 s gap
    try p.apply(.{ .place = .{ .track = 1, .source = 0, .in = 0, .out = 2 * s_, .at = 3 * s_ } }); // over both
    try testing.expectEqual(7 * s_, p.duration());
    try testing.expect(p.tracks.items[0].clipAt(4500 * std.time.ns_per_ms) == null); // the gap
    try testing.expectEqual(@as(?usize, 1), p.tracks.items[0].clipAt(6 * s_));
    // Overlap on one track, a video-less file on a video track: refused, nothing changes.
    const v = p.version;
    try testing.expectError(error.Overlap, p.apply(.{ .place = .{ .track = 0, .source = 0, .in = 0, .out = 2 * s_, .at = 3 * s_ } }));
    try testing.expectError(error.WrongKind, p.apply(.{ .place = .{ .track = 0, .source = 1, .in = 0, .out = s_, .at = 9 * s_ } }));
    try testing.expectEqual(v, p.version);
    // Music under it all.
    try p.apply(.{ .place = .{ .track = 2, .source = 1, .in = 0, .out = 7 * s_, .at = 0 } });
}

test "move between tracks, trims keep the other edge, split, ripple remove" {
    var p = try testProject();
    defer p.deinit();
    try p.apply(.{ .place = .{ .track = 0, .source = 0, .in = 0, .out = 4 * s_, .at = 0 } });
    try p.apply(.{ .place = .{ .track = 0, .source = 0, .in = 6 * s_, .out = 8 * s_, .at = 5 * s_ } });
    const a = p.tracks.items[0].clips.items[0].id;
    const b = p.tracks.items[0].clips.items[1].id;
    // B up a track and earlier.
    try p.apply(.{ .move = .{ .clip = b, .track = 1, .at = 2 * s_ } });
    try testing.expectEqual(@as(usize, 1), p.find(b).?.track);
    try testing.expectError(error.WrongKind, p.apply(.{ .move = .{ .clip = b, .track = 2, .at = 0 } }));
    // Trim in: the end stays put on the timeline.
    try p.apply(.{ .trim_in = .{ .clip = a, .in = s_ } });
    try testing.expectEqual(s_, p.clip(a).?.at);
    try testing.expectEqual(4 * s_, p.clip(a).?.end());
    // Split at 2 s: a [1,2) and a new clip from source 2 s.
    try p.apply(.{ .split = .{ .clip = a, .at = 2 * s_ } });
    const t0 = &p.tracks.items[0];
    try testing.expectEqual(@as(usize, 2), t0.clips.items.len);
    try testing.expectEqual(2 * s_, t0.clips.items[1].in);
    try testing.expect(t0.clips.items[1].id != a);
    // Ripple remove of the first: the second moves back by 1 s.
    try p.apply(.{ .remove = .{ .clip = a, .ripple = true } });
    try testing.expectEqual(s_, p.tracks.items[0].clips.items[0].at);
}

test "undo/redo restore tracks and ids exactly" {
    var p = try testProject();
    defer p.deinit();
    try p.apply(.{ .place = .{ .track = 0, .source = 0, .in = 0, .out = 4 * s_, .at = 0 } });
    const a = p.tracks.items[0].clips.items[0].id;
    try p.apply(.{ .split = .{ .clip = a, .at = 2 * s_ } });
    const b = p.tracks.items[0].clips.items[1].id;
    try p.apply(.{ .remove = .{ .clip = b } });
    try p.undo();
    try testing.expectEqual(b, p.tracks.items[0].clips.items[1].id);
    try p.undo();
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].clips.items.len);
    try testing.expectEqual(4 * s_, p.clip(a).?.out);
    // Redo makes the same id again.
    try p.redo();
    try testing.expectEqual(b, p.tracks.items[0].clips.items[1].id);
    try p.apply(.{ .set_muted = .{ .track = 2, .muted = true } });
    try testing.expectError(error.NothingToRedo, p.redo());
    try p.undo();
    try testing.expect(!p.tracks.items[2].muted);
}

test "applyAll: one undo step; a refused edit inside leaves nothing changed" {
    var p = try testProject();
    defer p.deinit();
    try p.apply(.{ .place = .{ .track = 0, .source = 0, .in = 0, .out = 2 * s_, .at = 0, .link = 9 } });
    try p.apply(.{ .place = .{ .track = 2, .source = 0, .in = 0, .out = 2 * s_, .at = 0, .link = 9 } });
    const v = p.tracks.items[0].clips.items[0].id;
    const a = p.tracks.items[2].clips.items[0].id;
    const g = try p.group(testing.allocator, v);
    defer testing.allocator.free(g);
    try testing.expectEqual(@as(usize, 2), g.len);
    // Both linked clips move 3 s later together: one undo step.
    try p.applyAll(&.{ .{ .move = .{ .clip = v, .track = 0, .at = 3 * s_ } }, .{ .move = .{ .clip = a, .track = 2, .at = 3 * s_ } } });
    try testing.expectEqual(3 * s_, p.clip(a).?.at);
    try p.undo();
    try testing.expectEqual(@as(i64, 0), p.clip(v).?.at);
    try testing.expectEqual(@as(i64, 0), p.clip(a).?.at);
    // A group whose second edit overlaps: the first is undone too.
    try p.apply(.{ .place = .{ .track = 2, .source = 0, .in = 0, .out = s_, .at = 5 * s_ } });
    const ver = p.version;
    try testing.expectError(error.Overlap, p.applyAll(&.{ .{ .move = .{ .clip = v, .track = 0, .at = 5 * s_ } }, .{ .move = .{ .clip = a, .track = 2, .at = 5 * s_ } } }));
    try testing.expectEqual(@as(i64, 0), p.clip(v).?.at);
    try testing.expectEqual(ver, p.version);
}

test "keys: a Catmull-Rom spline through the keys, linear and hold eases, clamped ends" {
    var k: Keys = .{};
    _ = k.put(.{ .t = 0, .xf = .{ .x = 0 } }, 0);
    _ = k.put(.{ .t = 2 * s_, .xf = .{ .x = 1 } }, 0);
    _ = k.put(.{ .t = s_, .xf = .{ .x = 1 } }, 0); // inserted in order
    try testing.expectEqual(@as(i64, s_), k.items[1].t);
    const at = struct {
        fn f(kk: *const Keys, t: i64) f32 {
            return kk.eval(.{}, t).x;
        }
    }.f;
    // Through every key; clamped outside.
    try testing.expectApproxEqAbs(@as(f32, 0), at(&k, 0), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), at(&k, s_), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), at(&k, 2 * s_), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), at(&k, -s_), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), at(&k, 5 * s_), 1e-5);
    // The spline overshoots past the middle key (it keeps its speed into it): the
    // second half bulges above 1; linear wouldn't.
    const mid2 = at(&k, s_ + s_ / 4);
    std.debug.print("keys: spline 0.5s {d:.3}, 1.25s {d:.3}\n", .{ at(&k, s_ / 2), mid2 });
    try testing.expect(mid2 > 1.0);
    try testing.expect(at(&k, s_ / 2) > 0.5); // into the middle key with its neighbours' slope (flat): ahead of linear
    k.items[0].ease = .linear;
    try testing.expectApproxEqAbs(@as(f32, 0.5), at(&k, s_ / 2), 1e-5);
    k.items[0].ease = .hold;
    try testing.expectApproxEqAbs(@as(f32, 0), at(&k, s_ - 1), 1e-5);
    // Replacing within tolerance; removing.
    try testing.expect(k.put(.{ .t = s_ + 5, .xf = .{ .x = 3 } }, 10));
    try testing.expectEqual(@as(u8, 3), k.n);
    try testing.expectEqual(@as(f32, 3), k.items[1].xf.x);
    k.remove(1);
    try testing.expectEqual(@as(u8, 2), k.n);
    // Non-animated fields come from the base.
    try testing.expectEqual(@as(f32, 2), k.eval(.{ .fade_in = 2 }, s_).fade_in);
}

test "keys: kept on the footage through trims, undone with edits" {
    var p = Project.init(testing.allocator);
    defer p.deinit();
    try p.apply(.{ .add_track = .video });
    const src = try p.addSource(.{ .path = "a.mkv", .duration = 10 * s_, .has_video = true, .has_audio = false });
    try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 0, .out = 10 * s_, .at = 0 } });
    const id = p.tracks.items[0].clips.items[0].id;
    var k: Keys = .{};
    _ = k.put(.{ .t = 4 * s_, .xf = .{ .scale = 2 } }, 0);
    try p.apply(.{ .set_keys = .{ .clip = id, .keys = k } });
    try testing.expectEqual(@as(f32, 2), p.clip(id).?.transformAt(4 * s_).scale);
    // Trim 1 s off the head: the key's footage is now 3 s into the timeline.
    try p.apply(.{ .trim_in = .{ .clip = id, .in = s_ } });
    try testing.expectEqual(@as(i64, s_), p.clip(id).?.at);
    try testing.expectEqual(@as(f32, 2), p.clip(id).?.transformAt(4 * s_).scale);
    try p.undo();
    try p.undo();
    try testing.expectEqual(@as(u8, 0), p.clip(id).?.keys.n);
}

test "clone: the same project, apart" {
    var p = Project.init(testing.allocator);
    defer p.deinit();
    try p.apply(.{ .add_track = .video });
    const src = try p.addSource(.{ .path = "a.mkv", .duration = 10 * s_, .has_video = true, .has_audio = false });
    try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 0, .out = 4 * s_, .at = 0 } });
    var q = try p.clone(testing.allocator);
    defer q.deinit();
    try p.apply(.{ .remove = .{ .clip = p.tracks.items[0].clips.items[0].id } });
    try testing.expectEqual(@as(usize, 1), q.tracks.items[0].clips.items.len);
    try testing.expectEqualStrings("a.mkv", q.sources.items[0].path);
}

test "settings: an undoable edit" {
    var p = Project.init(testing.allocator);
    defer p.deinit();
    try p.apply(.{ .set_settings = .{ .canvas = .{ 1080, 1920 }, .fps = 60 } });
    try testing.expectEqual(@as(u32, 1920), p.settings.canvas[1]);
    try testing.expectError(error.OutOfRange, p.apply(.{ .set_settings = .{ .canvas = .{ 0, 10 } } }));
    try p.undo();
    try testing.expectEqual(@as(u32, 1080), p.settings.canvas[1]);
    try testing.expectEqual(@as(u32, 30), p.settings.fps);
    try p.redo();
    try testing.expectEqual(@as(u32, 60), p.settings.fps);
    // The camera is undone too.
    var cam = p.camera;
    cam.xf.scale = 2;
    try p.apply(.{ .set_camera = cam });
    try p.undo();
    try testing.expectEqual(@as(f32, 1), p.camera.xf.scale);
}

test "markers: in time order, replaced nearby, found either way, undone" {
    const gpa = std.testing.allocator;
    var p = Project.init(gpa);
    defer p.deinit();
    var m = p.markers;
    try std.testing.expect(m.put(Marker.named(5 * s_, "drop", 1), 0));
    try std.testing.expect(m.put(Marker.named(2 * s_, "intro", 0), 0));
    try std.testing.expect(m.put(Marker.named(2 * s_ + 10, "intro!", 2), 100)); // replaces
    try p.apply(.{ .set_markers = m });
    try std.testing.expectEqual(@as(u16, 2), p.markers.n);
    try std.testing.expectEqualStrings("intro!", p.markers.items[0].name());
    try std.testing.expectEqual(@as(i64, 5 * s_), p.markers.next(3 * s_, 1).?.t);
    try std.testing.expectEqual(@as(i64, 2 * s_ + 10), p.markers.next(3 * s_, -1).?.t);
    try std.testing.expect(p.markers.next(6 * s_, 1) == null);
    try p.undo();
    try std.testing.expectEqual(@as(u16, 0), p.markers.n);
    try p.redo();
    try std.testing.expectEqual(@as(u16, 2), p.markers.n);
}

test "keys per property: each property between the keys that set it" {
    var k: Keys = .{};
    const xi = comptime fieldIndex("x");
    const si = comptime fieldIndex("scale");
    // x keyed at 0 and 2 s; scale keyed only at 1 s.
    try std.testing.expect(k.setField(xi, 0, 0, 0));
    try std.testing.expect(k.setField(xi, 2 * s_, 1, 0));
    try std.testing.expect(k.setField(si, s_, 3, 0));
    k.items[0].ease = .linear;
    const base: Transform = .{ .scale = 1, .y = 0.5 };
    const at1 = k.eval(base, s_);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), at1.x, 1e-4); // halfway 0 → 1
    try std.testing.expectEqual(@as(f32, 3), at1.scale); // its one key, everywhere
    try std.testing.expectEqual(@as(f32, 3), k.eval(base, 0).scale);
    try std.testing.expectEqual(@as(f32, 0.5), at1.y); // never keyed: the base
    try std.testing.expect(k.animates(xi) and k.animates(si) and !k.animates(comptime fieldIndex("y")));
    // The stopwatch off for x: its keys go; scale's stays.
    k.clearField(xi);
    try std.testing.expect(!k.animates(xi));
    try std.testing.expectEqual(@as(u8, 1), k.n);
    try std.testing.expectEqual(@as(f32, 0.5), k.eval(base, s_).y);
}

test "split: both halves keep the animation" {
    const gpa = std.testing.allocator;
    var p = Project.init(gpa);
    defer p.deinit();
    try p.apply(.{ .add_track = .video });
    const src = try p.addSource(.{ .path = "a.mkv", .duration = 10 * s_, .has_video = true, .has_audio = false });
    try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 0, .out = 10 * s_, .at = 0 } });
    const id = p.tracks.items[0].clips.items[0].id;
    var k: Keys = .{};
    _ = k.setField(comptime fieldIndex("x"), 0, 0, 0);
    _ = k.setField(comptime fieldIndex("x"), 10 * s_, 1, 0);
    k.items[0].ease = .linear;
    try p.apply(.{ .set_keys = .{ .clip = id, .keys = k } });
    const before = p.clip(id).?.transformAt(7 * s_).x;
    try p.apply(.{ .split = .{ .clip = id, .at = 5 * s_ } });
    const right = p.tracks.items[0].clips.items[1];
    try std.testing.expectApproxEqAbs(before, right.transformAt(7 * s_).x, 1e-4);
}
