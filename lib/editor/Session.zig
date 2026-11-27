//! An editing session on one file: its cut (lib/timeline), the player playing it
//! (runtime.Player.setEditList after each edit: joins and loops without gaps), the
//! file's thumbnails, and the export (media.cut: only GOPs a cut falls inside are
//! re-encoded).
//!
//! Every edit is an `Op` through `apply`. Cuts land on the frame on screen: split
//! puts it first in the right-hand clip, trim in starts a clip with it, trim out
//! ends a clip after it. What happened is told to the host (`Host.say`) — the app
//! shows it its own way.
const Session = @This();
const std = @import("std");
const rtm = @import("runtime");
const media = rtm.media;
const gpu = rtm.gpu;
const Timeline = @import("timeline");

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
    /// Select clip i (again: deselect).
    select: usize,
    /// Timeline time; `scrub` while dragging.
    seek: struct { t: i64, scrub: bool = false },
    export_cut,
};

/// What the host is told.
pub const Note = enum {
    split,
    removed,
    trimmed_in,
    trimmed_out,
    moved,
    undone,
    redone,
    nothing,
    refused,
    exporting,
    exported,
    failed,
};

pub const Host = struct {
    ctx: *anyopaque,
    say: *const fn (ctx: *anyopaque, note: Note, text: []const u8) void,
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
heap: *gpu.Heap,
player: *rtm.Player,
host: Host,
/// Where exports go (owned).
export_dir: []u8,
tl: Timeline,
selected: ?usize = null,
job: ?*media.cut.Job = null,
/// Thumbnails of the file for the strip (by source time: edits keep them).
thumbs: ?*media.Thumbnails = null,

/// The player's file as one clip (what it plays already).
pub fn init(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, player: *rtm.Player, export_dir: []const u8, host: Host) !Session {
    var t = Timeline.init(gpa);
    errdefer t.deinit();
    const dur = player.video.durationNs();
    if (dur <= 0) return error.UnknownDuration;
    const src = try t.addSource(player.path, dur);
    try t.apply(.{ .append = .{ .source = src, .in = 0, .out = dur } });
    // Not an undoable step: the starting point.
    for (t.undo_stack.items) |s| gpa.free(s);
    t.undo_stack.clearRetainingCapacity();
    var s: Session = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .player = player, .host = host, .export_dir = try gpa.dupe(u8, export_dir), .tl = t };
    s.thumbs = media.Thumbnails.start(gpa, ctx, heap, player.path, .{}) catch |err| blk: {
        s.sayf(.failed, "No thumbnails: {t}", .{err});
        break :blk null;
    };
    return s;
}

/// The player stays as it is (the caller decides what it plays next); a running
/// export finishes first.
pub fn deinit(s: *Session) void {
    if (s.thumbs) |th| th.destroy();
    if (s.job) |j| _ = j.join() catch {};
    s.tl.deinit();
    s.gpa.free(s.export_dir);
}

fn sayf(s: *Session, note: Note, comptime f: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    s.host.say(s.host.ctx, note, std.fmt.bufPrint(&buf, f, args) catch buf[0..0]);
}

/// Source (file) time of the frame on screen.
pub fn frameSource(s: *const Session) i64 {
    const p = s.player;
    return p.sourceAt(p.position());
}

/// A frame's duration (ns), from the stream rate.
pub fn frameNs(s: *const Session) i64 {
    const f = s.player.view.queue.fps_ns;
    return if (f > 0) f else std.time.ns_per_s / 30;
}

/// Timeline time of the frame on screen.
pub fn playhead(s: *const Session) i64 {
    return s.player.position();
}

/// The clip under the playhead.
pub fn clipAtPlayhead(s: *const Session) ?usize {
    const l = s.tl.locate(s.playhead()) orelse return null;
    return l.clip;
}

/// The clip edits apply to: the selected one, else the one under the playhead.
fn target(s: *const Session) ?usize {
    if (s.selected) |i| if (i < s.tl.clips.items.len) return i;
    return s.clipAtPlayhead();
}

/// The player plays the cut as it is now, landing at timeline time `at`.
pub fn play(s: *Session, at: i64) !void {
    const spans = try s.gpa.alloc(media.EditList.Span, s.tl.clips.items.len);
    defer s.gpa.free(spans);
    for (spans, s.tl.clips.items) |*sp, c| sp.* = .{ .in = c.in, .out = c.out };
    try s.player.setEditList(spans, std.math.clamp(at, 0, @max(0, s.tl.duration() - 1)));
}

/// Play the cut again where the frame on screen is in it (back from playing the
/// whole file).
pub fn resumeCut(s: *Session) !void {
    const src = s.frameSource();
    var at: i64 = 0;
    for (s.tl.clips.items, 0..) |c, i| if (src >= c.in and src < c.out) {
        at = s.tl.clipStart(i) + (src - c.in);
        break;
    };
    try s.play(at);
}

pub fn apply(s: *Session, op: Op) !void {
    const t = &s.tl;
    const head = s.playhead();
    switch (op) {
        .split => {
            try t.apply(.{ .split = head });
            s.selected = null;
            try s.play(head);
            s.sayf(.split, "Split at {d:.2} s", .{@as(f64, @floatFromInt(head)) / 1e9});
        },
        .remove => {
            const i = s.target() orelse return;
            if (t.clips.items.len == 1) return s.sayf(.refused, "Can't remove the last clip", .{});
            try t.apply(.{ .remove = i });
            s.selected = null;
            try s.play(t.clipStart(@min(i, t.clips.items.len - 1)));
            s.sayf(.removed, "Clip removed", .{});
        },
        .trim_in => {
            const i = s.target() orelse return;
            try t.apply(.{ .trim_in = .{ .clip = i, .in = s.frameSource() } });
            try s.play(t.clipStart(i)); // the frame shown starts the clip now
            s.sayf(.trimmed_in, "Clip starts here", .{});
        },
        .trim_out => {
            const i = s.target() orelse return;
            // After this frame (half a frame on: its time rounds either way).
            const dur = t.sources.items[t.clips.items[i].source].duration;
            try t.apply(.{ .trim_out = .{ .clip = i, .out = @min(s.frameSource() + @divTrunc(s.frameNs(), 2), dur) } });
            try s.play(head);
            s.sayf(.trimmed_out, "Clip ends here", .{});
        },
        .move => |d| {
            const i = s.target() orelse return;
            const to = @as(i64, @intCast(i)) + d;
            if (to < 0 or to >= t.clips.items.len) return;
            try t.apply(.{ .move = .{ .from = i, .to = @intCast(to) } });
            s.selected = @intCast(to);
            try s.play(t.clipStart(@intCast(to)));
            s.sayf(.moved, "Clip moved", .{});
        },
        .undo => {
            t.undo() catch return s.sayf(.nothing, "Nothing to undo", .{});
            s.selected = null;
            try s.play(head);
            s.sayf(.undone, "Undone", .{});
        },
        .redo => {
            t.redo() catch return s.sayf(.nothing, "Nothing to redo", .{});
            s.selected = null;
            try s.play(head);
            s.sayf(.redone, "Redone", .{});
        },
        .select => |i| s.selected = if (s.selected == i) null else i,
        .seek => |sk| try s.player.seek(sk.t, if (sk.scrub) .scrub else .exact),
        .export_cut => try s.startExport(),
    }
}

/// The running export, handed over (to an `Exports`): the session no longer
/// reports it, and `deinit` doesn't wait for it.
pub fn detachJob(s: *Session) ?*media.cut.Job {
    const j = s.job;
    s.job = null;
    return j;
}

/// Per frame: a finished export reports.
pub fn update(s: *Session) void {
    if (s.job) |j| if (j.done()) {
        s.job = null;
        if (j.join()) |st| {
            s.sayf(.exported, "Exported · {d} of {d} GOPs re-encoded, the rest copied", .{ st.reencoded_gops, st.gops });
        } else |err| s.sayf(.failed, "Export failed: {t}", .{err});
    };
}

/// The cut → <export_dir>/<name>-cut.mkv, on its own thread.
fn startExport(s: *Session) !void {
    if (s.job != null) return s.sayf(.refused, "Already exporting", .{});
    const t = &s.tl;
    const spans = try s.gpa.alloc(media.cut.Span, t.clips.items.len);
    defer s.gpa.free(spans);
    for (spans, t.clips.items) |*sp, c| sp.* = .{ .path = t.sources.items[c.source].path, .in = c.in, .out = c.out };
    const out = try std.fmt.allocPrint(s.gpa, "{s}/{s}-cut.mkv", .{ s.export_dir, std.fs.path.stem(s.player.path) });
    defer s.gpa.free(out);
    s.job = try media.cut.Job.start(s.gpa, s.ctx, s.heap, spans, out);
    s.sayf(.exporting, "Exporting {s}…", .{std.fs.path.basename(out)});
}
