//! Smart export's plan: which stretches of the timeline can be copied straight
//! from a file and which must be drawn.
//!
//! A stretch passes through when the picture there is exactly one file's frames,
//! untouched: one visible clip (no title, not in a dissolve, no fade running),
//! its transform the identity with no keys, the camera untouched, and its file's
//! video in the output's format (the first such file's codec, size and time base;
//! its size the canvas). Everything else is drawn (composited, encoded).
//!
//! The timeline is cut at every edge where that can change — clip edges, fade
//! windows, dissolve windows —, each piece judged at its middle, and neighbours of
//! the same kind (a file's contiguous footage; drawn stretches) joined.
const std = @import("std");
const Project = @import("timeline").Project;
const Scene = @import("Scene.zig");

/// A file's video stream, as far as copying goes.
pub const Stream = struct {
    codec: u32,
    size: [2]u32,
    time_base: [2]i32,
};

pub const Piece = union(enum) {
    /// Copy from source `source`, footage [in, out).
    file: struct { source: Project.SourceId, in: i64, out: i64 },
    /// Draw timeline [t0, t0 + len).
    drawn: struct { t0: i64, len: i64 },

    pub fn len(p: Piece) i64 {
        return switch (p) {
            .file => |f| f.out - f.in,
            .drawn => |d| d.len,
        };
    }
};

/// The plan for timeline [0, total) (caller frees). `streams[source]`: the file's
/// video stream (null: none, or not copyable).
pub fn plan(gpa: std.mem.Allocator, scene: Scene, total: i64, streams: []const ?Stream) ![]Piece {
    const p = scene.project;
    var cuts: std.ArrayList(i64) = .empty;
    defer cuts.deinit(gpa);
    try cuts.appendSlice(gpa, &.{ 0, total });
    for (p.tracks.items) |*t| if (t.kind == .video) for (t.clips.items) |c| {
        try cuts.appendSlice(gpa, &.{ c.at, c.end() });
        const fi: i64 = @intFromFloat(c.xf.fade_in * 1e9);
        const fo: i64 = @intFromFloat(c.xf.fade_out * 1e9);
        if (fi > 0) try cuts.append(gpa, c.at + fi);
        if (fo > 0) try cuts.append(gpa, c.end() - fo);
    };
    for (scene.dissolves) |d| try cuts.appendSlice(gpa, &.{ d.cut - d.half, d.cut + d.half });
    std.mem.sort(i64, cuts.items, {}, std.sort.asc(i64));

    const camera_still = p.camera.keys.n == 0 and identity(p.camera.xf);
    var reference: ?Stream = null;
    var out: std.ArrayList(Piece) = .empty;
    errdefer out.deinit(gpa);
    var prev: i64 = -1;
    for (cuts.items) |a| {
        if (a == prev) continue;
        prev = a;
        const b = next: {
            for (cuts.items) |x| if (x > a) break :next x;
            break :next a;
        };
        if (b <= a or a >= total) continue;
        const mid = a + @divTrunc(b - a, 2);
        const shown = if (camera_still) passThrough(scene, mid, streams, &reference) else null;
        const piece: Piece = if (shown) |c| .{ .file = .{ .source = c.source, .in = c.in + (a - c.at), .out = c.in + (b - c.at) } } else .{ .drawn = .{ .t0 = a, .len = b - a } };
        // Join with the previous piece when it simply continues it.
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.* == .drawn and piece == .drawn) {
                last.drawn.len += piece.drawn.len;
                continue;
            }
            if (last.* == .file and piece == .file and last.file.source == piece.file.source and last.file.out == piece.file.in) {
                last.file.out = piece.file.out;
                continue;
            }
        }
        try out.append(gpa, piece);
    }
    return out.toOwnedSlice(gpa);
}

/// The one clip showing untouched at `t`, if the picture there is just it.
fn passThrough(scene: Scene, t: i64, streams: []const ?Stream, reference: *?Stream) ?Project.Clip {
    const p = scene.project;
    var shown: ?Project.Clip = null;
    for (scene.lanes, 0..) |ln, i| {
        const on = scene.clipOn(i, t) orelse continue;
        if (ln.aux or on.ramp != 1) return null; // a dissolve
        if (p.tracks.items[ln.track].muted) continue;
        if (on.clip.xf.opacity <= 0) continue;
        if (shown != null) return null; // layers
        shown = on.clip;
    }
    const c = shown orelse return null;
    if (p.sources.items[c.source].text != null) return null;
    if (c.keys.n > 0 or !identity(c.xf)) return null;
    const fi: i64 = @intFromFloat(c.xf.fade_in * 1e9);
    const fo: i64 = @intFromFloat(c.xf.fade_out * 1e9);
    if (t < c.at + fi or t >= c.end() - fo) return null;
    const s = (if (c.source < streams.len) streams[c.source] else null) orelse return null;
    if (s.size[0] != p.settings.canvas[0] or s.size[1] != p.settings.canvas[1]) return null;
    if (reference.*) |r| {
        if (r.codec != s.codec or !std.meta.eql(r.size, s.size) or !std.meta.eql(r.time_base, s.time_base)) return null;
    } else reference.* = s;
    return c;
}

/// Every field that changes the picture at its default.
fn identity(xf: Project.Transform) bool {
    const d: Project.Transform = .{};
    inline for (Project.animated) |f| if (@field(xf, f) != @field(d, f)) return false;
    return true;
}

test "plan: untouched single clips copy; layers, titles, effects, fades and dissolves draw" {
    const gpa = std.testing.allocator;
    const s_ = std.time.ns_per_s;
    var p = Project.init(gpa);
    defer p.deinit();
    p.settings.canvas = .{ 1920, 1080 };
    try p.apply(.{ .add_track = .video });
    try p.apply(.{ .add_track = .video });
    const a = try p.addSource(.{ .path = "a.mp4", .duration = 60 * s_, .has_video = true, .has_audio = false });
    const b = try p.addSource(.{ .path = "b.mp4", .duration = 60 * s_, .has_video = true, .has_audio = false });
    const t = try p.addText("Hi", .{});
    // 0–10 s: a, plain, but fading in over its first second.
    try p.apply(.{ .place = .{ .track = 0, .source = a, .in = 0, .out = 10 * s_, .at = 0, .xf = .{ .fade_in = 1 } } });
    // 10–20 s: b, brightened (an effect).
    try p.apply(.{ .place = .{ .track = 0, .source = b, .in = 0, .out = 10 * s_, .at = 10 * s_, .xf = .{ .brightness = 0.5 } } });
    // 20–30 s: a again, plain; a title over 24–26 s.
    try p.apply(.{ .place = .{ .track = 0, .source = a, .in = 20 * s_, .out = 30 * s_, .at = 20 * s_ } });
    try p.apply(.{ .place = .{ .track = 1, .source = t, .in = 0, .out = 2 * s_, .at = 24 * s_ } });
    const lanes = [_]Scene.Lane{ .{ .track = 0, .aux = false }, .{ .track = 1, .aux = false } };
    const sc: Scene = .{ .project = &p, .lanes = &lanes, .dissolves = &.{} };
    const st: Stream = .{ .codec = 27, .size = .{ 1920, 1080 }, .time_base = .{ 1, 90000 } };
    const pieces = try plan(gpa, sc, 30 * s_, &.{ st, st, null });
    defer gpa.free(pieces);
    const want = [_]Piece{
        .{ .drawn = .{ .t0 = 0, .len = s_ } }, // the fade
        .{ .file = .{ .source = a, .in = s_, .out = 10 * s_ } },
        .{ .drawn = .{ .t0 = 10 * s_, .len = 10 * s_ } }, // b, brightened
        .{ .file = .{ .source = a, .in = 20 * s_, .out = 24 * s_ } },
        .{ .drawn = .{ .t0 = 24 * s_, .len = 2 * s_ } }, // under the title
        .{ .file = .{ .source = a, .in = 26 * s_, .out = 30 * s_ } },
    };
    try std.testing.expectEqualSlices(Piece, &want, pieces);
    // Another format than the first copied file's: drawn.
    const other: Stream = .{ .codec = 173, .size = .{ 1920, 1080 }, .time_base = .{ 1, 90000 } };
    const p2 = try plan(gpa, sc, 30 * s_, &.{ st, other, null });
    defer gpa.free(p2);
    try std.testing.expectEqual(@as(usize, 6), p2.len);
    // The camera moving: everything drawn.
    _ = p.camera.keys.put(.{ .t = 0, .xf = .{ .scale = 2 } }, 0);
    const p3 = try plan(gpa, sc, 30 * s_, &.{ st, st, null });
    defer gpa.free(p3);
    try std.testing.expectEqual(@as(usize, 1), p3.len);
    try std.testing.expect(p3[0] == .drawn);
}
