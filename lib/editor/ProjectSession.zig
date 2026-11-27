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
const Project = @import("timeline").Project;
const Session = @import("Session.zig");

pub const Note = Session.Note;
pub const Host = Session.Host;

pub const Op = union(enum) {
    /// Cut the selected clip at the playhead, else every clip under it.
    split,
    /// Delete the selected clip (`ripple`: its track's later clips close the gap).
    remove: struct { ripple: bool = false },
    /// The selected clip starts / ends at the frame on screen.
    trim_in,
    trim_out,
    /// Move / trim a clip (from the timeline view's drags).
    move: struct { clip: Project.ClipId, track: usize, at: i64 },
    set_in: struct { clip: Project.ClipId, in: i64 },
    set_out: struct { clip: Project.ClipId, out: i64 },
    add_track: Project.Kind,
    /// A whole file at timeline time `at`: its video on the first video track with
    /// room there (a new one on top if none), its audio likewise.
    place: struct { source: Project.SourceId, at: i64 },
    /// A clip's place in the picture (one undo step: sent when a drag ends).
    transform: struct { clip: Project.ClipId, xf: Project.Transform },
    gain: struct { track: usize, gain: f32 },
    toggle_mute: usize,
    undo,
    redo,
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
/// Each source's audio on the GPU (null without audio): the timeline's waveforms now, more processing later.
waves: std.ArrayList(?*media.GpuAudio) = .empty,
selected: ?Project.ClipId = null,
canvas: [2]u32,
/// Audio clips' waveforms, drawn on the GPU (GpuAudio.recordDraw) into an image
/// per clip; the timeline asks for them each frame (`wantWave`), `renderWaves`
/// draws what changed before the UI draws.
wave_shader: ?gpu.Shader.Ref = null,
wave_imgs: std.AutoHashMapUnmanaged(Project.ClipId, WaveImage) = .empty,
wave_wants: std.ArrayList(WaveWant) = .empty,
/// Images outgrown (freed with the session: a frame in flight may still read them).
wave_retired: std.ArrayList(WaveImage) = .empty,
/// A transform being dragged: shown live (composited each vsync), not an edit
/// until `apply(.transform)`.
live: ?struct { clip: Project.ClipId, xf: Project.Transform } = null,

pub const Options = struct {
    /// Files placed one after another on V1 / A1.
    files: []const []const u8,
    parent: *rtm.Layer,
    letterbox: rtm.flex.Node,
    width: u32,
    height: u32,
};

pub fn init(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, o: Options, host: Host) !ProjectSession {
    var p = Project.init(gpa);
    errdefer p.deinit();
    try p.apply(.{ .add_track = .video });
    try p.apply(.{ .add_track = .audio });
    var canvas: ?[2]u32 = null;
    var at: i64 = 0;
    var sizes: std.ArrayList([2]u32) = .empty;
    errdefer sizes.deinit(gpa);
    for (o.files) |f| {
        const info = try media.tracks.probe(gpa, f);
        const src = try p.addSource(.{ .path = f, .duration = info.duration, .has_video = info.has_video, .has_audio = info.has_audio });
        try sizes.append(gpa, info.size);
        if (info.has_video) {
            if (canvas == null) canvas = info.size;
            try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 0, .out = info.duration, .at = at } });
        }
        if (info.has_audio) try p.apply(.{ .place = .{ .track = 1, .source = src, .in = 0, .out = info.duration, .at = at } });
        at += info.duration;
    }
    p.clearHistory(); // the starting point isn't undoable
    var s: ProjectSession = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .host = host, .project = p, .player = undefined, .canvas = canvas orelse .{ 1920, 1080 }, .sizes = sizes };
    const b = try s.build();
    defer b.deinit(gpa);
    const files = try s.paths();
    defer gpa.free(files);
    s.player = try rtm.Player.createProject(o.parent.rt, o.parent, .{ .paths = files, .video = b.video, .audio = b.audio, .canvas = s.canvas, .width = o.width, .height = o.height, .letterbox = o.letterbox, .transforms = .{ .ctx = undefined, .at = transformAt } });
    for (p.sources.items) |src| {
        const th: ?*media.Thumbnails = if (src.has_video) media.Thumbnails.start(gpa, ctx, heap, src.path, .{}) catch null else null;
        try s.thumbs.append(gpa, th);
        const wv: ?*media.GpuAudio = if (src.has_audio) media.GpuAudio.start(gpa, ctx, src.path, src.duration) catch null else null;
        try s.waves.append(gpa, wv);
    }
    return s;
}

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
        audio.recordDraw(cmd, s.wave_shader.?, w.t0, w.t1, wi.storage, w.size, .{ 0.06, 0.32, 0.16, 0.9 });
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
    s.player.comp.?.transforms = .{ .ctx = s, .at = transformAt };
}

/// Show `xf` for `clip` now (a drag in progress), or stop (null).
pub fn preview(s: *ProjectSession, clip: ?Project.ClipId, xf: Project.Transform) void {
    s.live = if (clip) |c| .{ .clip = c, .xf = xf } else null;
    s.player.invalidate();
}

/// A clip's transform as shown now (the live one while it's being dragged).
pub fn shownTransform(s: *const ProjectSession, c: Project.Clip) Project.Transform {
    if (s.live) |l| if (l.clip == c.id) return l.xf;
    return c.xf;
}

/// The compositor asks: lane `lane` (the lane-th video track, bottom up) at media
/// time `t` — its clip's transform there (none: identity).
fn transformAt(ctx: *anyopaque, lane: usize, t: i64) media.Composite.Transform {
    const s: *ProjectSession = @ptrCast(@alignCast(ctx));
    const total = s.player.duration();
    const tl = if (total > 0) @mod(t, total) else t;
    var n: usize = 0;
    for (s.project.tracks.items) |*tr| {
        if (tr.kind != .video) continue;
        if (n == lane) {
            const i = tr.clipAt(tl) orelse return .{};
            const xf = s.shownTransform(tr.clips.items[i]);
            return .{ .x = xf.x, .y = xf.y, .scale = xf.scale, .rotation = xf.rotation, .opacity = xf.opacity };
        }
        n += 1;
    }
    return .{};
}

/// The player goes with its layers (the caller's window); thumbnails here.
pub fn deinit(s: *ProjectSession) void {
    for (s.thumbs.items) |t| if (t) |x| x.destroy();
    s.thumbs.deinit(s.gpa);
    s.sizes.deinit(s.gpa);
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

/// The project as the player's lists: video tracks bottom → top, audio tracks.
const Built = struct {
    video: []media.EditList,
    audio: []rtm.Player.AudioTrack,

    fn deinit(b: Built, gpa: std.mem.Allocator) void {
        for (b.video) |l| l.deinit(gpa);
        gpa.free(b.video);
        for (b.audio) |a| a.list.deinit(gpa);
        gpa.free(b.audio);
    }
};

fn build(s: *const ProjectSession) !Built {
    const gpa = s.gpa;
    // Every track is the project's length (at least a second: an empty project).
    const total = @max(s.project.duration(), std.time.ns_per_s);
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
    var spans: std.ArrayList(media.EditList.Span) = .empty;
    defer spans.deinit(gpa);
    for (s.project.tracks.items) |*t| {
        spans.clearRetainingCapacity();
        var cursor: i64 = 0;
        // A muted video track shows nothing (all gap); a muted audio one is
        // mixed silent (it keeps its place).
        if (!(t.kind == .video and t.muted)) for (t.clips.items) |c| {
            if (c.at > cursor) try spans.append(gpa, .{ .source = media.EditList.gap, .in = 0, .out = c.at - cursor });
            try spans.append(gpa, .{ .source = c.source, .in = c.in, .out = c.out });
            cursor = c.end();
        };
        if (total > cursor) try spans.append(gpa, .{ .source = media.EditList.gap, .in = 0, .out = total - cursor });
        const list = try media.EditList.init(gpa, spans.items);
        switch (t.kind) {
            .video => try video.append(gpa, list),
            .audio => try audio.append(gpa, .{ .list = list, .gain = t.gain, .muted = t.muted }),
        }
    }
    if (video.items.len == 0) {
        // The player needs a lane: one of nothing.
        try video.append(gpa, try media.EditList.init(gpa, &.{.{ .source = media.EditList.gap, .in = 0, .out = total }}));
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
    return s.player.shown() orelse s.player.position();
}

pub fn frameNs(s: *const ProjectSession) i64 {
    const f = s.player.view.queue.fps_ns;
    return if (f > 0) f else std.time.ns_per_s / 30;
}

pub fn apply(s: *ProjectSession, op: Op) !void {
    const p = &s.project;
    const head = s.playhead();
    switch (op) {
        .split => {
            var n: usize = 0;
            if (s.selected) |id| {
                const c = p.clip(id) orelse return;
                if (head <= c.at or head >= c.end()) return s.sayf(.refused, "The playhead isn't on the selected clip", .{});
                try p.apply(.{ .split = .{ .clip = id, .at = head } });
                n = 1;
            } else {
                // Every clip under the playhead (all tracks): ids first, the edits
                // change the lists.
                var ids: std.ArrayList(Project.ClipId) = .empty;
                defer ids.deinit(s.gpa);
                for (p.tracks.items) |*t| if (t.clipAt(head)) |i| {
                    const c = t.clips.items[i];
                    if (head - c.at >= Project.min_clip and c.end() - head >= Project.min_clip) try ids.append(s.gpa, c.id);
                };
                for (ids.items) |id| try p.apply(.{ .split = .{ .clip = id, .at = head } });
                n = ids.items.len;
            }
            if (n == 0) return s.sayf(.refused, "Nothing under the playhead to split", .{});
            try s.sync(head);
            s.sayf(.split, "Split {d} clip{s}", .{ n, if (n == 1) "" else "s" });
        },
        .remove => |r| {
            const id = s.selected orelse return s.sayf(.refused, "Select a clip first", .{});
            try p.apply(.{ .remove = .{ .clip = id, .ripple = r.ripple } });
            s.selected = null;
            try s.sync(head);
            s.sayf(.removed, "Clip removed{s}", .{if (r.ripple) " (rippled)" else ""});
        },
        .trim_in, .trim_out => {
            const id = s.selected orelse return s.sayf(.refused, "Select a clip first", .{});
            const c = p.clip(id) orelse return;
            if (head < c.at or head >= c.end()) return s.sayf(.refused, "The playhead isn't on the selected clip", .{});
            if (op == .trim_in) {
                try p.apply(.{ .trim_in = .{ .clip = id, .in = c.sourceAt(head) } });
            } else try p.apply(.{ .trim_out = .{ .clip = id, .out = c.sourceAt(head) + @divTrunc(s.frameNs(), 2) } });
            try s.sync(head);
            s.sayf(if (op == .trim_in) .trimmed_in else .trimmed_out, "{s}", .{if (op == .trim_in) "Clip starts here" else "Clip ends here"});
        },
        .move => |m| {
            p.apply(.{ .move = .{ .clip = m.clip, .track = m.track, .at = @max(0, m.at) } }) catch |e| return s.refused(e);
            try s.sync(head);
            s.sayf(.moved, "Clip moved", .{});
        },
        .set_in => |x| {
            p.apply(.{ .trim_in = .{ .clip = x.clip, .in = x.in } }) catch |e| return s.refused(e);
            try s.sync(head);
            s.sayf(.trimmed_in, "Clip trimmed", .{});
        },
        .set_out => |x| {
            p.apply(.{ .trim_out = .{ .clip = x.clip, .out = x.out } }) catch |e| return s.refused(e);
            try s.sync(head);
            s.sayf(.trimmed_out, "Clip trimmed", .{});
        },
        .add_track => |k| {
            try p.apply(.{ .add_track = k });
            try s.sync(head);
            s.sayf(.nothing, "{s} track added", .{if (k == .video) "Video" else "Audio"});
        },
        .place => |x| {
            const src = p.sources.items[x.source];
            const len = src.duration;
            var placed: usize = 0;
            inline for (.{ Project.Kind.video, Project.Kind.audio }) |k| if (if (k == .video) src.has_video else src.has_audio) {
                const ti = s.trackWithRoom(k, x.at, len) orelse blk: {
                    try p.apply(.{ .add_track = k });
                    break :blk p.tracks.items.len - 1;
                };
                try p.apply(.{ .place = .{ .track = ti, .source = x.source, .in = 0, .out = len, .at = x.at } });
                if (k == .video) s.selected = p.tracks.items[ti].clips.items[p.tracks.items[ti].clipAt(x.at).?].id;
                placed += 1;
            };
            if (placed == 0) return s.sayf(.refused, "Nothing to place", .{});
            try s.sync(head);
            s.sayf(.moved, "Placed {s}", .{std.fs.path.basename(src.path)});
        },
        .transform => |x| {
            s.live = null;
            p.apply(.{ .set_transform = .{ .clip = x.clip, .xf = x.xf } }) catch |e| return s.refused(e);
            // Transforms are composited as shown: no re-decode, no seek.
            s.player.invalidate();
        },
        .gain => |x| {
            p.apply(.{ .set_gain = .{ .track = x.track, .gain = x.gain } }) catch |e| return s.refused(e);
            try s.sync(head);
        },
        .toggle_mute => |i| {
            if (i >= p.tracks.items.len) return;
            try p.apply(.{ .set_muted = .{ .track = i, .muted = !p.tracks.items[i].muted } });
            try s.sync(head);
        },
        .undo => {
            p.undo() catch return s.sayf(.nothing, "Nothing to undo", .{});
            if (s.selected) |id| if (p.clip(id) == null) {
                s.selected = null;
            };
            try s.sync(head);
            s.sayf(.undone, "Undone", .{});
        },
        .redo => {
            p.redo() catch return s.sayf(.nothing, "Nothing to redo", .{});
            if (s.selected) |id| if (p.clip(id) == null) {
                s.selected = null;
            };
            try s.sync(head);
            s.sayf(.redone, "Redone", .{});
        },
        .select => |id| s.selected = id,
        .seek => |sk| try s.player.seek(sk.t, if (sk.scrub) .scrub else .exact),
    }
}

/// The first track of `kind` free over [at, at+len).
fn trackWithRoom(s: *const ProjectSession, kind: Project.Kind, at: i64, len: i64) ?usize {
    for (s.project.tracks.items, 0..) |*t, i| {
        if (t.kind != kind) continue;
        const free = for (t.clips.items) |c| {
            if (at < c.end() and c.at < at + len) break false;
        } else true;
        if (free) return i;
    }
    return null;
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
        const id = try s.project.addSource(.{ .path = f, .duration = info.duration, .has_video = info.has_video, .has_audio = info.has_audio });
        if (id < before) continue; // already in
        const th: ?*media.Thumbnails = if (info.has_video) media.Thumbnails.start(s.gpa, s.ctx, s.heap, f, .{}) catch null else null;
        try s.thumbs.append(s.gpa, th);
        try s.sizes.append(s.gpa, info.size);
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
pub fn clipCorners(s: *const ProjectSession, source: Project.SourceId, xf: Project.Transform) [4][2]f32 {
    const b = s.clipBox(source, .{});
    const cx = @as(f32, @floatFromInt(s.canvas[0])) / 2;
    const cy = @as(f32, @floatFromInt(s.canvas[1])) / 2;
    const r = xf.rotation * std.math.pi / 180;
    const cr = @cos(r);
    const sr = @sin(r);
    var out: [4][2]f32 = undefined;
    for ([_][2]f32{ .{ b[0], b[1] }, .{ b[0] + b[2], b[1] }, .{ b[0] + b[2], b[1] + b[3] }, .{ b[0], b[1] + b[3] } }, &out) |q, *o| {
        const dx = (q[0] - cx) * xf.scale;
        const dy = (q[1] - cy) * xf.scale;
        o.* = .{ cx + xf.x * @as(f32, @floatFromInt(s.canvas[0])) + cr * dx - sr * dy, cy + xf.y * @as(f32, @floatFromInt(s.canvas[1])) + sr * dx + cr * dy };
    }
    return out;
}

/// Where a video clip's picture sits in the canvas (pixels: x, y, w, h) under
/// transform `xf` without rotation: fitted, scaled about the centre, offset.
pub fn clipBox(s: *const ProjectSession, source: Project.SourceId, xf: Project.Transform) [4]f32 {
    const cs: [2]f32 = .{ @floatFromInt(s.canvas[0]), @floatFromInt(s.canvas[1]) };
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
        else => @errorName(e),
    }});
}
