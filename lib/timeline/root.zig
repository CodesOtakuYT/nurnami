//! A single-track cut timeline: clips (spans of source media) laid end to end.
//!
//! Every change is an `Edit` passed to `apply` — the one place the clip list
//! changes. Each applied edit is undoable: the clip list before it is kept on the
//! undo stack (clips are a few words each; snapshots keep undo exact and simple),
//! and a new edit clears redo.
//!
//! Times: timeline ns from 0 (clip i starts where clip i−1 ends); source ns are
//! presentation times in a clip's source file.
const std = @import("std");
/// Multi-track (layered video, mixed audio, free placement).
pub const Project = @import("Project.zig");
/// A project as a file (ZON), with moved media found again.
pub const save = @import("save.zig");

pub const SourceId = u32;

pub const Source = struct {
    path: []u8,
    /// Media duration (ns).
    duration: i64,
};

pub const Clip = struct {
    source: SourceId,
    /// Source span [in, out).
    in: i64,
    out: i64,

    pub fn len(c: Clip) i64 {
        return c.out - c.in;
    }
};

/// Shortest clip an edit may leave (ns): splits and trims closer than this to a
/// clip's edge are refused (error.TooShort).
pub const min_clip: i64 = std.time.ns_per_ms;

pub const Edit = union(enum) {
    /// Append a whole source (or a span of it) at the end.
    append: Clip,
    /// Insert before clip `at` (`at` = count: at the end).
    insert: struct { at: usize, clip: Clip },
    /// Cut the clip under timeline time `at` in two there.
    split: i64,
    /// Move clip `clip`'s start (source ns) — its left edge; later clips ripple.
    trim_in: struct { clip: usize, in: i64 },
    /// Move its end.
    trim_out: struct { clip: usize, out: i64 },
    /// Delete a clip; later clips close the gap.
    remove: usize,
    /// Move clip `from` to position `to` (in the list without it).
    move: struct { from: usize, to: usize },
};

pub const Error = error{ OutOfRange, TooShort, UnknownSource, NothingToUndo, NothingToRedo } || std.mem.Allocator.Error;

/// Where timeline time lands.
pub const Location = struct {
    clip: usize,
    /// Timeline time the clip starts at.
    start: i64,
    source: SourceId,
    source_ns: i64,
};

gpa: std.mem.Allocator,
sources: std.ArrayList(Source) = .empty,
clips: std.ArrayList(Clip) = .empty,
undo_stack: std.ArrayList([]Clip) = .empty,
redo_stack: std.ArrayList([]Clip) = .empty,
/// Bumped by every change (views redraw / rebuild on it).
version: u64 = 0,

const Timeline = @This();

pub fn init(gpa: std.mem.Allocator) Timeline {
    return .{ .gpa = gpa };
}

pub fn deinit(t: *Timeline) void {
    for (t.sources.items) |s| t.gpa.free(s.path);
    t.sources.deinit(t.gpa);
    t.clips.deinit(t.gpa);
    for (t.undo_stack.items) |s| t.gpa.free(s);
    t.undo_stack.deinit(t.gpa);
    for (t.redo_stack.items) |s| t.gpa.free(s);
    t.redo_stack.deinit(t.gpa);
}

/// Register a source file (its duration measured by the caller). Not an edit:
/// sources outlive the clips that reference them.
pub fn addSource(t: *Timeline, path: []const u8, length: i64) !SourceId {
    for (t.sources.items, 0..) |s, i| if (std.mem.eql(u8, s.path, path)) return @intCast(i);
    try t.sources.append(t.gpa, .{ .path = try t.gpa.dupe(u8, path), .duration = length });
    return @intCast(t.sources.items.len - 1);
}

pub fn duration(t: *const Timeline) i64 {
    var d: i64 = 0;
    for (t.clips.items) |c| d += c.len();
    return d;
}

/// Timeline time of clip `i`'s start.
pub fn clipStart(t: *const Timeline, i: usize) i64 {
    var d: i64 = 0;
    for (t.clips.items[0..i]) |c| d += c.len();
    return d;
}

/// The clip under timeline time `at` (the end belongs to the last clip).
pub fn locate(t: *const Timeline, at: i64) ?Location {
    if (t.clips.items.len == 0 or at < 0) return null;
    var start: i64 = 0;
    for (t.clips.items, 0..) |c, i| {
        const last = i + 1 == t.clips.items.len;
        if (at < start + c.len() or (last and at == start + c.len()))
            return .{ .clip = i, .start = start, .source = c.source, .source_ns = c.in + (at - start) };
        start += c.len();
    }
    return null;
}

pub fn apply(t: *Timeline, e: Edit) Error!void {
    try t.check(e);
    const before = try t.gpa.dupe(Clip, t.clips.items);
    errdefer t.gpa.free(before);
    try t.undo_stack.ensureUnusedCapacity(t.gpa, 1);
    try t.change(e);
    t.undo_stack.appendAssumeCapacity(before);
    for (t.redo_stack.items) |s| t.gpa.free(s);
    t.redo_stack.clearRetainingCapacity();
    t.version += 1;
}

pub fn canUndo(t: *const Timeline) bool {
    return t.undo_stack.items.len > 0;
}

pub fn canRedo(t: *const Timeline) bool {
    return t.redo_stack.items.len > 0;
}

pub fn undo(t: *Timeline) Error!void {
    return t.swap(&t.undo_stack, &t.redo_stack, error.NothingToUndo);
}

pub fn redo(t: *Timeline) Error!void {
    return t.swap(&t.redo_stack, &t.undo_stack, error.NothingToRedo);
}

fn swap(t: *Timeline, from: *std.ArrayList([]Clip), to: *std.ArrayList([]Clip), empty: Error) Error!void {
    if (from.items.len == 0) return empty;
    // Everything that can fail first: the swap itself can't.
    try to.ensureUnusedCapacity(t.gpa, 1);
    try t.clips.ensureTotalCapacity(t.gpa, from.items[from.items.len - 1].len);
    const now = try t.gpa.dupe(Clip, t.clips.items);
    const snap = from.pop().?;
    defer t.gpa.free(snap);
    t.clips.clearRetainingCapacity();
    t.clips.appendSliceAssumeCapacity(snap);
    to.appendAssumeCapacity(now);
    t.version += 1;
}

/// Validate without changing anything.
fn check(t: *const Timeline, e: Edit) Error!void {
    const n = t.clips.items.len;
    switch (e) {
        .append => |c| try t.checkClip(c),
        .insert => |x| {
            if (x.at > n) return error.OutOfRange;
            try t.checkClip(x.clip);
        },
        .split => |at| {
            const l = t.locate(at) orelse return error.OutOfRange;
            const c = t.clips.items[l.clip];
            if (l.source_ns - c.in < min_clip or c.out - l.source_ns < min_clip) return error.TooShort;
        },
        .trim_in => |x| {
            if (x.clip >= n) return error.OutOfRange;
            const c = t.clips.items[x.clip];
            if (x.in < 0) return error.OutOfRange;
            if (c.out - x.in < min_clip) return error.TooShort;
        },
        .trim_out => |x| {
            if (x.clip >= n) return error.OutOfRange;
            const c = t.clips.items[x.clip];
            if (x.out > t.sources.items[c.source].duration) return error.OutOfRange;
            if (x.out - c.in < min_clip) return error.TooShort;
        },
        .remove => |i| if (i >= n) return error.OutOfRange,
        .move => |x| if (x.from >= n or x.to >= n) return error.OutOfRange,
    }
}

fn checkClip(t: *const Timeline, c: Clip) Error!void {
    if (c.source >= t.sources.items.len) return error.UnknownSource;
    if (c.in < 0 or c.out > t.sources.items[c.source].duration) return error.OutOfRange;
    if (c.len() < min_clip) return error.TooShort;
}

/// Checked already; only allocation can fail.
fn change(t: *Timeline, e: Edit) !void {
    const cl = &t.clips;
    switch (e) {
        .append => |c| try cl.append(t.gpa, c),
        .insert => |x| try cl.insert(t.gpa, x.at, x.clip),
        .split => |at| {
            const l = t.locate(at).?;
            const c = cl.items[l.clip];
            try cl.insert(t.gpa, l.clip + 1, .{ .source = c.source, .in = l.source_ns, .out = c.out });
            cl.items[l.clip].out = l.source_ns;
        },
        .trim_in => |x| cl.items[x.clip].in = x.in,
        .trim_out => |x| cl.items[x.clip].out = x.out,
        .remove => |i| _ = cl.orderedRemove(i),
        .move => |x| {
            const c = cl.orderedRemove(x.from);
            cl.insertAssumeCapacity(x.to, c);
        },
    }
}

const testing = std.testing;
const s_ = std.time.ns_per_s;

fn spans(t: *const Timeline) ![]const [2]i64 {
    const out = try testing.allocator.alloc([2]i64, t.clips.items.len);
    for (out, t.clips.items) |*o, c| o.* = .{ @divTrunc(c.in, std.time.ns_per_ms), @divTrunc(c.out, std.time.ns_per_ms) };
    return out;
}

fn expectSpans(t: *const Timeline, want: []const [2]i64) !void {
    const got = try spans(t);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices([2]i64, want, got);
}

test "split, trim, remove, move — and the timeline ripples" {
    var t = init(testing.allocator);
    defer t.deinit();
    const a = try t.addSource("a.mkv", 10 * s_);
    try t.apply(.{ .append = .{ .source = a, .in = 0, .out = 10 * s_ } });
    try t.apply(.{ .split = 4 * s_ });
    try t.apply(.{ .split = 7 * s_ });
    try expectSpans(&t, &.{ .{ 0, 4000 }, .{ 4000, 7000 }, .{ 7000, 10000 } });
    try t.apply(.{ .remove = 1 });
    try expectSpans(&t, &.{ .{ 0, 4000 }, .{ 7000, 10000 } });
    try testing.expectEqual(7 * s_, t.duration());
    // Timeline 5 s is source 8 s (second clip starts at 4 s, from source 7 s).
    const l = t.locate(5 * s_).?;
    try testing.expectEqual(@as(usize, 1), l.clip);
    try testing.expectEqual(8 * s_, l.source_ns);
    try t.apply(.{ .trim_in = .{ .clip = 1, .in = 8 * s_ } });
    try t.apply(.{ .trim_out = .{ .clip = 0, .out = 3 * s_ } });
    try expectSpans(&t, &.{ .{ 0, 3000 }, .{ 8000, 10000 } });
    try t.apply(.{ .move = .{ .from = 1, .to = 0 } });
    try expectSpans(&t, &.{ .{ 8000, 10000 }, .{ 0, 3000 } });
    try testing.expectEqual(2 * s_, t.clipStart(1));
}

test "refused edits change nothing" {
    var t = init(testing.allocator);
    defer t.deinit();
    const a = try t.addSource("a.mkv", 10 * s_);
    try testing.expectError(error.UnknownSource, t.apply(.{ .append = .{ .source = 5, .in = 0, .out = s_ } }));
    try t.apply(.{ .append = .{ .source = a, .in = 0, .out = 10 * s_ } });
    const v = t.version;
    try testing.expectError(error.TooShort, t.apply(.{ .split = 0 }));
    try testing.expectError(error.OutOfRange, t.apply(.{ .split = 11 * s_ }));
    try testing.expectError(error.OutOfRange, t.apply(.{ .trim_out = .{ .clip = 0, .out = 11 * s_ } }));
    try testing.expectError(error.TooShort, t.apply(.{ .trim_in = .{ .clip = 0, .in = 10 * s_ } }));
    try testing.expectError(error.OutOfRange, t.apply(.{ .remove = 1 }));
    try testing.expectEqual(v, t.version);
    try testing.expect(!t.canRedo());
    try testing.expectEqual(@as(usize, 1), t.undo_stack.items.len);
}

test "undo and redo walk the edits; a new edit drops redo" {
    var t = init(testing.allocator);
    defer t.deinit();
    const a = try t.addSource("a.mkv", 10 * s_);
    try t.apply(.{ .append = .{ .source = a, .in = 0, .out = 10 * s_ } });
    try t.apply(.{ .split = 5 * s_ });
    try t.apply(.{ .remove = 0 });
    try expectSpans(&t, &.{.{ 5000, 10000 }});
    try t.undo();
    try expectSpans(&t, &.{ .{ 0, 5000 }, .{ 5000, 10000 } });
    try t.undo();
    try expectSpans(&t, &.{.{ 0, 10000 }});
    try t.redo();
    try expectSpans(&t, &.{ .{ 0, 5000 }, .{ 5000, 10000 } });
    try t.apply(.{ .remove = 1 });
    try testing.expect(!t.canRedo());
    try testing.expectError(error.NothingToRedo, t.redo());
    try t.undo();
    try t.undo();
    try t.undo();
    try testing.expectEqual(@as(usize, 0), t.clips.items.len);
    try testing.expectError(error.NothingToUndo, t.undo());
}

test "sources are shared by path" {
    var t = init(testing.allocator);
    defer t.deinit();
    const a = try t.addSource("a.mkv", s_);
    const b = try t.addSource("b.mkv", s_);
    try testing.expectEqual(a, try t.addSource("a.mkv", s_));
    try testing.expect(a != b);
}

test {
    _ = Project;
    _ = save;
}
