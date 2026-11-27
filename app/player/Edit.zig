//! Edit mode: cut the playing file on a timeline (lib/timeline) and export the cut
//! (media.cut: only GOPs a cut falls inside are re-encoded).
//!
//! Every edit command is an `Op` through `apply`. Preview follows the timeline:
//! playing past a clip's end jumps to the next clip's start (`follow`, per frame),
//! and the strip seeks in timeline time. Cuts land on the frame on screen (its
//! presentation time): split puts it first in the right-hand clip, trim in starts
//! a clip with it, trim out ends a clip after it.
const Edit = @This();
const std = @import("std");
const rtm = @import("runtime");
const media = rtm.media;
const sys = rtm.sys;
const icons = @import("icons");
const timeline = @import("timeline");
const App = @import("App.zig");

pub const Op = union(enum) {
    /// Cut the clip under the playhead in two at the frame shown.
    split,
    /// Delete the selected clip (else the one under the playhead).
    remove,
    /// The selected (else current) clip starts / ends at the frame shown.
    trim_in,
    trim_out,
    /// The selected (else current) clip one place earlier (−1) / later (+1).
    move: i8,
    undo,
    redo,
    select: usize,
    /// Timeline time; `scrub` while dragging.
    seek: struct { t: i64, scrub: bool = false },
    export_cut,
};

on: bool = false,
tl: ?timeline = null,
selected: ?usize = null,
/// The clip preview is playing (which clip a source time belongs to is
/// ambiguous when clips overlap in the source: the last one sought wins).
current: ?usize = null,
job: ?*media.cut.Job = null,
/// The playhead's last known timeline time: shown while the frame on screen is
/// outside every clip (a landing's keyframe before the clip, a part just cut).
last_head: i64 = 0,
/// Thumbnails of the file for the strip (by source time: edits keep them).
thumbs: ?*media.Thumbnails = null,

pub fn deinit(e: *Edit) void {
    if (e.thumbs) |th| th.destroy();
    if (e.tl) |*t| t.deinit();
    if (e.job) |j| _ = j.join() catch {};
}

/// The file changed: its timeline goes (an export keeps running).
pub fn reset(e: *Edit) void {
    if (e.thumbs) |th| th.destroy();
    e.thumbs = null;
    if (e.tl) |*t| t.deinit();
    e.tl = null;
    e.selected = null;
    e.current = null;
}

pub fn toggle(e: *Edit, a: *App) !void {
    e.on = !e.on;
    if (e.on and e.tl == null) {
        // The whole file as one clip.
        var t = timeline.init(a.rt.gpa);
        errdefer t.deinit();
        const dur = a.player.duration();
        if (dur <= 0) return error.UnknownDuration;
        const src = try t.addSource(a.player.path, dur);
        try t.apply(.{ .append = .{ .source = src, .in = 0, .out = dur } });
        // Not an undoable step: the starting point.
        for (t.undo_stack.items) |s| a.rt.gpa.free(s);
        t.undo_stack.clearRetainingCapacity();
        e.tl = t;
        e.current = 0;
        e.thumbs = media.Thumbnails.start(a.rt.gpa, &a.dev.ctx, &a.dev.heap, a.player.path, .{}) catch |err| blk: {
            a.say(icons.@"circle-alert", "No thumbnails: {t}", .{err});
            break :blk null;
        };
    }
    a.say(icons.scissors, "{s}", .{if (e.on) "Editing: B split · I/O trim · Delete remove · −/= move · Z/Y undo · X export" else "Editing off"});
}

/// The clip the frame on screen belongs to (the current one if it holds it).
pub fn clipAtFrame(e: *const Edit, a: *App) ?usize {
    const t = &(e.tl orelse return null);
    const src = a.frameTime();
    if (e.current) |c| if (c < t.clips.items.len and inClip(t.clips.items[c], src)) return c;
    for (t.clips.items, 0..) |cl, i| if (inClip(cl, src)) return i;
    return null;
}

fn inClip(c: timeline.Clip, src: i64) bool {
    return src >= c.in and src < c.out;
}

/// Timeline time of the frame on screen.
pub fn playhead(e: *const Edit, a: *App) ?i64 {
    const t = &(e.tl orelse return null);
    const i = e.clipAtFrame(a) orelse return null;
    return t.clipStart(i) + (a.frameTime() - t.clips.items[i].in);
}

/// The playhead to show: the frame on screen, else where it last was (clamped
/// to the cut) — it never disappears.
pub fn shownHead(e: *Edit, a: *App) i64 {
    const t = &(e.tl orelse return 0);
    if (e.playhead(a)) |h| e.last_head = h;
    e.last_head = std.math.clamp(e.last_head, 0, @max(0, t.duration() - 1));
    return e.last_head;
}

/// The clip edits apply to: the selected one, else the one under the playhead.
fn target(e: *const Edit, a: *App) ?usize {
    const t = &(e.tl orelse return null);
    if (e.selected) |s| if (s < t.clips.items.len) return s;
    return e.clipAtFrame(a);
}

pub fn apply(e: *Edit, a: *App, op: Op) !void {
    const t = &(e.tl orelse return a.say(icons.scissors, "Not editing (R)", .{}));
    const frame = a.frameNs();
    switch (op) {
        .split => {
            const at = e.playhead(a) orelse return a.say(icons.@"circle-alert", "The frame shown isn't in the cut", .{});
            try t.apply(.{ .split = at });
            e.selected = null;
            a.say(icons.scissors, "Split at {f}", .{@import("Ui.zig").Time{ .ns = at }});
        },
        .remove => {
            const i = e.target(a) orelse return;
            if (t.clips.items.len == 1) return a.say(icons.@"circle-alert", "Can't remove the last clip", .{});
            try t.apply(.{ .remove = i });
            e.selected = null;
            e.current = @min(i, t.clips.items.len - 1);
            try e.seekTimeline(a, t.clipStart(e.current.?), false);
            a.say(icons.trash, "Clip removed", .{});
        },
        .trim_in => {
            const i = e.target(a) orelse return;
            try t.apply(.{ .trim_in = .{ .clip = i, .in = a.frameTime() } });
            a.say(icons.@"arrow-right-to-line", "Clip starts here", .{});
        },
        .trim_out => {
            const i = e.target(a) orelse return;
            // After this frame (half a frame on: its time rounds either way).
            try t.apply(.{ .trim_out = .{ .clip = i, .out = @min(a.frameTime() + @divTrunc(frame, 2), t.sources.items[t.clips.items[i].source].duration) } });
            a.say(icons.@"arrow-left-to-line", "Clip ends here", .{});
        },
        .move => |d| {
            const i = e.target(a) orelse return;
            const to = @as(i64, @intCast(i)) + d;
            if (to < 0 or to >= t.clips.items.len) return;
            try t.apply(.{ .move = .{ .from = i, .to = @intCast(to) } });
            e.selected = @intCast(to);
            e.current = @intCast(to);
            a.say(icons.@"move-horizontal", "Clip moved", .{});
        },
        .undo => {
            t.undo() catch return a.say(icons.undo, "Nothing to undo", .{});
            e.selected = null;
            a.say(icons.undo, "Undone", .{});
        },
        .redo => {
            t.redo() catch return a.say(icons.redo, "Nothing to redo", .{});
            e.selected = null;
            a.say(icons.redo, "Redone", .{});
        },
        .select => |i| e.selected = if (e.selected == i) null else i,
        .seek => |s| try e.seekTimeline(a, s.t, s.scrub),
        .export_cut => try e.startExport(a),
    }
}

/// One frame on (+1) or back (−1) in the cut: past a clip's edge to the
/// neighbouring clip's first / last frame; held at the cut's ends.
pub fn step(e: *Edit, a: *App, d: i8) !void {
    const t = &(e.tl orelse return);
    const frame = a.frameNs();
    const c = e.clipAtFrame(a) orelse e.current orelse 0;
    if (c >= t.clips.items.len) return;
    const cl = t.clips.items[c];
    const src = std.math.clamp(a.frameTime(), cl.in, cl.out - 1);
    var to = src + d * frame;
    var clip = c;
    // Half a frame of slack: frame times round either way.
    if (d > 0 and to >= cl.out - @divTrunc(frame, 2)) {
        if (c + 1 >= t.clips.items.len) return;
        clip = c + 1;
        to = t.clips.items[clip].in;
    } else if (d < 0 and to < cl.in) {
        if (c == 0) return;
        clip = c - 1;
        const prev = t.clips.items[clip];
        to = @max(prev.in, prev.out - frame);
    }
    e.current = clip;
    e.last_head = t.clipStart(clip) + (to - t.clips.items[clip].in);
    try a.player.seek(to, .exact);
}

fn seekTimeline(e: *Edit, a: *App, at: i64, scrub: bool) !void {
    const t = &(e.tl orelse return);
    const l = t.locate(std.math.clamp(at, 0, t.duration() - 1)) orelse return;
    e.current = l.clip;
    e.last_head = at;
    try a.player.seek(l.source_ns, if (scrub) .scrub else .exact);
}

/// The preview is at the cut's end (the last clip's last frame shown, or the
/// source ended): play starts the cut over.
pub fn atEnd(e: *const Edit, a: *App) bool {
    if (!e.on) return false;
    const t = &(e.tl orelse return false);
    if (a.player.finished()) return true;
    const last = t.clips.items[t.clips.items.len - 1];
    return e.current == t.clips.items.len - 1 and a.frameTime() >= last.out - a.frameNs();
}

/// Per frame: preview follows the timeline, and a finished export reports.
pub fn update(e: *Edit, a: *App) void {
    if (e.job) |j| if (j.done()) {
        e.job = null;
        if (j.join()) |st| {
            a.say(icons.@"circle-check", "Exported · {d} of {d} GOPs re-encoded, the rest copied", .{ st.reencoded_gops, st.gops });
        } else |err| a.say(icons.@"circle-alert", "Export failed: {t}", .{err});
    };
    if (!e.on) return;
    const t = &(e.tl orelse return);
    const p = a.player;
    if (p.state != .playing) return; // landings and pauses: nothing to follow
    const src = p.position();
    const c = e.current orelse 0;
    if (c >= t.clips.items.len) return;
    const cl = t.clips.items[c];
    // Inside the current clip (half a frame early counts as its end).
    if (src >= cl.in and src < cl.out - @divTrunc(a.frameNs(), 2)) return;
    if (src < cl.in) {
        // The file looped past the last clip's end (its end is the file's): the
        // cut again. Else before it (a seek in the source): back to its start.
        if (c + 1 == t.clips.items.len and p.looping) {
            e.seekTimeline(a, 0, false) catch {};
        } else p.seek(cl.in, .exact) catch {};
        return;
    }
    if (c + 1 < t.clips.items.len) {
        e.current = c + 1;
        p.seek(t.clips.items[c + 1].in, .exact) catch {};
    } else if (p.looping) {
        e.seekTimeline(a, 0, false) catch {}; // looping: the cut again
    } else {
        p.setPaused(true); // the cut's end
    }
}

/// The cut → ~/Videos/nurnami/<name>-cut.mkv, on its own thread.
fn startExport(e: *Edit, a: *App) !void {
    if (e.job != null) return a.say(icons.hourglass, "Already exporting", .{});
    const t = &(e.tl orelse return);
    const gpa = a.rt.gpa;
    const spans = try gpa.alloc(media.cut.Span, t.clips.items.len);
    defer gpa.free(spans);
    for (spans, t.clips.items) |*s, c| s.* = .{ .path = t.sources.items[c.source].path, .in = c.in, .out = c.out };
    const dir = try std.fs.path.join(gpa, &.{ a.home, "Videos", "nurnami" });
    defer gpa.free(dir);
    std.Io.Dir.cwd().createDirPath(a.io, dir) catch {};
    const out = try std.fmt.allocPrint(gpa, "{s}/{s}-cut.mkv", .{ dir, std.fs.path.stem(a.player.path) });
    defer gpa.free(out);
    e.job = try media.cut.Job.start(gpa, &a.dev.ctx, &a.dev.heap, spans, out);
    a.say(icons.@"file-video", "Exporting {s}…", .{std.fs.path.basename(out)});
}
