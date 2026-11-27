//! A project as a file: ZON, human-readable, versioned. Media are referenced by
//! path — absolute, and relative to the project file — so a project moved with
//! its media still finds them; `relocate` also looks in the project's folder for a
//! file of the same name.
const std = @import("std");
const Project = @import("Project.zig");

/// 2: a shape's size is its clip's stretch (version 1 files kept it in the
/// shape's style as `w` / `h`: moved into the clips on load).
pub const format_version = 2;

const SavedKey = struct { t: i64, xf: Project.Transform, ease: Project.Ease = .spline, mask: u32 = Project.all_fields };
const SavedClip = struct {
    id: Project.ClipId,
    xf: Project.Transform = .{},
    keys: []const SavedKey = &.{},
    link: u64 = 0,
    source: Project.SourceId,
    in: i64,
    out: i64,
    at: i64,
};
const SavedTrack = struct { kind: Project.Kind, muted: bool = false, gain: f32 = 1, clips: []const SavedClip = &.{} };
const SavedSource = struct {
    path: []const u8,
    /// Relative to the project file's folder (null: a title, or not below it).
    relative: ?[]const u8 = null,
    duration: i64,
    has_video: bool,
    has_audio: bool,
    text: ?Project.TextStyle = null,
    shape: ?SavedShape = null,
    removed: bool = false,
};
/// A shape as saved (`w` / `h`: version 1's size, read only to move it).
const SavedShape = struct {
    kind: Project.ShapeKind = .rect,
    w: ?f32 = null,
    h: ?f32 = null,
    fill: [4]f32 = (Project.ShapeStyle{}).fill,
    stroke: [4]f32 = (Project.ShapeStyle{}).stroke,
    stroke_w: f32 = 0,
    radius: f32 = 0,

    fn of(s: Project.ShapeStyle) SavedShape {
        return .{ .kind = s.kind, .fill = s.fill, .stroke = s.stroke, .stroke_w = s.stroke_w, .radius = s.radius };
    }
    fn style(s: SavedShape) Project.ShapeStyle {
        return .{ .kind = s.kind, .fill = s.fill, .stroke = s.stroke, .stroke_w = s.stroke_w, .radius = s.radius };
    }
};
const Saved = struct {
    nurnami_project: u32 = format_version,
    settings: Project.Settings = .{},
    sources: []const SavedSource = &.{},
    tracks: []const SavedTrack = &.{},
    camera: struct { xf: Project.Transform = .{}, keys: []const SavedKey = &.{} } = .{},
    markers: []const SavedMarker = &.{},
    next_id: Project.ClipId = 1,
    /// (Files before it: after the largest link there.)
    next_link: u64 = 0,
};
const SavedMarker = struct { t: i64, label: []const u8 = "", color: u8 = 0 };

fn keysOut(a: std.mem.Allocator, k: Project.Keys) ![]SavedKey {
    const out = try a.alloc(SavedKey, k.n);
    for (out, k.slice()) |*o, x| o.* = .{ .t = x.t, .xf = x.xf, .ease = x.ease, .mask = x.mask };
    return out;
}

/// Keys as saved (in order, each once: Project.validate checks).
fn keysIn(ks: []const SavedKey) !Project.Keys {
    var k: Project.Keys = .{};
    if (ks.len > Project.Keys.max) return error.TooManyKeys;
    // (Files before per-property keys: every key sets everything.)
    for (ks, 0..) |x, i| k.items[i] = .{ .t = x.t, .xf = x.xf, .ease = x.ease, .mask = if (x.mask & Project.all_fields == 0) Project.all_fields else x.mask & Project.all_fields };
    k.n = @intCast(ks.len);
    return k;
}

/// A version 1 shape's size (`w` × `h` of the canvas) into a clip of it: its
/// stretch, and every key's that sets it.
fn sizeIntoClip(c: *Project.Clip, w: f32, h: f32) void {
    c.xf.stretch_x *= w;
    c.xf.stretch_y *= h;
    const sx = comptime Project.fieldIndex("stretch_x");
    const sy = comptime Project.fieldIndex("stretch_y");
    for (c.keys.items[0..c.keys.n]) |*k| {
        if (k.sets(sx)) k.xf.stretch_x *= w;
        if (k.sets(sy)) k.xf.stretch_y *= h;
    }
}

/// The project's bytes, saved as `path` (paths relative to its folder too).
pub fn save(gpa: std.mem.Allocator, p: *const Project, path: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = std.fs.path.dirname(path) orelse ".";
    const sources = try a.alloc(SavedSource, p.sources.items.len);
    for (sources, p.sources.items) |*o, s| o.* = .{
        .path = s.path,
        .relative = if (!s.drawn()) relativeTo(a, dir, s.path) catch null else null,
        .duration = s.duration,
        .has_video = s.has_video,
        .has_audio = s.has_audio,
        .text = s.text,
        .shape = if (s.shape) |sh| SavedShape.of(sh) else null,
        .removed = s.removed,
    };
    const tracks = try a.alloc(SavedTrack, p.tracks.items.len);
    for (tracks, p.tracks.items) |*o, t| {
        const clips = try a.alloc(SavedClip, t.clips.items.len);
        for (clips, t.clips.items) |*cl, c| cl.* = .{ .id = c.id, .xf = c.xf, .keys = try keysOut(a, c.keys), .link = c.link, .source = c.source, .in = c.in, .out = c.out, .at = c.at };
        o.* = .{ .kind = t.kind, .muted = t.muted, .gain = t.gain, .clips = clips };
    }
    const saved: Saved = .{
        .settings = p.settings,
        .sources = sources,
        .tracks = tracks,
        .camera = .{ .xf = p.camera.xf, .keys = try keysOut(a, p.camera.keys) },
        .markers = blk: {
            const ms = try a.alloc(SavedMarker, p.markers.n);
            for (ms, p.markers.slice()) |*o, *m| o.* = .{ .t = m.t, .label = m.name(), .color = m.color };
            break :blk ms;
        },
        .next_id = p.next_id,
        .next_link = p.next_link,
    };
    var w: std.Io.Writer.Allocating = .init(gpa);
    errdefer w.deinit();
    // The format is a big type (clips, keys, styles, markers): the serializer
    // walks it at compile time.
    @setEvalBranchQuota(20000);
    try std.zon.stringify.serialize(saved, .{ .emit_default_optional_fields = false }, &w.writer);
    try w.writer.writeByte('\n');
    return w.toOwnedSlice();
}

/// Where a missing file may have gone: next to the project (relative path, then
/// the same name in its folder). Returns an owned path, or null.
pub const Locate = struct {
    ctx: *anyopaque,
    exists: *const fn (ctx: *anyopaque, path: []const u8) bool,
};

/// A project from its bytes (`path`: where they were read, to find moved media).
/// Sources that can't be found keep their saved path (`missing` lists them).
pub fn load(gpa: std.mem.Allocator, bytes: []const u8, path: []const u8, locate: Locate, missing: *std.ArrayList(Project.SourceId)) !Project {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try a.dupeSentinel(u8, bytes, 0);
    @setEvalBranchQuota(20000);
    var diag: std.zon.parse.Diagnostics = undefined;
    const saved = std.zon.parse.fromSlice(Saved, .{ .gpa = gpa, .arena = a, .source = src, .diagnostics = &diag, .ignore_unknown_fields = true }) catch |e| {
        if (e == error.ParseZon) diag.log(path);
        return e;
    };
    if (saved.nurnami_project > format_version) return error.NewerFormat;
    if (!saved.settings.valid()) return error.BadSettings;
    var p = Project.init(gpa);
    errdefer p.deinit();
    p.settings = saved.settings;
    const dir = std.fs.path.dirname(path) orelse ".";
    for (saved.sources, 0..) |s, i| {
        var where: []const u8 = s.path;
        var buf: [4096]u8 = undefined;
        if (s.text == null and s.shape == null and !locate.exists(locate.ctx, s.path)) {
            const found = blk: {
                if (s.relative) |r| {
                    const q = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, r }) catch break :blk null;
                    if (locate.exists(locate.ctx, q)) break :blk q;
                }
                const q = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, std.fs.path.basename(s.path) }) catch break :blk null;
                if (locate.exists(locate.ctx, q)) break :blk q;
                break :blk null;
            };
            if (found) |q| where = q else try missing.append(gpa, @intCast(i));
        }
        if (s.text != null and s.shape != null) return error.BadSource;
        try p.sources.append(gpa, .{ .path = try gpa.dupe(u8, where), .duration = s.duration, .has_video = s.has_video, .has_audio = s.has_audio, .text = s.text, .shape = if (s.shape) |sh| sh.style() else null, .removed = s.removed });
    }
    var max_id: Project.ClipId = 0;
    var max_link: u64 = 0;
    for (saved.tracks) |t| {
        var tr: Project.Track = .{ .kind = t.kind, .muted = t.muted, .gain = t.gain };
        errdefer tr.clips.deinit(gpa);
        for (t.clips) |c| {
            if (c.source >= p.sources.items.len) return error.BadClip;
            var clip: Project.Clip = .{ .id = c.id, .xf = c.xf, .keys = try keysIn(c.keys), .link = c.link, .source = c.source, .in = c.in, .out = c.out, .at = c.at };
            // (Version 1 left a default size out: 0.3 × 0.2.)
            if (saved.nurnami_project < 2) if (saved.sources[c.source].shape) |sh| sizeIntoClip(&clip, sh.w orelse 0.3, sh.h orelse 0.2);
            max_id = @max(max_id, c.id);
            max_link = @max(max_link, c.link);
            try tr.clips.append(gpa, clip);
        }
        try p.tracks.append(gpa, tr);
    }
    p.camera = .{ .xf = saved.camera.xf, .keys = try keysIn(saved.camera.keys) };
    if (saved.markers.len > Project.Markers.max) return error.TooManyMarkers;
    for (saved.markers, 0..) |m, i| p.markers.items[i] = Project.Marker.named(m.t, m.label, m.color);
    p.markers.n = @intCast(saved.markers.len);
    // The counters past everything there (older files: derived).
    if (saved.next_id <= max_id) return error.BadClip;
    p.next_id = saved.next_id;
    p.next_link = @max(saved.next_link, max_link + 1);
    // What `apply` could have made, or nothing.
    p.validate() catch |e| {
        log.warn("{s}: not a valid project ({t})", .{ path, e });
        return error.BadProject;
    };
    return p;
}

const log = std.log.scoped(.project);

/// `path` relative to `dir` when it's below it ("media/a.mp4"); else an error.
fn relativeTo(a: std.mem.Allocator, dir: []const u8, path: []const u8) ![]const u8 {
    if (dir.len > 0 and std.mem.startsWith(u8, path, dir) and path.len > dir.len + 1 and path[dir.len] == '/') return a.dupe(u8, path[dir.len + 1 ..]);
    return error.NotBelow;
}

test "a project saved and loaded: the same project; moved media found next to it" {
    const gpa = std.testing.allocator;
    const s_ = std.time.ns_per_s;
    var p = Project.init(gpa);
    defer p.deinit();
    p.settings = .{ .canvas = .{ 1080, 1920 }, .fps = 60 };
    try p.apply(.{ .add_track = .video });
    try p.apply(.{ .add_track = .audio });
    const a = try p.addSource(.{ .path = "/old/place/media/a.mp4", .duration = 10 * s_, .has_video = true, .has_audio = true });
    const t = try p.addText("Hello", .{ .size = 0.1, .box = 0.75 });
    try p.apply(.{ .place = .{ .track = 0, .source = a, .in = s_, .out = 4 * s_, .at = 0, .xf = .{ .scale = 0.5, .brightness = 0.3 }, .link = 7 } });
    try p.apply(.{ .place = .{ .track = 1, .source = a, .in = s_, .out = 4 * s_, .at = 0, .link = 7 } });
    try p.apply(.{ .add_track = .video });
    try p.apply(.{ .place = .{ .track = 2, .source = t, .in = 0, .out = 2 * s_, .at = s_ } });
    var k: Project.Keys = .{};
    _ = k.put(.{ .t = 2 * s_, .xf = .{ .x = 0.25 }, .ease = .hold }, 0);
    try p.apply(.{ .set_keys = .{ .clip = p.tracks.items[0].clips.items[0].id, .keys = k } });
    _ = p.camera.keys.put(.{ .t = s_, .xf = .{ .scale = 2 } }, 0);

    const bytes = try save(gpa, &p, "/old/place/edit.nurnami");
    defer gpa.free(bytes);
    // Moved: /old/place/* → /new/spot/* (the relative path finds the media).
    const Fs = struct {
        fn exists(_: *anyopaque, path: []const u8) bool {
            return std.mem.eql(u8, path, "/new/spot/media/a.mp4");
        }
    };
    var dummy: u8 = 0;
    var missing: std.ArrayList(Project.SourceId) = .empty;
    defer missing.deinit(gpa);
    var q = try load(gpa, bytes, "/new/spot/edit.nurnami", .{ .ctx = &dummy, .exists = Fs.exists }, &missing);
    defer q.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing.items.len);
    try std.testing.expectEqualStrings("/new/spot/media/a.mp4", q.sources.items[0].path);
    try std.testing.expectEqualStrings("Hello", q.sources.items[1].path);
    try std.testing.expectEqual(@as(f32, 0.75), q.sources.items[1].text.?.box);
    try std.testing.expectEqual(@as(u32, 60), q.settings.fps);
    try std.testing.expectEqual(@as(u32, 1920), q.settings.canvas[1]);
    try std.testing.expectEqual(@as(usize, 3), q.tracks.items.len);
    const c0 = q.tracks.items[0].clips.items[0];
    try std.testing.expectEqual(@as(f32, 0.5), c0.xf.scale);
    try std.testing.expectEqual(@as(u64, 7), c0.link);
    try std.testing.expectEqual(@as(u8, 1), c0.keys.n);
    try std.testing.expectEqual(Project.Ease.hold, c0.keys.items[0].ease);
    try std.testing.expectEqual(@as(f32, 2), q.camera.keys.items[0].xf.scale);
    try std.testing.expectEqual(p.next_id, q.next_id);
    // Not found anywhere: listed as missing, path kept.
    const None = struct {
        fn exists(_: *anyopaque, _: []const u8) bool {
            return false;
        }
    };
    var missing2: std.ArrayList(Project.SourceId) = .empty;
    defer missing2.deinit(gpa);
    var r = try load(gpa, bytes, "/elsewhere/x.nurnami", .{ .ctx = &dummy, .exists = None.exists }, &missing2);
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), missing2.items.len);
}

test "save: markers come back" {
    const gpa = std.testing.allocator;
    var p = Project.init(gpa);
    defer p.deinit();
    _ = p.markers.put(Project.Marker.named(3 * std.time.ns_per_s, "chorus", 4), 0);
    const bytes = try save(gpa, &p, "/tmp/x.nurnami");
    defer gpa.free(bytes);
    var missing: std.ArrayList(Project.SourceId) = .empty;
    defer missing.deinit(gpa);
    var dummy: u8 = 0;
    var q = try load(gpa, bytes, "/tmp/x.nurnami", .{ .ctx = &dummy, .exists = struct {
        fn f(_: *anyopaque, _: []const u8) bool {
            return true;
        }
    }.f }, &missing);
    defer q.deinit();
    try std.testing.expectEqual(@as(u16, 1), q.markers.n);
    try std.testing.expectEqualStrings("chorus", q.markers.items[0].name());
    try std.testing.expectEqual(@as(u8, 4), q.markers.items[0].color);
}

fn anyExists(_: *anyopaque, _: []const u8) bool {
    return true;
}

test "load: the link counter comes back (and is derived for older files)" {
    const gpa = std.testing.allocator;
    var p = Project.init(gpa);
    defer p.deinit();
    try p.apply(.{ .add_track = .video });
    const a = try p.addSource(.{ .path = "/m/a.mp4", .duration = 10 * std.time.ns_per_s, .has_video = true, .has_audio = false });
    const l = p.newLink();
    try p.apply(.{ .place = .{ .track = 0, .source = a, .in = 0, .out = std.time.ns_per_s, .at = 0, .link = l } });
    const bytes = try save(gpa, &p, "/m/x.nurnami");
    defer gpa.free(bytes);
    var dummy: u8 = 0;
    var missing: std.ArrayList(Project.SourceId) = .empty;
    defer missing.deinit(gpa);
    var q = try load(gpa, bytes, "/m/x.nurnami", .{ .ctx = &dummy, .exists = anyExists }, &missing);
    defer q.deinit();
    try std.testing.expect(q.newLink() > l);
    // A file from before the counter was saved: past its largest link.
    const old_bytes = ".{ .nurnami_project = 1, .sources = .{.{ .path = \"/m/a.mp4\", .duration = 10000000000, .has_video = true, .has_audio = false }}, .tracks = .{.{ .kind = .video, .clips = .{.{ .id = 1, .link = 1099511627777, .source = 0, .in = 0, .out = 1000000000, .at = 0 }} }}, .next_id = 2 }\n";
    var r = try load(gpa, old_bytes, "/m/x.nurnami", .{ .ctx = &dummy, .exists = anyExists }, &missing);
    defer r.deinit();
    try std.testing.expect(r.newLink() > 1099511627777);
}

test "load: a version 1 shape's size moves into its clips' stretch" {
    const gpa = std.testing.allocator;
    const bytes = ".{ .nurnami_project = 1, .sources = .{.{ .path = \"rect\", .duration = 3600000000000, .has_video = true, .has_audio = false, .shape = .{ .w = 0.5 } }}, .tracks = .{.{ .kind = .video, .clips = .{.{ .id = 1, .xf = .{ .stretch_x = 2 }, .source = 0, .in = 0, .out = 1000000000, .at = 0 }} }}, .next_id = 2 }\n";
    var dummy: u8 = 0;
    var missing: std.ArrayList(Project.SourceId) = .empty;
    defer missing.deinit(gpa);
    var q = try load(gpa, bytes, "/m/x.nurnami", .{ .ctx = &dummy, .exists = anyExists }, &missing);
    defer q.deinit();
    const c = q.tracks.items[0].clips.items[0];
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), c.xf.stretch_x, 1e-6); // 2 × 0.5
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), c.xf.stretch_y, 1e-6); // the old default height
}

test "load: overlapping clips are refused" {
    const gpa = std.testing.allocator;
    const bytes = ".{ .nurnami_project = 2, .sources = .{.{ .path = \"/m/a.mp4\", .duration = 10000000000, .has_video = true, .has_audio = false }}, .tracks = .{.{ .kind = .video, .clips = .{ .{ .id = 1, .source = 0, .in = 0, .out = 2000000000, .at = 0 }, .{ .id = 2, .source = 0, .in = 0, .out = 2000000000, .at = 1000000000 } } }}, .next_id = 3 }\n";
    var dummy: u8 = 0;
    var missing: std.ArrayList(Project.SourceId) = .empty;
    defer missing.deinit(gpa);
    try std.testing.expectError(error.BadProject, load(gpa, bytes, "/m/x.nurnami", .{ .ctx = &dummy, .exists = anyExists }, &missing));
}
