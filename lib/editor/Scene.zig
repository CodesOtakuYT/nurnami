//! What the player's lanes show, from the project as built (pure: the live
//! compositor and the export ask the same questions): at timeline time `t`, which
//! clip a lane shows (`clipOn`: the one place that decides it — hidden tracks show
//! nothing), what it draws itself (`drawnOn`: a shape or a title, with the live
//! previews of the session), with what transform — its keys evaluated, its fades
//! and a dissolve's ramp in the opacity —, and the virtual camera.
const std = @import("std");
const rtm = @import("runtime");
const media = rtm.media;
const Project = @import("timeline").Project;

const Scene = @This();

/// A player video lane: a track's clips, or (aux) the incoming heads of its
/// dissolves, right above it.
pub const Lane = struct { track: usize, aux: bool };
/// On `track`, clip `a` into `b` across [cut − half, cut + half).
pub const Dissolve = struct { track: usize, a: Project.ClipId, b: Project.ClipId, cut: i64, half: i64 };

project: *const Project,
lanes: []const Lane,
dissolves: []const Dissolve,
/// What the session shows live (drags, sliders, typing): not the project's yet.
live: Live = .{},

/// Previews: shown instead of what the project has, until committed as one edit
/// (or dropped). The session owns them (ProjectSession.live).
pub const Live = struct {
    /// A clip's transform being dragged.
    xf: ?struct { clip: Project.ClipId, xf: Project.Transform } = null,
    /// The camera being dragged.
    camera: ?Project.Transform = null,
    /// A shape's look while a slider is dragged.
    style: ?struct { clip: Project.ClipId, style: Project.ShapeStyle } = null,
    /// A title's words while they're typed (the session owns the bytes).
    words: ?struct { clip: Project.ClipId, words: []const u8 } = null,
    /// A title's look while a slider is dragged.
    text_style: ?struct { clip: Project.ClipId, style: Project.TextStyle } = null,
    /// A clip's fades while their nodes are dragged (over its animation).
    fades: ?struct { clip: Project.ClipId, fade_in: f32, fade_out: f32 } = null,
};

/// A picture the editor draws for a clip (as vectors, where it shows): a shape,
/// or a title's words.
pub const Drawing = union(enum) {
    shape: Project.ShapeStyle,
    text: struct { words: []const u8, style: Project.TextStyle },
};

/// A clip's transform at `t` (the dragged one, else its own, keyed).
pub fn xfAt(s: Scene, c: Project.Clip, t: i64) Project.Transform {
    if (s.live.xf) |l| if (l.clip == c.id) return l.xf;
    var xf = c.transformAt(t);
    if (s.live.fades) |f| if (f.clip == c.id) {
        xf.fade_in = f.fade_in;
        xf.fade_out = f.fade_out;
    };
    return xf;
}

/// What clip `c` draws itself, as shown now (null: a file's frames).
pub fn drawingOf(s: Scene, c: Project.Clip) ?Drawing {
    const src = s.project.sources.items[c.source];
    if (src.shape) |sh| {
        if (s.live.style) |l| if (l.clip == c.id) return .{ .shape = l.style };
        return .{ .shape = sh };
    }
    if (src.text) |st0| {
        const st = if (s.live.text_style) |l| (if (l.clip == c.id) l.style else st0) else st0;
        if (s.live.words) |l| if (l.clip == c.id) return .{ .text = .{ .words = l.words, .style = st } };
        return .{ .text = .{ .words = src.path, .style = st } };
    }
    return null;
}

/// What lane `lane` shows at `t`: its clip, the dissolve ramp on it (1: none),
/// and which of its fades a dissolve replaces (`dissolved_in`: its head is the
/// incoming side of one; `dissolved_out`: its tail the outgoing side — the ramp
/// does the work there, as the audio's crossfade does). A hidden video track
/// shows nothing.
pub const On = struct { clip: Project.Clip, ramp: f32 = 1, dissolved_in: bool = false, dissolved_out: bool = false };

pub fn clipOn(s: Scene, lane: usize, t: i64) ?On {
    if (lane >= s.lanes.len) return null;
    const ln = s.lanes[lane];
    const tr = &s.project.tracks.items[ln.track];
    if (tr.kind == .video and tr.muted) return null;
    var on: On = blk: {
        for (s.dissolves) |d| if (d.track == ln.track and t >= d.cut - d.half and t < d.cut + d.half) {
            if (ln.aux) {
                const b = s.project.clip(d.b) orelse return null;
                break :blk .{ .clip = b, .ramp = @as(f32, @floatFromInt(t - (d.cut - d.half))) / @as(f32, @floatFromInt(2 * d.half)) };
            }
            break :blk .{ .clip = s.project.clip(d.a) orelse return null }; // the outgoing clip runs on under it
        };
        if (ln.aux) return null;
        const i = tr.clipAt(t) orelse return null;
        break :blk .{ .clip = tr.clips.items[i] };
    };
    for (s.dissolves) |d| {
        if (d.b == on.clip.id) on.dissolved_in = true;
        if (d.a == on.clip.id) on.dissolved_out = true;
    }
    return on;
}

/// The picture lane `lane` draws itself at `t` (a shape or a title on a shown
/// track), and its clip.
pub fn drawnOn(s: Scene, lane: usize, t: i64) ?struct { clip: Project.Clip, drawing: Drawing } {
    const on = s.clipOn(lane, t) orelse return null;
    if (s.lanes[lane].aux) return null; // drawn clips don't dissolve
    return .{ .clip = on.clip, .drawing = s.drawingOf(on.clip) orelse return null };
}

/// Lane `lane`'s transform at `t`, as composited.
pub fn laneTransform(s: Scene, lane: usize, t: i64) media.Composite.Transform {
    const on = s.clipOn(lane, t) orelse return .{ .opacity = 0 };
    const c = on.clip;
    const xf = s.xfAt(c, t);
    var op = xf.opacity * on.ramp;
    const sec = @as(f32, @floatFromInt(t - c.at)) / 1e9;
    const left = @as(f32, @floatFromInt(c.end() - t)) / 1e9;
    if (xf.fade_in > 0 and !on.dissolved_in) op *= std.math.clamp(sec / xf.fade_in, 0, 1);
    if (xf.fade_out > 0 and !on.dissolved_out) op *= std.math.clamp(left / xf.fade_out, 0, 1);
    var out: media.Composite.Transform = .{ .opacity = op };
    inline for (@typeInfo(media.Composite.Transform).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "opacity") and !std.mem.eql(u8, name, "baked")) @field(out, name) = @field(xf, name);
    }
    // A vector picture is drawn where it shows (its transform, the camera, the
    // view applied in vector space): composited pixel for pixel, its look kept.
    if (s.drawingOf(c) != null) {
        out.baked = true;
        out.x = 0;
        out.y = 0;
        out.scale = 1;
        out.stretch_x = 1;
        out.stretch_y = 1;
        out.rotation = 0;
    }
    return out;
}

/// The camera at `t`.
pub fn cameraXf(s: Scene, t: i64) Project.Transform {
    if (s.live.camera) |l| return l;
    return s.project.camera.at(t);
}

pub fn camera(s: Scene, t: i64) media.Composite.Camera {
    const xf = s.cameraXf(t);
    return .{ .x = xf.x, .y = xf.y, .zoom = xf.scale, .roll = xf.rotation };
}

test "scene: a dissolve shows the outgoing clip below and the incoming one ramping above" {
    const s_ = std.time.ns_per_s;
    var p = Project.init(std.testing.allocator);
    defer p.deinit();
    try p.apply(.{ .add_track = .video });
    const src = try p.addSource(.{ .path = "a.mkv", .duration = 20 * s_, .has_video = true, .has_audio = false });
    try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 0, .out = 5 * s_, .at = 0, .xf = .{ .fade_in = 1 } } });
    try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 10 * s_, .out = 15 * s_, .at = 5 * s_ } });
    const a = p.tracks.items[0].clips.items[0].id;
    const b = p.tracks.items[0].clips.items[1].id;
    const sc: Scene = .{ .project = &p, .lanes = &.{ .{ .track = 0, .aux = false }, .{ .track = 0, .aux = true } }, .dissolves = &.{.{ .track = 0, .a = a, .b = b, .cut = 5 * s_, .half = s_ / 2 }} };
    try std.testing.expectEqual(a, sc.clipOn(0, 5 * s_).?.clip.id);
    try std.testing.expectEqual(b, sc.clipOn(1, 5 * s_).?.clip.id);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), sc.laneTransform(1, 5 * s_).opacity, 1e-4);
    try std.testing.expectEqual(@as(f32, 0), sc.laneTransform(1, 2 * s_).opacity); // aux, no dissolve
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), sc.laneTransform(0, s_ / 2).opacity, 1e-4); // fade in
}

test "scene: a dissolve replaces the fades it crosses (no dip at the cut)" {
    const s_ = std.time.ns_per_s;
    var p = Project.init(std.testing.allocator);
    defer p.deinit();
    try p.apply(.{ .add_track = .video });
    const src = try p.addSource(.{ .path = "a.mkv", .duration = 20 * s_, .has_video = true, .has_audio = false });
    try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 0, .out = 5 * s_, .at = 0, .xf = .{ .fade_out = 1, .dissolve = 1 } } });
    try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 10 * s_, .out = 15 * s_, .at = 5 * s_, .xf = .{ .fade_in = 1 } } });
    const a = p.tracks.items[0].clips.items[0].id;
    const b = p.tracks.items[0].clips.items[1].id;
    const sc: Scene = .{ .project = &p, .lanes = &.{ .{ .track = 0, .aux = false }, .{ .track = 0, .aux = true } }, .dissolves = &.{.{ .track = 0, .a = a, .b = b, .cut = 5 * s_, .half = s_ / 2 }} };
    // Past the cut the outgoing clip runs on at full opacity under the incoming one.
    try std.testing.expectApproxEqAbs(@as(f32, 1), sc.laneTransform(0, 5 * s_ + s_ / 4).opacity, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1), sc.laneTransform(0, 5 * s_ - s_ / 4).opacity, 1e-4);
    // The incoming one ramps (its fade-in doesn't hold it at 0 before its start).
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), sc.laneTransform(1, 5 * s_ - s_ / 4).opacity, 1e-4);
    // After the dissolve, on its own lane: no second fade-in.
    try std.testing.expectApproxEqAbs(@as(f32, 1), sc.laneTransform(0, 5 * s_ + s_ / 2 + 1).opacity, 1e-4);
}

test "scene: a hidden track shows nothing, drawn pictures included" {
    const s_ = std.time.ns_per_s;
    var p = Project.init(std.testing.allocator);
    defer p.deinit();
    try p.apply(.{ .add_track = .video });
    const t = try p.addText("Hi", .{});
    try p.apply(.{ .place = .{ .track = 0, .source = t, .in = 0, .out = 5 * s_, .at = 0 } });
    const sc: Scene = .{ .project = &p, .lanes = &.{.{ .track = 0, .aux = false }}, .dissolves = &.{} };
    try std.testing.expect(sc.drawnOn(0, s_) != null);
    try p.apply(.{ .set_muted = .{ .track = 0, .muted = true } });
    try std.testing.expect(sc.clipOn(0, s_) == null);
    try std.testing.expect(sc.drawnOn(0, s_) == null);
    try std.testing.expectEqual(@as(f32, 0), sc.laneTransform(0, s_).opacity);
}

test "scene: live words and styles are shown, not the project's" {
    const s_ = std.time.ns_per_s;
    var p = Project.init(std.testing.allocator);
    defer p.deinit();
    try p.apply(.{ .add_track = .video });
    const t = try p.addText("Hi", .{});
    try p.apply(.{ .place = .{ .track = 0, .source = t, .in = 0, .out = 5 * s_, .at = 0 } });
    const id = p.tracks.items[0].clips.items[0].id;
    const sources = p.sources.items.len;
    const sc: Scene = .{ .project = &p, .lanes = &.{.{ .track = 0, .aux = false }}, .dissolves = &.{}, .live = .{ .words = .{ .clip = id, .words = "Hello" } } };
    try std.testing.expectEqualStrings("Hello", sc.drawnOn(0, s_).?.drawing.text.words);
    try std.testing.expectEqual(sources, p.sources.items.len); // a preview adds nothing
}
