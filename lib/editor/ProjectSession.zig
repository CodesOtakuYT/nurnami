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
selected: ?Project.ClipId = null,
canvas: [2]u32,

pub const Options = struct {
    /// Files placed one after another on V1 / A1.
    files: []const []const u8,
    parent: *rtm.Layer,
    letterbox: ?rtm.flex.Node,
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
    for (o.files) |f| {
        const info = try media.tracks.probe(gpa, f);
        const src = try p.addSource(.{ .path = f, .duration = info.duration, .has_video = info.has_video, .has_audio = info.has_audio });
        if (info.has_video) {
            if (canvas == null) canvas = info.size;
            try p.apply(.{ .place = .{ .track = 0, .source = src, .in = 0, .out = info.duration, .at = at } });
        }
        if (info.has_audio) try p.apply(.{ .place = .{ .track = 1, .source = src, .in = 0, .out = info.duration, .at = at } });
        at += info.duration;
    }
    p.clearHistory(); // the starting point isn't undoable
    var s: ProjectSession = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .host = host, .project = p, .player = undefined, .canvas = canvas orelse .{ 1920, 1080 } };
    const b = try s.build();
    defer b.deinit(gpa);
    const files = try s.paths();
    defer gpa.free(files);
    s.player = try rtm.Player.createProject(o.parent.rt, o.parent, .{ .paths = files, .video = b.video, .audio = b.audio, .canvas = s.canvas, .width = o.width, .height = o.height, .letterbox = o.letterbox });
    for (p.sources.items) |src| {
        const th: ?*media.Thumbnails = if (src.has_video) media.Thumbnails.start(gpa, ctx, heap, src.path, .{}) catch null else null;
        try s.thumbs.append(gpa, th);
    }
    return s;
}

/// The player goes with its layers (the caller's window); thumbnails here.
pub fn deinit(s: *ProjectSession) void {
    for (s.thumbs.items) |t| if (t) |x| x.destroy();
    s.thumbs.deinit(s.gpa);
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
            try spans.append(gpa, .{ .source = c.source, .in = c.in, .out = c.out, .x = c.xf.x, .y = c.xf.y, .scale = c.xf.scale, .opacity = c.xf.opacity });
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
    try s.player.setProject(b.video, b.audio, std.math.clamp(at, 0, @max(0, s.player.duration() - 1)));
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

fn refused(s: *ProjectSession, e: Project.Error) void {
    s.sayf(.refused, "{s}", .{switch (e) {
        error.Overlap => "It would overlap another clip",
        error.WrongKind => "Not that kind of track",
        error.TooShort => "Too short",
        error.OutOfRange => "Past the file's ends",
        else => @errorName(e),
    }});
}
