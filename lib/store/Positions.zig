//! Where each media file was left, so reopening it continues there (players,
//! editors). Keyed by the file's canonical path (resolved: `movie.mkv` and
//! `~/Videos/movie.mkv` are one file, two `a.mkv` in different folders are two).
//! Stored as plain text lines "<seconds>\t<path>" in the app's state directory
//! (`Files.statePath`: positions.txt), most recent first, capped at
//! `max_entries`, written atomically by `flush` (on each file switch and
//! periodically, so a crash loses at most the last period).
//!
//! A position is kept only between 10 s from the start and 30 s before the end:
//! files watched to the end (or barely started) start from the beginning.
const Positions = @This();
const std = @import("std");
const Files = @import("Files.zig");

pub const max_entries = 500;
const min_ns = 10 * std.time.ns_per_s;
const tail_ns = 30 * std.time.ns_per_s;

gpa: std.mem.Allocator,
files: Files,
/// The file (owned).
path: []u8,
/// Most recent first. Keys owned.
entries: std.ArrayList(Entry) = .empty,
/// Changed since the last `flush`.
dirty: bool = false,

const Entry = struct { path: []u8, ns: i64 };

pub fn load(gpa: std.mem.Allocator, files: Files) !Positions {
    var r: Positions = .{ .gpa = gpa, .files = files, .path = try files.statePath(gpa, "txt", "positions") };
    errdefer r.deinit();
    const bytes = files.read(gpa, r.path, 1 << 20) catch |e| switch (e) {
        error.FileNotFound => return r,
        else => return e,
    };
    defer gpa.free(bytes);
    try r.parse(bytes);
    return r;
}

fn parse(r: *Positions, bytes: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const secs = std.fmt.parseFloat(f64, line[0..tab]) catch continue;
        const p = try r.gpa.dupe(u8, line[tab + 1 ..]);
        errdefer r.gpa.free(p);
        try r.entries.append(r.gpa, .{ .path = p, .ns = @intFromFloat(secs * std.time.ns_per_s) });
    }
}

pub fn deinit(r: *Positions) void {
    for (r.entries.items) |e| r.gpa.free(e.path);
    r.entries.deinit(r.gpa);
    r.gpa.free(r.path);
}

/// The canonical key for `path` (a file that's gone keeps the path as given).
fn key(r: *const Positions, path: []const u8) ![]u8 {
    return r.files.absolute(r.gpa, path) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => r.gpa.dupe(u8, path),
    };
}

fn find(r: *const Positions, k: []const u8) ?usize {
    for (r.entries.items, 0..) |e, i| if (std.mem.eql(u8, e.path, k)) return i;
    return null;
}

/// Where `path` was left.
pub fn get(r: *const Positions, path: []const u8) ?i64 {
    const k = r.key(path) catch return null;
    defer r.gpa.free(k);
    return if (r.find(k)) |i| r.entries.items[i].ns else null;
}

/// Record (or forget, outside the useful range) where `path` is at.
pub fn put(r: *Positions, path: []const u8, ns: i64, duration: i64) !void {
    const k = try r.key(path);
    errdefer r.gpa.free(k);
    if (r.find(k)) |i| {
        if (r.entries.items[i].ns == ns and i == 0) return r.gpa.free(k);
        r.gpa.free(r.entries.orderedRemove(i).path);
        r.dirty = true;
    }
    if (ns < min_ns or (duration > 0 and ns > duration - tail_ns)) return r.gpa.free(k);
    try r.entries.insert(r.gpa, 0, .{ .path = k, .ns = ns });
    r.dirty = true;
    while (r.entries.items.len > max_entries) r.gpa.free(r.entries.pop().?.path);
}

/// Written (atomically) when anything changed since the last flush.
pub fn flush(r: *Positions) !void {
    if (!r.dirty) return;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(r.gpa);
    for (r.entries.items) |e| try out.print(r.gpa, "{d:.3}\t{s}\n", .{ @as(f64, @floatFromInt(e.ns)) / std.time.ns_per_s, e.path });
    try r.files.writeAtomic(r.path, out.items);
    r.dirty = false;
}

test "positions: range rules, canonical keys, saved and loaded" {
    const gpa = std.testing.allocator;
    var t = try Files.Testing.init(gpa);
    defer t.deinit(gpa);
    const f = t.files("test-positions");
    // A real file: reached by two spellings.
    const media = try std.fs.path.join(gpa, &.{ t.root, "a.mkv" });
    defer gpa.free(media);
    try f.writeAtomic(media, "x");
    const other = try std.fs.path.join(gpa, &.{ t.root, ".", "a.mkv" });
    defer gpa.free(other);
    const s = std.time.ns_per_s;
    {
        var r = try Positions.load(gpa, f);
        defer r.deinit();
        try r.put(media, 60 * s, 600 * s);
        try r.put("/gone/b.mkv", 5 * s, 600 * s); // too early: not kept
        try r.put("/gone/c.mkv", 590 * s, 600 * s); // near the end: not kept
        try std.testing.expectEqual(@as(?i64, 60 * s), r.get(other));
        try std.testing.expectEqual(@as(?i64, null), r.get("/gone/b.mkv"));
        try std.testing.expectEqual(@as(?i64, null), r.get("/gone/c.mkv"));
        try r.put("/gone/x y.mp4", 12_500_000_000, 0);
        try r.flush();
        try std.testing.expect(!r.dirty);
    }
    var r2 = try Positions.load(gpa, f);
    defer r2.deinit();
    try std.testing.expectEqual(@as(?i64, 12_500_000_000), r2.get("/gone/x y.mp4"));
    try std.testing.expectEqual(@as(?i64, 60 * s), r2.get(media));
    // Watched to the end: forgotten.
    try r2.put(other, 595 * s, 600 * s);
    try std.testing.expectEqual(@as(?i64, null), r2.get(media));
}
