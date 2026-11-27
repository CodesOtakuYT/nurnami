//! What the player's lanes show, from the project as built (pure: the live
//! compositor and the export ask the same questions): at timeline time `t`, which
//! clip a lane shows and with what transform — its keys evaluated, its fades and a
//! dissolve's ramp in the opacity —, and the virtual camera.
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
/// A clip's transform being dragged (shown instead of its own).
live: ?struct { clip: Project.ClipId, xf: Project.Transform } = null,
live_camera: ?Project.Transform = null,

/// A clip's transform at `t` (the dragged one, else its own, keyed).
pub fn xfAt(s: Scene, c: Project.Clip, t: i64) Project.Transform {
    if (s.live) |l| if (l.clip == c.id) return l.xf;
    return c.transformAt(t);
}

/// The clip lane `lane` shows at `t`, and the dissolve ramp on it (1: none).
pub fn clipOn(s: Scene, lane: usize, t: i64) ?struct { clip: Project.Clip, ramp: f32 } {
    if (lane >= s.lanes.len) return null;
    const ln = s.lanes[lane];
    for (s.dissolves) |d| if (d.track == ln.track and t >= d.cut - d.half and t < d.cut + d.half) {
        if (ln.aux) {
            const b = s.project.clip(d.b) orelse return null;
            return .{ .clip = b, .ramp = @as(f32, @floatFromInt(t - (d.cut - d.half))) / @as(f32, @floatFromInt(2 * d.half)) };
        }
        return .{ .clip = s.project.clip(d.a) orelse return null, .ramp = 1 }; // the outgoing clip runs on under it
    };
    if (ln.aux) return null;
    const tr = &s.project.tracks.items[ln.track];
    const i = tr.clipAt(t) orelse return null;
    return .{ .clip = tr.clips.items[i], .ramp = 1 };
}

/// Lane `lane`'s transform at `t`, as composited.
pub fn laneTransform(s: Scene, lane: usize, t: i64) media.Composite.Transform {
    const on = s.clipOn(lane, t) orelse return if (lane < s.lanes.len and s.lanes[lane].aux) .{ .opacity = 0 } else .{};
    const c = on.clip;
    const xf = s.xfAt(c, t);
    var op = xf.opacity * on.ramp;
    const sec = @as(f32, @floatFromInt(t - c.at)) / 1e9;
    const left = @as(f32, @floatFromInt(c.end() - t)) / 1e9;
    if (xf.fade_in > 0) op *= std.math.clamp(sec / xf.fade_in, 0, 1);
    if (xf.fade_out > 0) op *= std.math.clamp(left / xf.fade_out, 0, 1);
    var out: media.Composite.Transform = .{ .opacity = op };
    inline for (@typeInfo(media.Composite.Transform).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "opacity") and !std.mem.eql(u8, name, "baked")) @field(out, name) = @field(xf, name);
    }
    // A vector picture is drawn where it shows (its transform, the camera, the
    // view applied in vector space): composited pixel for pixel, its look kept.
    if (s.project.sources.items[c.source].shape != null) {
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
    if (s.live_camera) |l| return l;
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
