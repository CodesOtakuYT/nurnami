//! A multi-track editing session: a timeline.Project (tracks of clips placed
//! freely), the player playing it (runtime.Player.createProject: video tracks as
//! stacked lanes, audio tracks mixed), and thumbnails of every file.
//!
//! Every edit is an `Op` through `apply`; after one, each track is turned into the
//! player's edit list (its clips with gaps between, padded to the project's
//! length) and the player lands at the playhead again. Cuts land on the frame on
//! screen. What happened is told to the host (Session.Host).
const ProjectSession = @This();
const std = @import("std");
const rtm = @import("runtime");
const media = rtm.media;
const gpu = rtm.gpu;
const VectorLayers = @import("VectorLayers.zig");
const Scene = @import("Scene.zig");
const Export = @import("Export.zig");
const timeline = @import("timeline");
const Project = @import("timeline").Project;
const Session = @import("Session.zig");

pub const Note = Session.Note;
pub const Host = Session.Host;

pub const Op = union(enum) {
    /// Cut the selected clips (and their linked partners) at the playhead, else
    /// every clip under it.
    split,
    /// Delete the selection (`ripple`: their tracks' later clips close the gaps).
    remove: struct { ripple: bool = false },
    copy,
    cut,
    /// What was copied, at the playhead (each clip on its track if free there,
    /// else one with room, else a new one).
    paste,
    /// The selection again, right after itself.
    duplicate,
    /// The selection (with links) earlier / later by frames.
    nudge: i32,
    /// A span of a file at the playhead, its video on the first video track and
    /// its audio on the first audio track (linked): `insert` pushes everything
    /// from the playhead on (every track) later by its length; `overwrite`
    /// replaces what's under it on those tracks.
    insert: Span,
    overwrite: Span,
    toggle_select: Project.ClipId,
    select_all,
    toggle_snap,
    /// The selected clip starts / ends at the frame on screen (it ends half a
    /// frame past the playhead, so the frame on screen is its last; it starts on
    /// the playhead exactly).
    trim_in,
    trim_out,
    /// Move / trim a clip (from the timeline view's drags): the selection and
    /// links move by the same amount, linked clips trim alike — unless `alone`.
    move: struct { clip: Project.ClipId, track: usize, at: i64, alone: bool = false },
    set_in: struct { clip: Project.ClipId, in: i64, alone: bool = false },
    set_out: struct { clip: Project.ClipId, out: i64, alone: bool = false },
    add_track: Project.Kind,
    /// A whole file at timeline time `at`: its video on the first video track with
    /// room there (a new one on top if none), its audio likewise.
    place: struct { source: Project.SourceId, at: i64 },
    /// A clip's place in the picture (one undo step: sent when a drag ends).
    transform: struct { clip: Project.ClipId, xf: Project.Transform },
    gain: struct { track: usize, gain: f32 },
    toggle_mute: usize,
    /// An empty track, deleted.
    remove_track: usize,
    undo,
    redo,
    /// The virtual camera (with keys: the key at the playhead).
    camera: Project.Transform,
    /// The camera's keyframe at the playhead: added or removed.
    toggle_camera_key,
    /// The clip's keyframe at the playhead: added (its transform there) or removed.
    toggle_key: ?Project.ClipId,
    /// How the clip's key `index` goes on to the next.
    key_ease: struct { clip: Project.ClipId, index: usize, ease: Project.Ease },
    /// A property's stopwatch: animate it (a key at the playhead with its value
    /// now) or stop animating it (it keeps its value at the playhead). `clip`
    /// null: the camera. `field`: an index in Project.animated.
    toggle_anim: struct { clip: ?Project.ClipId, field: u8 },
    /// A property's key at the playhead: added (its value now) or removed.
    key_field: struct { clip: ?Project.ClipId, field: u8 },
    /// A marker at the playhead (or, on one already, removed).
    toggle_marker,
    /// The playhead to the previous / next marker.
    jump_marker: i32,
    /// A marker's name and colour (by its index).
    set_marker: struct { index: usize, label: []const u8, color: u8 },
    /// The playhead to the selected clip's previous / next keyframe.
    jump_key: i32,
    /// The canvas and frame rate (one undo step; a new canvas remakes the player).
    settings: Project.Settings,
    /// The project rendered to a file (next to its first file: <name>-edit-N.mp4).
    export_project: Export.Settings,
    /// Stop the export running (the file is left as far as it got).
    cancel_export,
    /// A title (5 s) at the playhead, on top of every picture.
    add_text: []const u8,
    /// A file out of the media bin, with every clip of it (one undo step).
    remove_source: Project.SourceId,
    /// A shape (5 s) at the playhead, on top of every picture.
    add_shape: Project.ShapeKind,
    /// A shape clip's look.
    set_shape: struct { clip: Project.ClipId, style: Project.ShapeStyle },
    /// A text clip's words and look.
    set_text: struct { clip: Project.ClipId, words: []const u8, style: Project.TextStyle },
    /// Fade the clip out and the one right after it in (0.5 s each): one step.
    dip_to_black: Project.ClipId,
    /// Select a clip (null: none).
    select: ?Project.ClipId,
    /// Timeline time; `scrub` while dragging.
    seek: struct { t: i64, scrub: bool = false },
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
heap: *gpu.Heap,
host: Host,
project: Project,
player: *rtm.Player,
/// Thumbnails per source (null: a file without video, or they failed).
thumbs: std.ArrayList(?*media.Thumbnails) = .empty,
/// Each source's picture size (0×0 without video), for placing it in the canvas.
sizes: std.ArrayList([2]u32) = .empty,
/// Per source: deeper than 8 bits.
deeps: std.ArrayList(bool) = .empty,
/// Each source's audio on the GPU (null without audio): the timeline's waveforms now, more processing later.
waves: std.ArrayList(?*media.GpuAudio) = .empty,
/// The primary selected clip (the inspector's, the handles'), and the whole
/// selection (it included).
selected: ?Project.ClipId = null,
sel: std.ArrayList(Project.ClipId) = .empty,
clipboard: std.ArrayList(Copied) = .empty,
/// Drags snap to the playhead and clip edges.
snap: bool = true,
canvas: [2]u32,
/// How it was made (the player is remade with these when a project replaces it).
opts: Options,
/// Bumped when the whole project is replaced (documents: a new version line).
epoch: u64 = 0,
/// Audio clips' waveforms, drawn on the GPU (GpuAudio.recordDraw) into an image
/// per clip; the timeline asks for them each frame (`wantWave`), `renderWaves`
/// draws what changed before the UI draws.
wave_shader: ?gpu.Shader.Ref = null,
wave_imgs: std.AutoHashMapUnmanaged(Project.ClipId, WaveImage) = .empty,
wave_wants: std.ArrayList(WaveWant) = .empty,
/// Images outgrown (freed with the session: a frame in flight may still read them).
wave_retired: std.ArrayList(WaveImage) = .empty,
/// What each player video lane shows (bottom → top), from the last build: a
/// track's clips, or the incoming heads of its dissolves (an auxiliary lane right
/// above it).
lanes: std.ArrayList(Lane) = .empty,
/// Dissolves as built: on `track`, clip `a` into `b` across [cut − half, cut + half).
dissolves: std.ArrayList(Dissolve) = .empty,
/// Shapes and titles, drawn as vectors for the output each frame.
vectors: VectorLayers,
rt: *rtm.Runtime,
device: *rtm.Device,
/// The export running, and where it writes (owned).
exporting: ?*Export = null,
/// The last export's outcome (published: what it did, read by the interface
/// and tests). Its path is owned.
last_export: ?struct { path: []u8, outcome: enum { done, failed, cancelled }, report: Export.Report, err: ?anyerror = null } = null,
export_path: ?[]u8 = null,
/// What's shown live and isn't the project's yet — a transform or the camera
/// being dragged, a shape's look while a slider moves, a title's words while
/// they're typed: composited each vsync, never an edit (nor a source) until
/// committed as one (`apply`). Changed only through `preview*` and
/// `cancelLive`; dropped whenever the project is replaced or undone.
live: Scene.Live = .{},
/// The bytes of `live.words`.
live_words: std.ArrayList(u8) = .empty,
/// Camera mode: the monitor shows the whole scene (no camera), the camera's
/// frame drawn over it to move, zoom and roll. Exports always go through it.
camera_view: bool = false,

pub const Options = struct {
    /// Files placed one after another on V1 / A1.
    files: []const []const u8,
    parent: *rtm.Layer,
    letterbox: rtm.flex.Node,
    width: u32,
    height: u32,
    /// The face titles are set in.
    font: []const u8,
};

pub fn init(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, o: Options, host: Host) !ProjectSession {
    var p = Project.init(gpa);
    errdefer p.deinit();
    try p.apply(.{ .add_track = .video });
    try p.apply(.{ .add_track = .audio });
    var canvas: ?[2]u32 = null;
    var at: i64 = 0;
    for (o.files) |f| {
        const info = try media.tracks.probe(gpa, f);
        const abs = try absolutePath(gpa, o.parent.rt, f);
        defer gpa.free(abs);
        const src = try p.addSource(.{ .path = abs, .duration = info.duration, .has_video = info.has_video, .has_audio = info.has_audio });
        // A file's video and audio, linked.
        const link = p.newLink();
        if (info.has_video) {
            if (canvas == null) canvas = info.size;
            try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 0, .out = info.duration, .at = at, .link = link } });
        }
        if (info.has_audio) try p.apply(.{ .place = .{ .track = 1, .source = src, .in = 0, .out = info.duration, .at = at, .link = link } });
        at += info.duration;
    }
    p.clearHistory(); // the starting point isn't undoable
    if (canvas) |cv| p.settings.canvas = cv; // the first picture's size
    var s: ProjectSession = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .host = host, .project = p, .player = undefined, .canvas = p.settings.canvas, .opts = o, .vectors = VectorLayers.init(gpa, o.font), .rt = o.parent.rt, .device = o.parent.device };
    try s.startPlayer(undefined);
    try s.startSources();
    return s;
}

/// The player for the project as it is (transforms bound to `ctx`: the session's
/// final address, or undefined until `attach`).
fn startPlayer(s: *ProjectSession, ctx: *anyopaque) !void {
    const b = try s.build();
    defer b.deinit(s.gpa);
    const files = try s.paths();
    defer s.gpa.free(files);
    const o = s.opts;
    s.player = try rtm.Player.createProject(o.parent.rt, o.parent, .{ .paths = files, .video = b.video, .audio = b.audio, .canvas = s.canvas, .deep = s.deep(), .width = o.width, .height = o.height, .letterbox = o.letterbox, .transforms = .{ .ctx = ctx, .at = transformAt, .image = imageAt, .prepare = prepareTexts, .camera = cameraAt } });
}

/// A file in the project is deeper than 8 bits (the canvas slots must keep it).
pub fn deep(s: *const ProjectSession) bool {
    for (s.deeps.items) |d| if (d) return true;
    return false;
}

/// Per source: its picture size, thumbnails and waveform (titles: none; a file
/// that can't be read — offline, reported when the project opened — none).
fn startSources(s: *ProjectSession) !void {
    for (s.project.sources.items) |src| {
        const file = !src.drawn();
        const info: ?media.tracks.Info = if (file) media.tracks.probe(s.gpa, src.path) catch |e| blk: {
            std.log.warn("{s}: {t} (offline)", .{ src.path, e });
            break :blk null;
        } else null;
        try s.sizes.append(s.gpa, if (info) |i| i.size else s.canvas);
        try s.deeps.append(s.gpa, if (info) |i| i.deep else false);
        const th: ?*media.Thumbnails = if (info != null and src.has_video) media.Thumbnails.start(s.gpa, s.ctx, s.heap, src.path, .{}) catch null else null;
        try s.thumbs.append(s.gpa, th);
        const wv: ?*media.GpuAudio = if (info != null and src.has_audio) media.GpuAudio.start(s.gpa, s.ctx, src.path, src.duration) catch null else null;
        try s.waves.append(s.gpa, wv);
    }
}

fn stopSources(s: *ProjectSession) void {
    for (s.thumbs.items) |t| if (t) |x| x.destroy();
    s.thumbs.clearRetainingCapacity();
    s.sizes.clearRetainingCapacity();
    s.deeps.clearRetainingCapacity();
    for (s.waves.items) |x| if (x) |wv| wv.destroy();
    s.waves.clearRetainingCapacity();
    var it = s.wave_imgs.valueIterator();
    while (it.next()) |w| s.freeWave(w.*);
    s.wave_imgs.clearRetainingCapacity();
    for (s.wave_retired.items) |w| s.freeWave(w);
    s.wave_retired.clearRetainingCapacity();
    s.wave_wants.clearRetainingCapacity();
}

/// Another project in its place (a document opened, a new one): the player, the
/// sources' thumbnails and waveforms, and the titles are remade; selection and
/// clipboard cleared.
pub fn replace(s: *ProjectSession, next: Project) !void {
    if (s.exporting) |e| {
        e.destroy();
        s.exporting = null;
    }
    s.ctx.device.deviceWaitIdle() catch {};
    s.player.destroy();
    s.stopSources();
    s.project.deinit();
    s.project = next;
    s.canvas = s.project.settings.canvas;
    s.sel.clearRetainingCapacity();
    s.selected = null;
    s.clipboard.clearRetainingCapacity();
    // (The player is gone: the previews just go.)
    s.live = .{};
    s.live_words.clearRetainingCapacity();
    s.epoch += 1;
    try s.startPlayer(s);
    try s.startSources();
}

/// Media are kept by absolute path (a project opens from anywhere: the file
/// must be there).
fn absolutePath(gpa: std.mem.Allocator, rt: *rtm.Runtime, path: []const u8) ![]u8 {
    const f = rt.files orelse return error.NoProcess;
    return f.absolute(gpa, path);
}

/// The canvas changed (settings, undo, redo): the player remade at it.
fn followSettings(s: *ProjectSession, at: i64) !void {
    if (std.meta.eql(s.canvas, s.project.settings.canvas)) return s.sync(at);
    s.ctx.device.deviceWaitIdle() catch {};
    s.player.destroy();
    s.canvas = s.project.settings.canvas;
    try s.startPlayer(s);
    try s.player.seek(std.math.clamp(at, 0, @max(0, s.player.duration() - 1)), .exact);
    s.player.setPaused(true);
}

/// The project as a document (store.Document): saved as ZON, loaded in its place.
pub fn codec(s: *ProjectSession) rtm.store.Document.Codec {
    return .{ .ctx = s, .save = docSave, .load = docLoad, .version = docVersion, .reset = docReset };
}

/// A new, empty project (its settings as the one it replaces).
fn docReset(ctx: *anyopaque) anyerror!void {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    var p = Project.init(s.gpa);
    errdefer p.deinit();
    p.settings = s.project.settings;
    try p.apply(.{ .add_track = .video });
    try p.apply(.{ .add_track = .audio });
    p.clearHistory();
    try s.replace(p);
}

fn docSave(ctx: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    return timeline.save.save(gpa, &s.project, path);
}

fn docLoad(ctx: *anyopaque, bytes: []const u8, path: []const u8) anyerror!void {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    var missing: std.ArrayList(Project.SourceId) = .empty;
    defer missing.deinit(s.gpa);
    const Fs = struct {
        fn exists(c: *anyopaque, p: []const u8) bool {
            const ss: *ProjectSession = @ptrCast(@alignCast(c));
            const f = ss.rt.files orelse return false;
            return f.exists(p);
        }
    };
    const next = try timeline.save.load(s.gpa, bytes, path, .{ .ctx = s, .exists = Fs.exists }, &missing);
    try s.replace(next);
    if (missing.items.len > 0) s.sayf(.failed, "{d} file{s} not found (kept as offline)", .{ missing.items.len, if (missing.items.len == 1) "" else "s" });
}

/// Which state the document is in (undo back to the saved state is saved).
fn docVersion(ctx: *anyopaque) u64 {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    return s.project.state +% (s.epoch << 40);
}

pub const Lane = Scene.Lane;
pub const Dissolve = Scene.Dissolve;

pub const WaveImage = struct {
    id: gpu.ImageId,
    storage: gpu.Heap.Index,
    sampled: gpu.Heap.Index,
    cap: [2]u32,
    /// What it holds: source range and size drawn, and whether the audio was
    /// complete then (else it's redrawn as more is decoded).
    key: WaveWant = undefined,
    complete: bool = false,
};

pub const WaveWant = struct { clip: Project.ClipId, source: Project.SourceId, t0: i64, t1: i64, size: [2]u32 };

/// The timeline wants clip `w.clip`'s waveform over source [t0, t1) at `size`
/// pixels; returns what's drawn for it so far (heap slot, the drawn part's uv).
pub fn wantWave(s: *ProjectSession, w: WaveWant) ?struct { sampled: gpu.Heap.Index, uv: [2]f32 } {
    s.wave_wants.append(s.gpa, w) catch return null;
    const img = s.wave_imgs.get(w.clip) orelse return null;
    if (img.key.size[0] == 0) return null;
    return .{ .sampled = img.sampled, .uv = .{ @as(f32, @floatFromInt(img.key.size[0])) / @as(f32, @floatFromInt(img.cap[0])), @as(f32, @floatFromInt(img.key.size[1])) / @as(f32, @floatFromInt(img.cap[1])) } };
}

/// Draw the waveforms wanted this frame that changed (or whose audio is still
/// decoding) into their images, ready for fragment sampling. Records into `cmd`
/// (the UI's frame); clears the wants.
pub fn renderWaves(s: *ProjectSession, cmd: gpu.vk.CommandBufferProxy) !void {
    defer s.wave_wants.clearRetainingCapacity();
    if (s.wave_wants.items.len == 0) return;
    const ctx = s.ctx;
    if (s.wave_shader == null) s.wave_shader = try media.GpuAudio.createDrawShader(ctx);
    var drew = false;
    s.heap.bind(cmd);
    for (s.wave_wants.items) |w| {
        const audio = s.waves.items[w.source] orelse continue;
        const gop = try s.wave_imgs.getOrPut(s.gpa, w.clip);
        var fresh = !gop.found_existing;
        if (!fresh and (gop.value_ptr.cap[0] < w.size[0] or gop.value_ptr.cap[1] < w.size[1])) {
            try s.wave_retired.append(s.gpa, gop.value_ptr.*);
            fresh = true;
        }
        if (fresh) {
            const cap: [2]u32 = .{ std.mem.alignForward(u32, w.size[0], 256), std.mem.alignForward(u32, w.size[1], 16) };
            const id = try ctx.resources.createImage(ctx, "editor: waveform", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = cap[0], .height = cap[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
            const img = ctx.resources.get(.image, id);
            img.initBarrier(cmd, gpu.Scope.compute_write);
            gop.value_ptr.* = .{ .id = id, .storage = try s.heap.image(ctx, .storage, img.handle, img.format), .sampled = try s.heap.image(ctx, .sampled, img.handle, img.format), .cap = cap, .key = .{ .clip = w.clip, .source = w.source, .t0 = 0, .t1 = 0, .size = .{ 0, 0 } } };
        }
        const wi = gop.value_ptr;
        if (wi.complete and std.meta.eql(wi.key, w)) continue;
        const complete = audio.done();
        // The frame before may still sample it: its draws come first.
        gpu.barrier(cmd, gpu.Scope.fragment_sample, gpu.Scope.compute_write);
        audio.recordDraw(cmd, s.wave_shader.?, w.t0, w.t1, wi.storage, w.size, .{ 0.42, 0.86, 0.6, 0.9 });
        wi.key = w;
        wi.complete = complete;
        drew = true;
    }
    if (drew) gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.fragment_sample);
}

fn freeWave(s: *ProjectSession, w: WaveImage) void {
    s.heap.release(w.storage);
    s.heap.release(w.sampled);
    s.ctx.resources.destroy(s.ctx, .image, w.id);
}

/// Call once the session is at its final address (the compositor asks it for
/// transforms).
pub fn attach(s: *ProjectSession) void {
    s.player.comp.?.transforms = .{ .ctx = s, .at = transformAt, .image = imageAt, .prepare = prepareTexts, .camera = cameraAt };
}

/// A title shown with `words` while they're typed (null clip: as it is). Only
/// shown: nothing in the project changes until `set_text` commits them.
pub fn previewWords(s: *ProjectSession, clip: ?Project.ClipId, words: []const u8) !void {
    defer s.player.invalidate();
    const id = clip orelse {
        s.live.words = null;
        return;
    };
    s.live_words.clearRetainingCapacity();
    try s.live_words.appendSlice(s.gpa, words);
    s.live.words = .{ .clip = id, .words = s.live_words.items };
}

/// A title's words as shown now (live while typed).
pub fn shownWords(s: *const ProjectSession, c: Project.Clip) []const u8 {
    if (s.live.words) |l| if (l.clip == c.id) return l.words;
    return s.project.sources.items[c.source].path;
}

/// A title shown with `style` while it's being adjusted (null: as it is).
pub fn previewTextStyle(s: *ProjectSession, clip: ?Project.ClipId, style: Project.TextStyle) void {
    s.live.text_style = if (clip) |c| .{ .clip = c, .style = style } else null;
    s.player.invalidate();
}

/// A title clip's look as shown (live while adjusted).
pub fn shownTextStyle(s: *const ProjectSession, c: Project.Clip) Project.TextStyle {
    if (s.live.text_style) |l| if (l.clip == c.id) return l.style;
    return s.project.sources.items[c.source].text orelse .{};
}

/// A shape shown with `style` while it's being adjusted (null: as it is).
pub fn previewStyle(s: *ProjectSession, clip: ?Project.ClipId, style: Project.ShapeStyle) void {
    s.live.style = if (clip) |c| .{ .clip = c, .style = style } else null;
    s.player.invalidate();
}

/// A shape clip's look as shown (live while adjusted).
pub fn shownStyle(s: *const ProjectSession, clip: Project.ClipId, style: Project.ShapeStyle) Project.ShapeStyle {
    if (s.live.style) |l| if (l.clip == clip) return l.style;
    return style;
}

/// Show `xf` for `clip` now (a drag in progress), or stop (null).
pub fn preview(s: *ProjectSession, clip: ?Project.ClipId, xf: Project.Transform) void {
    s.live.xf = if (clip) |c| .{ .clip = c, .xf = xf } else null;
    s.player.invalidate();
}

/// A clip's fades shown while their nodes are dragged (its animation plays on).
pub fn previewFades(s: *ProjectSession, clip: ?Project.ClipId, fade_in: f32, fade_out: f32) void {
    s.live.fades = if (clip) |c| .{ .clip = c, .fade_in = fade_in, .fade_out = fade_out } else null;
    s.player.invalidate();
}

/// The camera shown live while dragged (null: as it is).
pub fn previewCamera(s: *ProjectSession, xf: ?Project.Transform) void {
    s.live.camera = xf;
    s.player.invalidate();
}

/// Every preview dropped: the project shown as it is.
pub fn cancelLive(s: *ProjectSession) void {
    s.live = .{};
    s.live_words.clearRetainingCapacity();
    s.player.invalidate();
}

/// A clip's transform as shown now (the live one while it's being dragged).
pub fn shownTransform(s: *const ProjectSession, c: Project.Clip) Project.Transform {
    return s.xfAt(c, s.playhead());
}

/// A clip's transform at timeline time `t`: the one being dragged, else its own
/// (animated by its keyframes).
pub fn xfAt(s: *const ProjectSession, c: Project.Clip, t: i64) Project.Transform {
    return s.scene().xfAt(c, t);
}

/// Keys within half a frame (60 fps) are the same key.
pub const key_tol: i64 = std.time.ns_per_s / 120;
/// A change from `now` (as shown) to `want`: each animated property that
/// changed and is animated goes into its key at `t`; the rest into `base`.
fn splitChange(base: *Project.Transform, keys: *Project.Keys, now: Project.Transform, want: Project.Transform, t: i64) void {
    inline for (Project.animated, 0..) |f, fi| {
        const v = @field(want, f);
        if (v != @field(now, f)) {
            if (keys.animates(fi)) _ = keys.setField(fi, t, v, key_tol) else @field(base, f) = v;
        }
    }
    // Not animatable (fades, dissolve …): the base.
    inline for (@typeInfo(Project.Transform).@"struct".field_names) |name| {
        const animatable = comptime for (Project.animated) |a| {
            if (std.mem.eql(u8, a, name)) break true;
        } else false;
        if (!animatable) @field(base, name) = @field(want, name);
    }
}

fn fieldOf(xf: Project.Transform, fi: usize) f32 {
    inline for (Project.animated, 0..) |f, i| if (i == fi) return @field(xf, f);
    unreachable;
}

fn copyField(dst: *Project.Transform, src: Project.Transform, fi: usize) void {
    inline for (Project.animated, 0..) |f, i| if (i == fi) {
        @field(dst, f) = @field(src, f);
    };
}

/// How many marker colours there are (the interface's palette).
pub const marker_colors = 6;

/// The marker the playhead is on (within half a frame), if any.
pub fn markerHere(s: *const ProjectSession) ?usize {
    return s.project.markers.find(s.playhead(), @divTrunc(s.frameNs(), 2));
}

/// The selected clip's key index at the playhead, if any.
pub fn keyHere(s: *const ProjectSession, c: Project.Clip) ?usize {
    return c.keys.find(c.sourceAt(s.playhead()), key_tol);
}

/// The compositor asks: lane `lane` at media time `t` — the transform of the clip
/// it shows there, with its fades (and a dissolve's ramp) in the opacity.
fn transformAt(ctx: *anyopaque, lane: usize, t: i64) media.Composite.Transform {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    return s.scene().laneTransform(lane, s.wrap(t));
}

/// Media time → timeline time (the player loops).
fn wrap(s: *const ProjectSession, t: i64) i64 {
    const total = s.player.duration();
    return if (total > 0) @mod(t, total) else t;
}

/// The project as the lanes show it now (live drags included).
pub fn scene(s: *const ProjectSession) Scene {
    return .{ .project = &s.project, .lanes = s.lanes.items, .dissolves = s.dissolves.items, .live = s.live };
}

/// The camera at timeline time `t` (the one being dragged, if it is).
pub fn cameraXf(s: *const ProjectSession, t: i64) Project.Transform {
    return s.scene().cameraXf(t);
}

fn cameraAt(ctx: *anyopaque, t: i64) media.Composite.Camera {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    if (s.camera_view) return .{ .x = 0, .y = 0, .zoom = 1, .roll = 0 };
    return s.scene().camera(s.wrap(t));
}

/// A canvas point as the camera shows it: where scene point `q` lands in the frame.
/// The camera the monitor shows through: the project's, or none in camera mode.
fn shownCamera(s: *const ProjectSession) Project.Transform {
    return if (s.camera_view) .{} else s.cameraXf(s.playhead());
}

/// The scene points the output frame's corners show (TL, TR, BR, BL) — where
/// the camera looks — at the playhead.
pub fn cameraFrame(s: *const ProjectSession) [4][2]f32 {
    const cam = s.cameraXf(s.playhead());
    const inv = media.Composite.cameraMatrix(.{ .x = cam.x, .y = cam.y, .zoom = cam.scale, .roll = cam.rotation }, s.canvas).invert();
    const cs: [2]f32 = .{ @floatFromInt(s.canvas[0]), @floatFromInt(s.canvas[1]) };
    var out: [4][2]f32 = undefined;
    for ([4][2]f32{ .{ 0, 0 }, .{ cs[0], 0 }, .{ cs[0], cs[1] }, .{ 0, cs[1] } }, &out) |q, *o| o.* = inv.apply(q);
    return out;
}

/// The frame point showing scene point `q` (through the camera as shown).
pub fn throughCamera(s: *const ProjectSession, q: [2]f32) [2]f32 {
    const cam = s.shownCamera();
    return media.Composite.cameraMatrix(.{ .x = cam.x, .y = cam.y, .zoom = cam.scale, .roll = cam.rotation }, s.canvas).apply(q);
}

/// The inverse: the scene point shown at frame point `q`.
pub fn fromCamera(s: *const ProjectSession, q: [2]f32) [2]f32 {
    const cam = s.shownCamera();
    return media.Composite.cameraMatrix(.{ .x = cam.x, .y = cam.y, .zoom = cam.scale, .roll = cam.rotation }, s.canvas).invert().apply(q);
}

/// Camera mode on / off (the monitor shows the scene, or the camera's view).
pub fn setCameraView(s: *ProjectSession, on: bool) void {
    s.camera_view = on;
    s.player.invalidate();
}

fn isText(s: *const ProjectSession, src: Project.SourceId) bool {
    return s.project.sources.items[src].text != null;
}

/// Drawn by the editor (a title, a shape), not decoded from a file.
fn isDrawn(s: *const ProjectSession, src: Project.SourceId) bool {
    return s.project.sources.items[src].drawn();
}

/// The compositor asks: lane `lane`'s own picture at `t` — the drawing of the
/// shape or title it shows there (the scene decides), if any.
fn imageAt(ctx: *anyopaque, lane: usize, t: i64) ?gpu.Heap.Index {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    if (s.scene().drawnOn(lane, s.wrap(t)) == null) return null;
    return s.vectors.image(lane);
}

/// Before compositing: the shapes and titles on screen drawn for this output
/// (as vectors), each lane at the time its layer is composited at.
fn prepareTexts(ctx: *anyopaque, p: rtm.Compositor.Prepare) anyerror!void {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    const sc = s.scene();
    s.vectors.begin();
    for (0..s.lanes.items.len) |i| {
        const lt = if (i < p.times.len) p.times[i] orelse continue else p.t;
        const t = s.wrap(lt);
        const d = sc.drawnOn(i, t) orelse continue;
        try s.vectors.draw(p.ctx, p.heap, p.rec, p.cmd, i, d.drawing, sc.xfAt(d.clip, t), p.view, p.size);
    }
    s.vectors.end(p.ctx, p.heap, p.rec);
}

/// Export progress (0..1) while one runs.
pub fn exportProgress(s: *const ProjectSession) ?f32 {
    return if (s.exporting) |e| e.progress() else null;
}

/// Per frame: a finished export reports (and goes).
pub fn poll(s: *ProjectSession) void {
    const e = s.exporting orelse return;
    const st = e.state.load(.acquire);
    if (st == .running) return;
    const name = std.fs.path.basename(s.export_path.?);
    if (s.last_export) |l| s.gpa.free(l.path);
    s.last_export = .{
        .path = s.gpa.dupe(u8, s.export_path.?) catch @panic("oom"),
        .outcome = switch (st) {
            .done => .done,
            .failed => .failed,
            .cancelled => .cancelled,
            .running => unreachable,
        },
        .report = e.report,
        .err = e.err,
    };
    switch (st) {
        .done => {
            const r = e.report;
            if (r.gops > 0)
                s.sayf(.exported, "Exported {s} · {d} of {d} GOPs copied untouched", .{ name, r.gops_copied, r.gops })
            else
                s.sayf(.exported, "Exported {s}", .{name});
        },
        .failed => s.sayf(.failed, "Export failed: {t}", .{e.err.?}),
        .cancelled => s.sayf(.nothing, "Export stopped", .{}),
        .running => unreachable,
    }
    e.destroy();
    s.exporting = null;
}

/// A new file's path next to the project's first file: `fmt` (one {s}: `arg`)
/// then "-N.<ext>", N the first not taken. Caller owns it.
pub fn freshPath(s: *const ProjectSession, comptime fmt: []const u8, arg: []const u8) ![]u8 {
    return s.freshPathExt(fmt, arg, "mp4");
}

pub fn freshPathExt(s: *const ProjectSession, comptime fmt: []const u8, arg: []const u8, ext: []const u8) ![]u8 {
    const gpa = s.gpa;
    const first = for (s.project.sources.items) |x| {
        if (!x.drawn()) break x.path;
    } else ".";
    const dir = std.fs.path.dirname(first) orelse ".";
    var n: u32 = 1;
    while (true) : (n += 1) {
        const p = try std.fmt.allocPrint(gpa, "{s}/" ++ fmt ++ "-{d}.{s}", .{ dir, arg, n, ext });
        const pz = try gpa.dupeSentinel(u8, p, 0);
        defer gpa.free(pz);
        const linux = std.os.linux;
        if (linux.errno(linux.faccessat(linux.AT.FDCWD, pz, linux.F_OK, 0)) != .SUCCESS) return p; // free
        gpa.free(p);
    }
}

/// The project as it is now, rendered on another thread (smart: next to its
/// first file as <name>-edit-N.mkv; full: .mp4).
fn startExport(s: *ProjectSession, settings: Export.Settings) !void {
    if (s.exporting != null) return s.sayf(.refused, "Already exporting", .{});
    const gpa = s.gpa;
    const total = s.project.duration();
    if (total <= 0) return s.sayf(.refused, "Nothing to export", .{});
    const first = for (s.project.sources.items) |x| {
        if (!x.drawn()) break x.path;
    } else return s.sayf(.refused, "Nothing to export", .{});
    const out = try s.freshPathExt("{s}-edit", std.fs.path.stem(first), if (settings.mode == .smart) "mkv" else "mp4");
    errdefer gpa.free(out);
    const b = try s.build(); // also fills lanes/dissolves as exported
    var b_owned = true;
    defer if (b_owned) b.deinit(gpa);
    var project = try s.project.clone(gpa);
    errdefer project.deinit();
    const lanes = try gpa.dupe(Lane, s.lanes.items);
    errdefer gpa.free(lanes);
    const dissolves = try gpa.dupe(Dissolve, s.dissolves.items);
    errdefer gpa.free(dissolves);
    const files = try gpa.alloc([]u8, s.project.sources.items.len);
    var made: usize = 0;
    errdefer {
        for (files[0..made]) |p| gpa.free(p);
        gpa.free(files);
    }
    for (files, s.project.sources.items) |*p, x| {
        p.* = try gpa.dupe(u8, x.path);
        made += 1;
    }
    const job_out = try gpa.dupe(u8, out);
    errdefer gpa.free(job_out);
    s.exporting = try Export.start(gpa, s.device, .{
        .project = project,
        .lanes = lanes,
        .dissolves = dissolves,
        .paths = files,
        .video = b.video,
        .audio = b.audio,
        .canvas = s.canvas,
        .deep = s.deep(),
        .duration = total,
        .settings = st: {
            var x = settings;
            x.fps = s.project.settings.fps;
            break :st x;
        },
        .out = job_out,
        .font = s.opts.font,
    });
    b_owned = false;
    if (s.export_path) |p| gpa.free(p);
    s.export_path = out;
    s.sayf(.exporting, "Exporting {s}…", .{std.fs.path.basename(out)});
}

/// A text source, with the per-source lists the session keeps.
fn textSource(s: *ProjectSession, words: []const u8, style: Project.TextStyle) !Project.SourceId {
    const before = s.project.sources.items.len;
    const id = try s.project.addText(words, style);
    if (id >= before) {
        try s.thumbs.append(s.gpa, null);
        try s.sizes.append(s.gpa, s.canvas);
        try s.deeps.append(s.gpa, false);
        try s.waves.append(s.gpa, null);
    }
    return id;
}

fn shapeSource(s: *ProjectSession, style: Project.ShapeStyle) !Project.SourceId {
    const before = s.project.sources.items.len;
    const id = try s.project.addShape(style);
    if (id >= before) {
        try s.thumbs.append(s.gpa, null);
        try s.sizes.append(s.gpa, s.canvas);
        try s.deeps.append(s.gpa, false);
        try s.waves.append(s.gpa, null);
    }
    return id;
}

/// The player goes with its layers (the caller's window); thumbnails here.
pub fn deinit(s: *ProjectSession) void {
    if (s.last_export) |l| s.gpa.free(l.path);
    if (s.exporting) |e| e.destroy(); // stops it
    if (s.export_path) |p| s.gpa.free(p);
    s.vectors.deinit(s.ctx, s.heap);
    s.live_words.deinit(s.gpa);
    for (s.thumbs.items) |t| if (t) |x| x.destroy();
    s.thumbs.deinit(s.gpa);
    s.sizes.deinit(s.gpa);
    s.deeps.deinit(s.gpa);
    s.sel.deinit(s.gpa);
    s.clipboard.deinit(s.gpa);
    s.lanes.deinit(s.gpa);
    s.dissolves.deinit(s.gpa);
    for (s.waves.items) |x| if (x) |wv| wv.destroy();
    s.waves.deinit(s.gpa);
    // The GPU is idle by now (the caller's window went first).
    var it = s.wave_imgs.valueIterator();
    while (it.next()) |w| s.freeWave(w.*);
    s.wave_imgs.deinit(s.gpa);
    for (s.wave_retired.items) |w| s.freeWave(w);
    s.wave_retired.deinit(s.gpa);
    s.wave_wants.deinit(s.gpa);
    if (s.wave_shader) |sh| gpu.Shader.destroy(s.ctx, sh);
    s.project.deinit();
}

fn sayf(s: *ProjectSession, note: Note, comptime f: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    s.host.say(s.host.ctx, note, std.fmt.bufPrint(&buf, f, args) catch buf[0..0]);
}

fn paths(s: *const ProjectSession) ![]const []const u8 {
    const out = try s.gpa.alloc([]const u8, s.project.sources.items.len);
    for (out, s.project.sources.items) |*o, src| o.* = src.path;
    return out;
}

/// The project as the player's lists (see `build`).
const Built = struct {
    video: []media.EditList,
    audio: []rtm.Player.AudioTrack,

    fn deinit(b: Built, gpa: std.mem.Allocator) void {
        for (b.video) |l| l.deinit(gpa);
        gpa.free(b.video);
        for (b.audio) |x| x.list.deinit(gpa);
        gpa.free(b.audio);
    }
};

/// A dissolve's half length (ns) for clip `a` into the next clip `b` on its
/// track: its `dissolve` setting, as far as both have unused footage (a needs it
/// past its out, b before its in); 0: none.
fn dissolveHalf(s: *const ProjectSession, a: Project.Clip, b: Project.Clip) i64 {
    if (a.xf.dissolve <= 0 or b.at != a.end()) return 0;
    if (s.isDrawn(a.source) or s.isDrawn(b.source)) return 0; // titles and shapes fade instead
    const want: i64 = @intFromFloat(a.xf.dissolve * 0.5e9);
    const after = s.project.sources.items[a.source].duration - a.out;
    const half = @min(want, @min(after, b.in));
    return @max(0, @min(half, @min(@divTrunc(a.len(), 2), @divTrunc(b.len(), 2))));
}

fn fadeNs(sec: f32) i64 {
    return @intFromFloat(sec * 1e9);
}

/// The project as the player's lists: video lanes bottom → top (each track, and
/// right above it an auxiliary lane if it has dissolves), audio lanes likewise.
/// A dissolve plays the outgoing clip on past the cut and the incoming clip's
/// head on the auxiliary lane, fading in (audio: crossfading).
fn build(s: *ProjectSession) !Built {
    const gpa = s.gpa;
    // Every track is the project's length (an empty project plays a second of
    // nothing; a short one plays exactly as long as it is).
    const d = s.project.duration();
    const total = if (d > 0) d else std.time.ns_per_s;
    var video: std.ArrayList(media.EditList) = .empty;
    errdefer {
        for (video.items) |l| l.deinit(gpa);
        video.deinit(gpa);
    }
    var audio: std.ArrayList(rtm.Player.AudioTrack) = .empty;
    errdefer {
        for (audio.items) |a| a.list.deinit(gpa);
        audio.deinit(gpa);
    }
    s.lanes.clearRetainingCapacity();
    s.dissolves.clearRetainingCapacity();
    var main: std.ArrayList(media.EditList.Span) = .empty;
    defer main.deinit(gpa);
    var aux: std.ArrayList(media.EditList.Span) = .empty;
    defer aux.deinit(gpa);
    const gap = media.EditList.gap;
    for (s.project.tracks.items, 0..) |*t, ti| {
        main.clearRetainingCapacity();
        aux.clearRetainingCapacity();
        var cursor: i64 = 0; // main lane
        var acursor: i64 = 0; // auxiliary lane
        // A hidden video track shows nothing (all gap); a muted audio one is
        // mixed silent (it keeps its place).
        const clips: []const Project.Clip = if (t.kind == .video and t.muted) &.{} else t.clips.items;
        var shift_in: i64 = 0; // the previous dissolve took this much off this clip's head
        for (clips, 0..) |c, i| {
            const half = if (i + 1 < clips.len) s.dissolveHalf(c, clips[i + 1]) else 0;
            const at = c.at + shift_in;
            if (at > cursor) try main.append(gpa, .{ .source = gap, .in = 0, .out = at - cursor });
            // Audio crossfade: the outgoing part fades out over the dissolve.
            // A title isn't decoded: its lane plays nothing there (the
            // compositor shows its picture, imageAt).
            if (s.isDrawn(c.source)) {
                try main.append(gpa, .{ .source = gap, .in = 0, .out = c.len() });
                cursor = c.end();
                continue;
            }
            try main.append(gpa, .{ .source = c.source, .in = c.in + shift_in, .out = c.out + half, .fade_in = if (shift_in == 0) fadeNs(c.xf.fade_in) else 0, .fade_out = if (half > 0) 2 * half else fadeNs(c.xf.fade_out) });
            cursor = c.end() + half;
            shift_in = 0;
            if (half > 0) {
                const b = clips[i + 1];
                try s.dissolves.append(gpa, .{ .track = ti, .a = c.id, .b = b.id, .cut = c.end(), .half = half });
                const from = c.end() - half;
                if (from > acursor) try aux.append(gpa, .{ .source = gap, .in = 0, .out = from - acursor });
                try aux.append(gpa, .{ .source = b.source, .in = b.in - half, .out = b.in + half, .fade_in = 2 * half });
                acursor = c.end() + half;
                shift_in = half;
            }
        }
        if (total > cursor) try main.append(gpa, .{ .source = gap, .in = 0, .out = total - cursor });
        const list = try media.EditList.init(gpa, main.items);
        switch (t.kind) {
            .video => {
                try video.append(gpa, list);
                try s.lanes.append(gpa, .{ .track = ti, .aux = false });
            },
            .audio => try audio.append(gpa, .{ .list = list, .gain = t.gain, .muted = t.muted }),
        }
        if (aux.items.len > 0) {
            if (total > acursor) try aux.append(gpa, .{ .source = gap, .in = 0, .out = total - acursor });
            const al = try media.EditList.init(gpa, aux.items);
            switch (t.kind) {
                .video => {
                    try video.append(gpa, al);
                    try s.lanes.append(gpa, .{ .track = ti, .aux = true });
                },
                .audio => try audio.append(gpa, .{ .list = al, .gain = t.gain, .muted = t.muted }),
            }
        }
    }
    if (video.items.len == 0) {
        // The player needs a lane: one of nothing.
        try video.append(gpa, try media.EditList.init(gpa, &.{.{ .source = gap, .in = 0, .out = total }}));
        try s.lanes.append(gpa, .{ .track = 0, .aux = true });
    }
    return .{ .video = try video.toOwnedSlice(gpa), .audio = try audio.toOwnedSlice(gpa) };
}

/// The player plays the project as it is now, landing at timeline time `at`.
fn sync(s: *ProjectSession, at: i64) !void {
    const b = try s.build();
    defer b.deinit(s.gpa);
    const files = try s.paths();
    defer s.gpa.free(files);
    try s.player.setProject(files, b.video, b.audio, std.math.clamp(at, 0, @max(0, s.player.duration() - 1)));
}

/// Timeline time of the frame on screen.
pub fn playhead(s: *const ProjectSession) i64 {
    return s.player.position();
}

pub fn frameNs(s: *const ProjectSession) i64 {
    const f = s.player.view.queue.fps_ns;
    return if (f > 0) f else std.time.ns_per_s / 30;
}

pub const Span = struct { source: Project.SourceId, in: i64, out: i64 };

pub const Copied = struct {
    track: usize,
    source: Project.SourceId,
    in: i64,
    out: i64,
    /// Offset from the earliest copied clip.
    at: i64,
    xf: Project.Transform,
    /// Its animation (source times: valid as they are).
    keys: Project.Keys,
    link: u64,
};

pub fn isSelected(s: *const ProjectSession, id: Project.ClipId) bool {
    return std.mem.indexOfScalar(Project.ClipId, s.sel.items, id) != null;
}

fn setSelection(s: *ProjectSession, ids: []const Project.ClipId) !void {
    s.sel.clearRetainingCapacity();
    try s.sel.appendSlice(s.gpa, ids);
    s.selected = if (ids.len > 0) ids[0] else null;
}

/// The clips placed by the last edits (ids from `first` on) as the selection.
fn selectNew(s: *ProjectSession, first: Project.ClipId) !void {
    s.sel.clearRetainingCapacity();
    var id = first;
    while (id < s.project.next_id) : (id += 1) if (s.project.clip(id) != null) try s.sel.append(s.gpa, id);
    s.selected = if (s.sel.items.len > 0) s.sel.items[0] else null;
}

/// A clip's copy (for the clipboard or a duplicate), its start `first` earlier.
fn copyOf(p: *const Project, id: Project.ClipId, first: i64) Copied {
    const c = p.clip(id).?;
    return .{ .track = p.find(id).?.track, .source = c.source, .in = c.in, .out = c.out, .at = c.at - first, .xf = c.xf, .keys = c.keys, .link = c.link };
}

/// The clips an edit of `ids` touches: them and, unless `alone`, their linked
/// partners; each once, clips gone skipped.
fn expand(s: *ProjectSession, ids: []const Project.ClipId, alone: bool) ![]Project.ClipId {
    var out: std.ArrayList(Project.ClipId) = .empty;
    errdefer out.deinit(s.gpa);
    for (ids) |id| {
        if (s.project.clip(id) == null) continue;
        if (alone) {
            if (std.mem.indexOfScalar(Project.ClipId, out.items, id) == null) try out.append(s.gpa, id);
            continue;
        }
        const g = try s.project.group(s.gpa, id);
        defer s.gpa.free(g);
        for (g) |x| if (std.mem.indexOfScalar(Project.ClipId, out.items, x) == null) try out.append(s.gpa, x);
    }
    return out.toOwnedSlice(s.gpa);
}


pub fn apply(s: *ProjectSession, op: Op) !void {
    const p = &s.project;
    const gpa = s.gpa;
    const head = s.playhead();
    switch (op) {
        .split => {
            var ids: []Project.ClipId = undefined;
            if (s.sel.items.len > 0) {
                ids = try s.expand(s.sel.items, false);
            } else {
                var under: std.ArrayList(Project.ClipId) = .empty;
                errdefer under.deinit(gpa);
                for (p.tracks.items) |*t| if (t.clipAt(head)) |i| try under.append(gpa, t.clips.items[i].id);
                ids = try under.toOwnedSlice(gpa);
            }
            defer gpa.free(ids);
            // Those the playhead is inside; linked right parts share a new link.
            var edits: std.ArrayList(Project.Edit) = .empty;
            defer edits.deinit(gpa);
            var links: std.AutoHashMapUnmanaged(u64, u64) = .empty;
            defer links.deinit(gpa);
            for (ids) |id| {
                const c = p.clip(id).?;
                if (head - c.at < Project.min_clip or c.end() - head < Project.min_clip) continue;
                var right: u64 = 0;
                if (c.link != 0) {
                    const g = try links.getOrPut(gpa, c.link);
                    if (!g.found_existing) g.value_ptr.* = p.newLink();
                    right = g.value_ptr.*;
                }
                try edits.append(gpa, .{ .split = .{ .clip = id, .at = head, .right_link = right } });
            }
            if (edits.items.len == 0) return s.sayf(.refused, "Nothing under the playhead to split", .{});
            try p.applyAll(edits.items);
            try s.sync(head);
            s.sayf(.split, "Split {d} clip{s}", .{ edits.items.len, if (edits.items.len == 1) "" else "s" });
        },
        .remove => |r| {
            if (s.sel.items.len == 0) return s.sayf(.refused, "Select a clip first", .{});
            const ids = try s.expand(s.sel.items, false);
            defer gpa.free(ids);
            var edits: std.ArrayList(Project.Edit) = .empty;
            defer edits.deinit(gpa);
            for (ids) |id| try edits.append(gpa, .{ .remove = .{ .clip = id, .ripple = r.ripple } });
            try p.applyAll(edits.items);
            try s.setSelection(&.{});
            try s.sync(head);
            s.sayf(.removed, "Removed {d} clip{s}{s}", .{ ids.len, if (ids.len == 1) "" else "s", if (r.ripple) ", gaps closed" else "" });
        },
        .copy, .cut => {
            if (s.sel.items.len == 0) return s.sayf(.refused, "Select a clip first", .{});
            const ids = try s.expand(s.sel.items, false);
            defer gpa.free(ids);
            s.clipboard.clearRetainingCapacity();
            var first: i64 = std.math.maxInt(i64);
            for (ids) |id| first = @min(first, p.clip(id).?.at);
            for (ids) |id| try s.clipboard.append(gpa, copyOf(p, id, first));
            if (op == .cut) {
                var edits: std.ArrayList(Project.Edit) = .empty;
                defer edits.deinit(gpa);
                for (ids) |id| try edits.append(gpa, .{ .remove = .{ .clip = id } });
                try p.applyAll(edits.items);
                try s.setSelection(&.{});
                try s.sync(head);
            }
            s.sayf(.nothing, "{s} {d} clip{s}", .{ if (op == .cut) "Cut" else "Copied", ids.len, if (ids.len == 1) "" else "s" });
        },
        .paste => try s.pasteAt(head, "Pasted"),
        .duplicate => {
            if (s.sel.items.len == 0) return s.sayf(.refused, "Select a clip first", .{});
            // Shapes and titles: a copy at the same time on a track above (a
            // layer over it, as in a design tool), not after it.
            const graphics = for (s.sel.items) |id| {
                const c = p.clip(id) orelse break false;
                const src = p.sources.items[c.source];
                if (src.shape == null and src.text == null) break false;
            } else true;
            if (graphics) {
                // One step: every copy (its keys with it) and the tracks they need.
                var edits: std.ArrayList(Project.Edit) = .empty;
                defer edits.deinit(gpa);
                var placed: std.ArrayList(Placed) = .empty;
                defer placed.deinit(gpa);
                var tracks_n = p.tracks.items.len;
                for (s.sel.items) |id| {
                    const c = p.clip(id).?;
                    const from = p.find(id).?.track;
                    // The first video track above with room over [at, end).
                    const ti = for (from + 1..tracks_n) |i| {
                        const kind = if (i < p.tracks.items.len) p.tracks.items[i].kind else .video;
                        if (kind == .video and s.roomFor(i, c.at, c.len(), &.{}, placed.items)) break i;
                    } else blk: {
                        try edits.append(gpa, .{ .add_track = .video });
                        tracks_n += 1;
                        break :blk tracks_n - 1;
                    };
                    try placed.append(gpa, .{ .track = ti, .at = c.at, .len = c.len() });
                    try edits.append(gpa, .{ .place = .{ .track = ti, .source = c.source, .in = c.in, .out = c.out, .at = c.at, .xf = c.xf, .keys = c.keys } });
                }
                const first_new = p.next_id;
                p.applyAll(edits.items) catch |e| return s.refused(e);
                try s.selectNew(first_new);
                try s.sync(head);
                return s.sayf(.moved, "Duplicated onto a track above", .{});
            }
            // Right after itself (the clipboard stays as it is).
            const ids = try s.expand(s.sel.items, false);
            defer gpa.free(ids);
            var first: i64 = std.math.maxInt(i64);
            for (ids) |id| first = @min(first, p.clip(id).?.at);
            var copies: std.ArrayList(Copied) = .empty;
            defer copies.deinit(gpa);
            var end: i64 = 0;
            for (ids) |id| {
                const cp = copyOf(p, id, first);
                end = @max(end, cp.at + (cp.out - cp.in));
                try copies.append(gpa, cp);
            }
            try s.pasteCopies(copies.items, first + end, "Duplicated");
        },
        .nudge => |n| {
            if (s.sel.items.len == 0) return;
            const ids = try s.expand(s.sel.items, false);
            defer gpa.free(ids);
            const d = n * s.frameNs();
            var edits: std.ArrayList(Project.Edit) = .empty;
            defer edits.deinit(gpa);
            // Moving later: the latest first (so clips don't collide with each other).
            std.mem.sort(Project.ClipId, ids, ProjectAt{ .p = p, .later_first = d > 0 }, ProjectAt.less);
            for (ids) |id| {
                const c = p.clip(id).?;
                try edits.append(gpa, .{ .move = .{ .clip = id, .track = p.find(id).?.track, .at = c.at + d } });
            }
            p.applyAll(edits.items) catch |e| return s.refused(e);
            try s.sync(head);
        },
        .toggle_select => |id| {
            if (std.mem.indexOfScalar(Project.ClipId, s.sel.items, id)) |i| {
                _ = s.sel.orderedRemove(i);
                if (s.selected == id) s.selected = if (s.sel.items.len > 0) s.sel.items[0] else null;
            } else {
                try s.sel.append(gpa, id);
                s.selected = id;
            }
        },
        .select_all => {
            s.sel.clearRetainingCapacity();
            for (p.tracks.items) |*t| for (t.clips.items) |c| try s.sel.append(gpa, c.id);
            s.selected = if (s.sel.items.len > 0) s.sel.items[0] else null;
            s.sayf(.nothing, "Selected all {d} clips", .{s.sel.items.len});
        },
        .toggle_snap => {
            s.snap = !s.snap;
            s.sayf(.nothing, "Snapping {s}", .{if (s.snap) "on" else "off"});
        },
        .trim_in, .trim_out => {
            const id = s.selected orelse return s.sayf(.refused, "Select a clip first", .{});
            const c = p.clip(id) orelse return;
            if (head < c.at or head >= c.end()) return s.sayf(.refused, "The playhead isn't on the selected clip", .{});
            if (op == .trim_in) {
                try s.apply(.{ .set_in = .{ .clip = id, .in = c.sourceAt(head) } });
            } else try s.apply(.{ .set_out = .{ .clip = id, .out = c.sourceAt(head) + @divTrunc(s.frameNs(), 2) } });
        },
        .move => |m| {
            const c = p.clip(m.clip) orelse return;
            const d = @max(0, m.at) - c.at;
            const others = try s.expand(if (s.isSelected(m.clip)) s.sel.items else &.{m.clip}, m.alone);
            defer gpa.free(others);
            var edits: std.ArrayList(Project.Edit) = .empty;
            defer edits.deinit(gpa);
            std.mem.sort(Project.ClipId, others, ProjectAt{ .p = p, .later_first = d > 0 }, ProjectAt.less);
            // The dragged clip goes where it was dropped; the clips moving with it
            // (selection, links — a file's audio) keep their tracks if there's
            // room there, else take another track of their kind with room, else a
            // new one: moving a picture onto another layer never needs its sound's
            // track cleared by hand.
            const tracks_before = p.tracks.items.len;
            var added: std.ArrayList(Project.Kind) = .empty; // tracks to add first
            defer added.deinit(gpa);
            var placed: std.ArrayList(Placed) = .empty;
            defer placed.deinit(gpa);
            for (others) |id| {
                const o = p.clip(id).?;
                const at = o.at + d;
                const kind = p.tracks.items[p.find(id).?.track].kind;
                const tr = if (id == m.clip) m.track else blk: {
                    const own = p.find(id).?.track;
                    if (s.roomFor(own, at, o.len(), others, placed.items)) break :blk own;
                    for (0..tracks_before + added.items.len) |ti| {
                        const k = if (ti < tracks_before) p.tracks.items[ti].kind else added.items[ti - tracks_before];
                        if (k == kind and ti != own and s.roomFor(ti, at, o.len(), others, placed.items)) break :blk ti;
                    }
                    try added.append(gpa, kind);
                    break :blk tracks_before + added.items.len - 1;
                };
                try placed.append(gpa, .{ .track = tr, .at = at, .len = o.len() });
                try edits.append(gpa, .{ .move = .{ .clip = id, .track = tr, .at = at } });
            }
            if (added.items.len > 0) {
                // New tracks first, in the same undo step.
                var all: std.ArrayList(Project.Edit) = .empty;
                defer all.deinit(gpa);
                for (added.items) |k| try all.append(gpa, .{ .add_track = k });
                try all.appendSlice(gpa, edits.items);
                p.applyAll(all.items) catch |e| return s.refused(e);
            } else p.applyAll(edits.items) catch |e| return s.refused(e);
            try s.sync(head);
            s.sayf(.moved, "Moved {d} clip{s}", .{ others.len, if (others.len == 1) "" else "s" });
        },
        .set_in, .set_out => {
            const id = switch (op) {
                .set_in => |x| x.clip,
                .set_out => |x| x.clip,
                else => unreachable,
            };
            const alone = switch (op) {
                .set_in => |x| x.alone,
                .set_out => |x| x.alone,
                else => unreachable,
            };
            const c = p.clip(id) orelse return;
            const ids = try s.expand(&.{id}, alone);
            defer gpa.free(ids);
            var edits: std.ArrayList(Project.Edit) = .empty;
            defer edits.deinit(gpa);
            for (ids) |x| {
                const o = p.clip(x).?;
                try edits.append(gpa, switch (op) {
                    .set_in => |t| .{ .trim_in = .{ .clip = x, .in = o.in + (t.in - c.in) } },
                    .set_out => |t| .{ .trim_out = .{ .clip = x, .out = o.out + (t.out - c.out) } },
                    else => unreachable,
                });
            }
            p.applyAll(edits.items) catch |e| return s.refused(e);
            try s.sync(head);
            s.sayf(if (op == .set_in) .trimmed_in else .trimmed_out, "Trimmed", .{});
        },
        .insert, .overwrite => |x| try s.editSpan(x, op == .insert, head),
        .place => |x| {
            const src = p.sources.items[x.source];
            const len = src.duration;
            const link = p.newLink();
            var edits: std.ArrayList(Project.Edit) = .empty;
            defer edits.deinit(gpa);
            var added: usize = 0;
            inline for (.{ Project.Kind.video, Project.Kind.audio }) |k| if (if (k == .video) src.has_video else src.has_audio) {
                const ti = p.freeTrack(k, x.at, len, .{}) orelse blk: {
                    try edits.append(gpa, .{ .add_track = k });
                    added += 1;
                    break :blk p.tracks.items.len + added - 1;
                };
                try edits.append(gpa, .{ .place = .{ .track = ti, .source = x.source, .in = 0, .out = len, .at = x.at, .link = link } });
            };
            if (edits.items.len == 0) return s.sayf(.refused, "Nothing to place", .{});
            const first_new = p.next_id;
            p.applyAll(edits.items) catch |e| return s.refused(e);
            try s.setSelection(&.{first_new}); // the picture (placed first), or the sound
            try s.sync(head);
            s.sayf(.moved, "Placed {s}", .{std.fs.path.basename(src.path)});
        },
        .export_project => |st| try s.startExport(st),
        .cancel_export => if (s.exporting) |e| e.cancel.store(true, .release),
        .settings => |st| {
            p.apply(.{ .set_settings = st }) catch |e| return s.refused(e);
            try s.followSettings(head);
            s.sayf(.moved, "Project: {d}×{d}, {d} fps", .{ st.canvas[0], st.canvas[1], st.fps });
        },
        .add_text => |words| {
            const src = try s.textSource(words, .{});
            try s.placeOnTop(src, .{}, head);
            s.sayf(.moved, "Added a title", .{});
        },
        .remove_source => |src| {
            if (src >= p.sources.items.len) return;
            var n: usize = 0;
            for (p.tracks.items) |*t| for (t.clips.items) |c| {
                n += @intFromBool(c.source == src);
            };
            p.apply(.{ .set_removed = .{ .source = src, .removed = true } }) catch |e| return s.refused(e);
            try s.setSelection(&.{});
            try s.sync(head);
            const name = std.fs.path.basename(p.sources.items[src].path);
            if (n > 0) s.sayf(.removed, "Removed {s} and its {d} clip(s) (Ctrl+Z brings them back)", .{ name, n }) else s.sayf(.removed, "Removed {s}", .{name});
        },
        .add_shape => |kind| {
            var style: Project.ShapeStyle = .{ .kind = kind };
            if (kind == .line or kind == .arrow) style.stroke_w = 0.008;
            const src = try s.shapeSource(style);
            // Its size is its stretch (see ShapeStyle).
            const size = Project.ShapeStyle.defaultSize(kind, s.canvas);
            try s.placeOnTop(src, .{ .stretch_x = size[0], .stretch_y = size[1] }, head);
            s.sayf(.moved, "Added a {s}", .{@tagName(kind)});
        },
        .set_shape => |x| {
            s.live.style = null;
            if (!x.style.valid()) return s.sayf(.refused, "Not a shape that can be drawn", .{});
            // The one source the committed look needs (previews made none).
            const src = try s.shapeSource(x.style);
            p.apply(.{ .set_text = .{ .clip = x.clip, .source = src } }) catch |e| return s.refused(e);
            s.player.invalidate();
        },
        .set_text => |x| {
            s.live.words = null;
            if (x.words.len == 0) return s.sayf(.refused, "A title needs words", .{});
            const src = try s.textSource(x.words, x.style);
            p.apply(.{ .set_text = .{ .clip = x.clip, .source = src } }) catch |e| return s.refused(e);
            s.player.invalidate();
        },
        .camera => |xf| {
            s.live.camera = null;
            var cam = p.camera;
            splitChange(&cam.xf, &cam.keys, cam.at(head), xf, head);
            p.apply(.{ .set_camera = cam }) catch |e| return s.refused(e);
            s.player.invalidate();
        },
        .key_field => |x| {
            const fi: usize = x.field;
            if (fi >= Project.animated.len) return;
            if (x.clip) |id| {
                const c = p.clip(id) orelse return;
                if (head < c.at or head >= c.end()) return s.sayf(.refused, "The playhead isn't on this clip", .{});
                var k = c.keys;
                const st = c.sourceAt(head);
                if (k.fieldKey(fi, st, key_tol)) |i| {
                    k.items[i].mask &= ~Project.Keys.bit(fi);
                    if (k.items[i].mask == 0) k.remove(i);
                } else if (!k.setField(fi, st, fieldOf(c.transformAt(head), fi), key_tol)) return s.sayf(.refused, "At most {d} keyframes", .{Project.Keys.max});
                p.apply(.{ .set_keys = .{ .clip = id, .keys = k } }) catch |e| return s.refused(e);
            } else {
                var cam = p.camera;
                if (cam.keys.fieldKey(fi, head, key_tol)) |i| {
                    cam.keys.items[i].mask &= ~Project.Keys.bit(fi);
                    if (cam.keys.items[i].mask == 0) cam.keys.remove(i);
                } else if (!cam.keys.setField(fi, head, fieldOf(cam.at(head), fi), key_tol)) return s.sayf(.refused, "At most {d} keyframes", .{Project.Keys.max});
                p.apply(.{ .set_camera = cam }) catch |e| return s.refused(e);
            }
            s.player.invalidate();
        },
        .toggle_anim => |x| {
            const fi: usize = x.field;
            if (fi >= Project.animated.len) return;
            if (x.clip) |id| {
                const c = p.clip(id) orelse return;
                var k = c.keys;
                var base = c.xf;
                const now = c.transformAt(c.clampIn(head));
                const st = c.sourceAt(c.clampIn(head));
                if (k.animates(fi)) {
                    k.clearField(fi);
                    copyField(&base, now, fi); // it keeps its value here
                } else if (!k.setField(fi, st, fieldOf(now, fi), key_tol)) return s.sayf(.refused, "At most {d} keyframes", .{Project.Keys.max});
                p.applyAll(&.{ .{ .set_keys = .{ .clip = id, .keys = k } }, .{ .set_transform = .{ .clip = id, .xf = base } } }) catch |e| return s.refused(e);
            } else {
                var cam = p.camera;
                const now = cam.at(head);
                if (cam.keys.animates(fi)) {
                    cam.keys.clearField(fi);
                    copyField(&cam.xf, now, fi);
                } else if (!cam.keys.setField(fi, head, fieldOf(now, fi), key_tol)) return s.sayf(.refused, "At most {d} keyframes", .{Project.Keys.max});
                p.apply(.{ .set_camera = cam }) catch |e| return s.refused(e);
            }
            s.player.invalidate();
        },
        .toggle_marker => {
            var ms = p.markers;
            const tol = @divTrunc(s.frameNs(), 2);
            if (ms.find(head, tol)) |i| ms.remove(i) else {
                var name: [16]u8 = undefined;
                const label = std.fmt.bufPrint(&name, "Marker {d}", .{ms.n + 1}) catch "Marker";
                if (!ms.put(Project.Marker.named(head, label, @intCast(ms.n % marker_colors)), tol)) return s.sayf(.refused, "At most {d} markers", .{Project.Markers.max});
            }
            p.apply(.{ .set_markers = ms }) catch |e| return s.refused(e);
        },
        .jump_marker => |dir| {
            const tol = @divTrunc(s.frameNs(), 2);
            const m = p.markers.next(if (dir > 0) head + tol else head - tol, dir) orelse return s.sayf(.nothing, "No marker {s}", .{if (dir > 0) "after" else "before"});
            try s.player.seek(m.t, .exact);
        },
        .set_marker => |x| {
            if (x.index >= p.markers.n) return;
            var ms = p.markers;
            const t = ms.items[x.index].t;
            ms.items[x.index] = Project.Marker.named(t, x.label, x.color);
            if (std.meta.eql(ms.items[x.index], p.markers.items[x.index])) return;
            p.apply(.{ .set_markers = ms }) catch |e| return s.refused(e);
        },
        .toggle_camera_key => {
            var cam = p.camera;
            if (cam.keys.find(head, key_tol)) |i| cam.keys.remove(i) else if (!cam.keys.put(.{ .t = head, .xf = cam.at(head) }, key_tol)) return s.sayf(.refused, "At most {d} keyframes", .{Project.Keys.max});
            p.apply(.{ .set_camera = cam }) catch |e| return s.refused(e);
            s.player.invalidate();
        },
        .toggle_key => |which| {
            const id = which orelse s.selected orelse return s.sayf(.refused, "Select a clip first", .{});
            const c = p.clip(id) orelse return;
            var k = c.keys;
            const st = c.sourceAt(head);
            if (head < c.at or head >= c.end()) return s.sayf(.refused, "The playhead isn't on this clip", .{});
            if (k.find(st, key_tol)) |i| k.remove(i) else if (!k.put(.{ .t = st, .xf = c.transformAt(head) }, key_tol)) return s.sayf(.refused, "At most {d} keyframes", .{Project.Keys.max});
            p.apply(.{ .set_keys = .{ .clip = id, .keys = k } }) catch |e| return s.refused(e);
            s.player.invalidate();
        },
        .key_ease => |x| {
            const c = p.clip(x.clip) orelse return;
            if (x.index >= c.keys.n) return;
            var k = c.keys;
            k.items[x.index].ease = x.ease;
            p.apply(.{ .set_keys = .{ .clip = x.clip, .keys = k } }) catch |e| return s.refused(e);
            s.player.invalidate();
        },
        .jump_key => |dir| {
            const id = s.selected orelse return;
            const c = p.clip(id) orelse return;
            var best: ?i64 = null;
            for (c.keys.slice()) |key| {
                const tl = c.timelineAt(key.t);
                if (tl < c.at or tl >= c.end()) continue;
                if (dir > 0 and tl > head + key_tol and (best == null or tl < best.?)) best = tl;
                if (dir < 0 and tl < head - key_tol and (best == null or tl > best.?)) best = tl;
            }
            if (best) |t| try s.player.seek(t, .exact) else s.sayf(.nothing, "No keyframe {s}", .{if (dir > 0) "after" else "before"});
        },
        .transform => |x| {
            s.live.xf = null;
            s.live.fades = null;
            const c = p.clip(x.clip) orelse return;
            const old = c.xf;
            var edits: std.ArrayList(Project.Edit) = .empty;
            defer edits.deinit(gpa);
            if (c.keys.n > 0) {
                // Animated: each changed property animated goes into its key at
                // the playhead; the others into the clip itself.
                var k = c.keys;
                var base = c.xf;
                const hc = c.clampIn(head);
                splitChange(&base, &k, c.transformAt(hc), x.xf, c.sourceAt(hc));
                try edits.append(gpa, .{ .set_keys = .{ .clip = x.clip, .keys = k } });
                try edits.append(gpa, .{ .set_transform = .{ .clip = x.clip, .xf = base } });
            } else try edits.append(gpa, .{ .set_transform = .{ .clip = x.clip, .xf = x.xf } });
            // Fades and the dissolve go to linked clips too (a file's audio follows
            // its picture), keyed or not.
            const timing = old.fade_in != x.xf.fade_in or old.fade_out != x.xf.fade_out or old.dissolve != x.xf.dissolve;
            if (timing) {
                const g = try p.group(gpa, x.clip);
                defer gpa.free(g);
                for (g[1..]) |o| {
                    var oxf = p.clip(o).?.xf;
                    oxf.fade_in = x.xf.fade_in;
                    oxf.fade_out = x.xf.fade_out;
                    oxf.dissolve = x.xf.dissolve;
                    try edits.append(gpa, .{ .set_transform = .{ .clip = o, .xf = oxf } });
                }
            }
            p.applyAll(edits.items) catch |e| return s.refused(e);
            // Placement and look are composited as shown (no re-decode); fades and
            // dissolves change what plays (audio gains, the auxiliary lanes).
            if (timing) try s.sync(head) else s.player.invalidate();
        },
        .gain => |x| {
            p.apply(.{ .set_gain = .{ .track = x.track, .gain = x.gain } }) catch |e| return s.refused(e);
            try s.sync(head);
        },
        .add_track => |k| {
            try p.apply(.{ .add_track = k });
            try s.sync(head);
            s.sayf(.nothing, "{s} track added", .{if (k == .video) "Video" else "Audio"});
        },
        .remove_track => |i| {
            if (i >= p.tracks.items.len) return;
            if (p.tracks.items[i].clips.items.len > 0) return s.sayf(.refused, "Only an empty track can be deleted", .{});
            p.apply(.{ .remove_track = i }) catch |e| return s.refused(e);
            try s.sync(head);
        },
        .toggle_mute => |i| {
            if (i >= p.tracks.items.len) return;
            try p.apply(.{ .set_muted = .{ .track = i, .muted = !p.tracks.items[i].muted } });
            try s.sync(head);
        },
        .undo, .redo => {
            (if (op == .undo) p.undo() else p.redo()) catch return s.sayf(.nothing, "Nothing to {s}", .{if (op == .undo) "undo" else "redo"});
            s.cancelLive(); // a preview of what's no longer there
            // Drop selected clips that no longer exist.
            var i: usize = 0;
            while (i < s.sel.items.len) {
                if (p.clip(s.sel.items[i]) == null) _ = s.sel.orderedRemove(i) else i += 1;
            }
            if (s.selected) |id| if (p.clip(id) == null) {
                s.selected = if (s.sel.items.len > 0) s.sel.items[0] else null;
            };
            try s.followSettings(head); // the canvas may have changed back
            s.sayf(if (op == .undo) .undone else .redone, "{s}", .{if (op == .undo) "Undone" else "Redone"});
        },
        .dip_to_black => |id| {
            const c = p.clip(id) orelse return;
            var n = c.xf;
            n.fade_out = 0.5;
            n.dissolve = 0;
            var edits: std.ArrayList(Project.Edit) = .empty;
            defer edits.deinit(gpa);
            try edits.append(gpa, .{ .set_transform = .{ .clip = id, .xf = n } });
            const tr = &p.tracks.items[p.find(id).?.track];
            const i = tr.find(id).?;
            if (i + 1 < tr.clips.items.len and tr.clips.items[i + 1].at == c.end()) {
                var m = tr.clips.items[i + 1].xf;
                m.fade_in = 0.5;
                try edits.append(gpa, .{ .set_transform = .{ .clip = tr.clips.items[i + 1].id, .xf = m } });
            }
            p.applyAll(edits.items) catch |e| return s.refused(e);
            try s.sync(head);
        },
        .select => |id| if (id) |x| try s.setSelection(&.{x}) else try s.setSelection(&.{}),
        .seek => |sk| try s.player.seek(sk.t, if (sk.scrub) .scrub else .exact),
    }
}

/// Insert / overwrite (see Op): one undo step.
fn editSpan(s: *ProjectSession, x: Span, insert: bool, at: i64) !void {
    const p = &s.project;
    const gpa = s.gpa;
    const src = p.sources.items[x.source];
    const len = x.out - x.in;
    if (len < Project.min_clip) return s.sayf(.refused, "Mark a longer span", .{});
    var edits: std.ArrayList(Project.Edit) = .empty;
    defer edits.deinit(gpa);
    // Target tracks: the first of each kind the file has (made if missing, in
    // the same step).
    var targets: [2]?usize = .{ null, null };
    var added: usize = 0;
    inline for (.{ Project.Kind.video, Project.Kind.audio }, 0..) |k, ki| if (if (k == .video) src.has_video else src.has_audio) {
        for (p.tracks.items, 0..) |t, i| if (t.kind == k) {
            targets[ki] = i;
            break;
        };
        if (targets[ki] == null) {
            try edits.append(gpa, .{ .add_track = k });
            added += 1;
            targets[ki] = p.tracks.items.len + added - 1;
        }
    };
    if (insert) {
        // Every track, markers and camera keys: room opened at the playhead.
        try edits.append(gpa, .{ .insert_space = .{ .at = at, .len = len } });
    } else {
        // The target tracks: clear [at, at+len) — trim what crosses its edges,
        // split what spans it (its right parts linked anew, together), remove
        // what's inside.
        const end = at + len;
        var links: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        defer links.deinit(gpa);
        for (targets) |tg| if (tg) |ti| if (ti < p.tracks.items.len) for (p.tracks.items[ti].clips.items) |c| {
            if (c.end() <= at or c.at >= end) continue;
            if (c.at >= at and c.end() <= end) {
                try edits.append(gpa, .{ .remove = .{ .clip = c.id } });
            } else if (c.at < at and c.end() > end) {
                var right: u64 = 0;
                if (c.link != 0) {
                    const g = try links.getOrPut(gpa, c.link);
                    if (!g.found_existing) g.value_ptr.* = p.newLink();
                    right = g.value_ptr.*;
                }
                // Spans it: split at the end, trim the left part to the start.
                try edits.append(gpa, .{ .split = .{ .clip = c.id, .at = end, .right_link = right } });
                try edits.append(gpa, .{ .trim_out = .{ .clip = c.id, .out = c.sourceAt(at) } });
            } else if (c.at < at) {
                try edits.append(gpa, .{ .trim_out = .{ .clip = c.id, .out = c.sourceAt(at) } });
            } else {
                try edits.append(gpa, .{ .trim_in = .{ .clip = c.id, .in = c.sourceAt(end) } });
            }
        };
    }
    const link = p.newLink();
    for (targets) |tg| if (tg) |ti| try edits.append(gpa, .{ .place = .{ .track = ti, .source = x.source, .in = x.in, .out = x.out, .at = at, .link = link } });
    p.applyAll(edits.items) catch |e| return s.refused(e);
    try s.sync(at);
    s.sayf(.moved, "{s} {s} ({d:.1} s)", .{ if (insert) "Inserted" else "Overwrote with", std.fs.path.basename(src.path), @as(f64, @floatFromInt(len)) / 1e9 });
}

/// Sorting clips by time (latest first when moving later).
const ProjectAt = struct {
    p: *const Project,
    later_first: bool,
    fn less(c: ProjectAt, a: Project.ClipId, b: Project.ClipId) bool {
        const x = c.p.clip(a).?.at;
        const y = c.p.clip(b).?.at;
        return if (c.later_first) x > y else x < y;
    }
};

/// The clipboard at timeline time `at`: each clip on its own track if that's
/// free (and the right kind), else the first with room, else a new track; links
/// renewed (pasted pairs stay linked to each other only). One undo step.
fn pasteAt(s: *ProjectSession, at: i64, verb: []const u8) !void {
    return s.pasteCopies(s.clipboard.items, at, verb);
}

/// `copies` at timeline time `at` (see pasteAt), with their keys: one step,
/// the tracks they need included.
fn pasteCopies(s: *ProjectSession, copies: []const Copied, at: i64, verb: []const u8) !void {
    const p = &s.project;
    const gpa = s.gpa;
    if (copies.len == 0) return s.sayf(.refused, "Nothing to paste", .{});
    var links: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer links.deinit(gpa);
    var edits: std.ArrayList(Project.Edit) = .empty;
    defer edits.deinit(gpa);
    // Clips placed by this paste, per track (so the paste's own clips count as
    // taken when choosing tracks for the rest).
    var taken: std.ArrayList(Placed) = .empty;
    defer taken.deinit(gpa);
    // Tracks this paste adds (after the project's).
    var added: std.ArrayList(Project.Kind) = .empty;
    defer added.deinit(gpa);
    const n0 = p.tracks.items.len;
    for (copies) |c| {
        const kind: Project.Kind = if (c.track < n0) p.tracks.items[c.track].kind else if (p.sources.items[c.source].has_video) .video else .audio;
        const t0 = at + c.at;
        const len = c.out - c.in;
        const kindOf = struct {
            fn f(pp: *const Project, ad: []const Project.Kind, i: usize) Project.Kind {
                return if (i < pp.tracks.items.len) pp.tracks.items[i].kind else ad[i - pp.tracks.items.len];
            }
        }.f;
        var ti: ?usize = null;
        if (c.track < n0 and kindOf(p, added.items, c.track) == kind and s.roomFor(c.track, t0, len, &.{}, taken.items)) ti = c.track;
        if (ti == null) for (0..n0 + added.items.len) |i| {
            if (kindOf(p, added.items, i) == kind and s.roomFor(i, t0, len, &.{}, taken.items)) {
                ti = i;
                break;
            }
        };
        if (ti == null) {
            try added.append(gpa, kind);
            try edits.append(gpa, .{ .add_track = kind });
            ti = n0 + added.items.len - 1;
        }
        var link: u64 = 0;
        if (c.link != 0) {
            const g = try links.getOrPut(gpa, c.link);
            if (!g.found_existing) g.value_ptr.* = p.newLink();
            link = g.value_ptr.*;
        }
        try taken.append(gpa, .{ .track = ti.?, .at = t0, .len = len });
        try edits.append(gpa, .{ .place = .{ .track = ti.?, .source = c.source, .in = c.in, .out = c.out, .at = t0, .xf = c.xf, .keys = c.keys, .link = link } });
    }
    const first_new = p.next_id;
    p.applyAll(edits.items) catch |e| return s.refused(e);
    try s.selectNew(first_new); // the pasted clips become the selection
    try s.sync(s.playhead());
    s.sayf(.moved, "{s} {d} clip{s}", .{ verb, copies.len, if (copies.len == 1) "" else "s" });
}

/// A drawn clip (5 s) of `src` at `at`: on the topmost video track if it's free
/// there, else on a new one on top — one step.
fn placeOnTop(s: *ProjectSession, src: Project.SourceId, xf: Project.Transform, at: i64) !void {
    const p = &s.project;
    const len: i64 = 5 * std.time.ns_per_s;
    var buf: [2]Project.Edit = undefined;
    var n: usize = 0;
    const track = p.freeTrack(.video, at, len, .{ .only_top = true }) orelse blk: {
        buf[n] = .{ .add_track = .video };
        n += 1;
        break :blk p.tracks.items.len;
    };
    buf[n] = .{ .place = .{ .track = track, .source = src, .in = 0, .out = len, .at = at, .xf = xf } };
    n += 1;
    const first_new = p.next_id;
    p.applyAll(buf[0..n]) catch |e| return s.refused(e);
    try s.setSelection(&.{first_new});
    try s.sync(at);
}

/// The first track of `kind` free over [at, at+len).
const Placed = struct { track: usize, at: i64, len: i64 };

/// Track `ti` has room for [at, at + len): no clip there but the ones moving
/// (`moving`), and none already placed on it this move overlaps. A track not
/// made yet (past the end) is empty.
fn roomFor(s: *const ProjectSession, ti: usize, at: i64, len: i64, moving: []const Project.ClipId, placed: []const Placed) bool {
    if (ti < s.project.tracks.items.len) for (s.project.tracks.items[ti].clips.items) |c| {
        if (std.mem.indexOfScalar(Project.ClipId, moving, c.id) != null) continue;
        if (at < c.end() and c.at < at + len) return false;
    };
    for (placed) |x| if (x.track == ti and at < x.at + x.len and x.at < at + len) return false;
    return true;
}


/// Add files to the project (the bin), placing nothing. Not an edit (sources
/// outlive clips); thumbnails start for each.
pub fn importFiles(s: *ProjectSession, files: []const []const u8) !usize {
    var n: usize = 0;
    for (files) |f| {
        const info = media.tracks.probe(s.gpa, f) catch |e| {
            s.sayf(.failed, "Can't open {s}: {t}", .{ std.fs.path.basename(f), e });
            continue;
        };
        if (!info.has_video and !info.has_audio) continue;
        const before = s.project.sources.items.len;
        const abs = try absolutePath(s.gpa, s.rt, f);
        defer s.gpa.free(abs);
        const id = try s.project.addSource(.{ .path = abs, .duration = info.duration, .has_video = info.has_video, .has_audio = info.has_audio });
        if (id < before) {
            // Already in; taken out of the bin earlier: back in (undoable).
            if (s.project.sources.items[id].removed) {
                s.project.apply(.{ .set_removed = .{ .source = id, .removed = false } }) catch |e| return e;
                s.sayf(.nothing, "Restored {s} to the media bin", .{std.fs.path.basename(f)});
            } else s.sayf(.nothing, "{s} is in the media bin already", .{std.fs.path.basename(f)});
            continue;
        }
        const th: ?*media.Thumbnails = if (info.has_video) media.Thumbnails.start(s.gpa, s.ctx, s.heap, f, .{}) catch null else null;
        try s.thumbs.append(s.gpa, th);
        try s.sizes.append(s.gpa, info.size);
        try s.deeps.append(s.gpa, info.deep);
        const wv: ?*media.GpuAudio = if (info.has_audio) media.GpuAudio.start(s.gpa, s.ctx, f, info.duration) catch null else null;
        try s.waves.append(s.gpa, wv);
        n += 1;
    }
    if (n > 0) s.sayf(.nothing, "Imported {d} file{s}", .{ n, if (n == 1) "" else "s" });
    return n;
}

/// A video clip's picture corners in the canvas (pixels: top-left, top-right,
/// bottom-right, bottom-left) under `xf`, as composited: fitted, scaled and
/// rotated about the canvas centre, offset.
pub fn clipCorners(s: *ProjectSession, source: Project.SourceId, xf: Project.Transform) [4][2]f32 {
    const b = s.clipBox(source, .{});
    const m = s.clipMatrix(xf);
    var out: [4][2]f32 = undefined;
    for ([_][2]f32{ .{ b[0], b[1] }, .{ b[0] + b[2], b[1] }, .{ b[0] + b[2], b[1] + b[3] }, .{ b[0], b[1] + b[3] } }, &out) |q, *o| o.* = m.apply(q);
    return out;
}

/// A clip's canvas pixels → the scene, under transform `xf` (the compositor's
/// map: media.Composite.layerMatrix).
pub fn clipMatrix(s: *const ProjectSession, xf: Project.Transform) media.Composite.Affine {
    return media.Composite.layerMatrix(.{ .x = xf.x, .y = xf.y, .scale = xf.scale, .stretch_x = xf.stretch_x, .stretch_y = xf.stretch_y, .rotation = xf.rotation }, s.canvas);
}

/// The scene → the program monitor's window units, for the picture placed at
/// `pl` (x, y, w, h): through the camera as the monitor shows it.
pub fn windowFromScene(s: *const ProjectSession, pl: [4]f32) media.Composite.Affine {
    const k = pl[2] / @as(f32, @floatFromInt(s.canvas[0]));
    const cam = s.shownCamera();
    return media.Composite.Affine.translate(pl[0], pl[1]).mul(media.Composite.Affine.scale(k, k)).mul(media.Composite.cameraMatrix(.{ .x = cam.x, .y = cam.y, .zoom = cam.scale, .roll = cam.rotation }, s.canvas));
}

/// A clip's box as shown now (a title being typed: its words so far), before
/// its transform: see clipBox.
pub fn shownBox(s: *ProjectSession, c: Project.Clip) [4]f32 {
    const src = s.project.sources.items[c.source];
    if (src.text) |st| {
        const cs: [2]f32 = .{ @floatFromInt(s.canvas[0]), @floatFromInt(s.canvas[1]) };
        const e = s.vectors.titleExtent(s.shownWords(c), st, s.canvas) catch cs;
        return .{ (cs[0] - e[0]) / 2, (cs[1] - e[1]) / 2, e[0], e[1] };
    }
    return s.clipBox(c.source, .{});
}

/// Where a video clip's picture sits in the canvas (pixels: x, y, w, h) under
/// transform `xf` without rotation: fitted, scaled about the centre, offset.
pub fn clipBox(s: *ProjectSession, source: Project.SourceId, xf: Project.Transform) [4]f32 {
    const cs: [2]f32 = .{ @floatFromInt(s.canvas[0]), @floatFromInt(s.canvas[1]) };
    // A shape: the canvas (its size is its stretch, applied by clipMatrix).
    if (s.project.sources.items[source].shape != null) {
        const w = cs[0] * xf.scale;
        const h = cs[1] * xf.scale;
        return .{ (cs[0] - w) / 2 + xf.x * cs[0], (cs[1] - h) / 2 + xf.y * cs[1], w, h };
    }
    // A title: its words' box (as laid out, centred).
    if (s.isText(source)) {
        const e = s.vectors.titleExtent(s.project.sources.items[source].path, s.project.sources.items[source].text.?, s.canvas) catch cs;
        const w = e[0] * xf.scale;
        const h = e[1] * xf.scale;
        return .{ (cs[0] - w) / 2 + xf.x * cs[0], (cs[1] - h) / 2 + xf.y * cs[1], w, h };
    }
    const sz = s.sizes.items[source];
    const ss: [2]f32 = .{ @floatFromInt(@max(1, sz[0])), @floatFromInt(@max(1, sz[1])) };
    const k = @min(cs[0] / ss[0], cs[1] / ss[1]) * xf.scale;
    const w = ss[0] * k;
    const h = ss[1] * k;
    return .{ (cs[0] - w) / 2 + xf.x * cs[0], (cs[1] - h) / 2 + xf.y * cs[1], w, h };
}

fn refused(s: *ProjectSession, e: Project.Error) void {
    s.sayf(.refused, "{s}", .{switch (e) {
        error.Overlap => "It would overlap another clip",
        error.WrongKind => "Not that kind of track",
        error.TooShort => "Too short",
        error.OutOfRange => "Past the file's ends",
        error.RemovedSource => "That file was taken out of the media bin",
        else => @errorName(e),
    }});
}
