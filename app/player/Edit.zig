//! Edit mode: cut the playing file on a timeline (lib/timeline) and export the cut
//! (media.cut: only GOPs a cut falls inside are re-encoded).
//!
//! Every edit command is an `Op` through `apply`. The player plays the cut itself
//! (Player.setEditList after each edit: its timeline is the cut's, joins and loops
//! without gaps), so the playhead is simply the player's position. Cuts land on the
//! frame on screen: split puts it first in the right-hand clip, trim in starts a
//! clip with it, trim out ends a clip after it.
const Edit = @This();
const std = @import("std");
const rtm = @import("runtime");
const media = rtm.media;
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
job: ?*media.cut.Job = null,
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
}

pub fn toggle(e: *Edit, a: *App) !void {
    e.on = !e.on;
    if (e.on) {
        if (e.tl == null) {
            // The whole file as one clip (what the player plays already).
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
            e.thumbs = media.Thumbnails.start(a.rt.gpa, &a.dev.ctx, &a.dev.heap, a.player.path, .{}) catch |err| blk: {
                a.say(icons.@"circle-alert", "No thumbnails: {t}", .{err});
                break :blk null;
            };
        } else {
            // Back to the cut kept from before, where the frame on screen is in it.
            const t = &e.tl.?;
            const src = a.frameTime();
            var at: i64 = 0;
            for (t.clips.items, 0..) |c, i| if (src >= c.in and src < c.out) {
                at = t.clipStart(i) + (src - c.in);
                break;
            };
            try e.play(a, at);
        }
    } else {
        // The whole file again, at the frame on screen.
        try a.player.clearEditList(a.frameTime());
    }
    a.say(icons.scissors, "{s}", .{if (e.on) "Editing: B split · I/O trim · Delete remove · −/= move · Z/Y undo · X export" else "Editing off"});
}

/// Timeline time of the frame on screen.
pub fn playhead(e: *const Edit, a: *App) i64 {
    _ = e;
    return a.player.shown() orelse a.player.position();
}

/// The clip under the playhead.
pub fn clipAtFrame(e: *const Edit, a: *App) ?usize {
    const t = &(e.tl orelse return null);
    const l = t.locate(e.playhead(a)) orelse return null;
    return l.clip;
}

/// The clip edits apply to: the selected one, else the one under the playhead.
fn target(e: *const Edit, a: *App) ?usize {
    const t = &(e.tl orelse return null);
    if (e.selected) |s| if (s < t.clips.items.len) return s;
    return e.clipAtFrame(a);
}

/// The player plays the cut as it is now, landing at timeline time `at`.
fn play(e: *Edit, a: *App, at: i64) !void {
    const t = &(e.tl orelse return);
    const gpa = a.rt.gpa;
    const spans = try gpa.alloc(media.EditList.Span, t.clips.items.len);
    defer gpa.free(spans);
    for (spans, t.clips.items) |*s, c| s.* = .{ .in = c.in, .out = c.out };
    try a.player.setEditList(spans, std.math.clamp(at, 0, @max(0, t.duration() - 1)));
}

pub fn apply(e: *Edit, a: *App, op: Op) !void {
    const t = &(e.tl orelse return a.say(icons.scissors, "Not editing (R)", .{}));
    const frame = a.frameNs();
    const head = e.playhead(a);
    switch (op) {
        .split => {
            try t.apply(.{ .split = head });
            e.selected = null;
            try e.play(a, head);
            a.say(icons.scissors, "Split at {f}", .{@import("Ui.zig").Time{ .ns = head }});
        },
        .remove => {
            const i = e.target(a) orelse return;
            if (t.clips.items.len == 1) return a.say(icons.@"circle-alert", "Can't remove the last clip", .{});
            try t.apply(.{ .remove = i });
            e.selected = null;
            try e.play(a, t.clipStart(@min(i, t.clips.items.len - 1)));
            a.say(icons.trash, "Clip removed", .{});
        },
        .trim_in => {
            const i = e.target(a) orelse return;
            try t.apply(.{ .trim_in = .{ .clip = i, .in = a.frameTime() } });
            try e.play(a, t.clipStart(i)); // the frame shown starts the clip now
            a.say(icons.@"arrow-right-to-line", "Clip starts here", .{});
        },
        .trim_out => {
            const i = e.target(a) orelse return;
            // After this frame (half a frame on: its time rounds either way).
            try t.apply(.{ .trim_out = .{ .clip = i, .out = @min(a.frameTime() + @divTrunc(frame, 2), t.sources.items[t.clips.items[i].source].duration) } });
            try e.play(a, head);
            a.say(icons.@"arrow-left-to-line", "Clip ends here", .{});
        },
        .move => |d| {
            const i = e.target(a) orelse return;
            const to = @as(i64, @intCast(i)) + d;
            if (to < 0 or to >= t.clips.items.len) return;
            try t.apply(.{ .move = .{ .from = i, .to = @intCast(to) } });
            e.selected = @intCast(to);
            try e.play(a, t.clipStart(@intCast(to)));
            a.say(icons.@"move-horizontal", "Clip moved", .{});
        },
        .undo => {
            t.undo() catch return a.say(icons.undo, "Nothing to undo", .{});
            e.selected = null;
            try e.play(a, head);
            a.say(icons.undo, "Undone", .{});
        },
        .redo => {
            t.redo() catch return a.say(icons.redo, "Nothing to redo", .{});
            e.selected = null;
            try e.play(a, head);
            a.say(icons.redo, "Redone", .{});
        },
        .select => |i| e.selected = if (e.selected == i) null else i,
        .seek => |s| try a.player.seek(s.t, if (s.scrub) .scrub else .exact),
        .export_cut => try e.startExport(a),
    }
}

/// Per frame: a finished export reports.
pub fn update(e: *Edit, a: *App) void {
    if (e.job) |j| if (j.done()) {
        e.job = null;
        if (j.join()) |st| {
            a.say(icons.@"circle-check", "Exported · {d} of {d} GOPs re-encoded, the rest copied", .{ st.reencoded_gops, st.gops });
        } else |err| a.say(icons.@"circle-alert", "Export failed: {t}", .{err});
    };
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
