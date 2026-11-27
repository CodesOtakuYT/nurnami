//! Where each file was left, so reopening it continues there. Stored as plain text
//! lines "<seconds>\t<absolute path>" in $XDG_STATE_HOME/nurnami/positions
//! (~/.local/state/…), most recent first, capped at `max_entries`.
//!
//! A position is kept only between 10 s from the start and 30 s before the end:
//! files watched to the end (or barely started) start from the beginning.
const Resume = @This();
const std = @import("std");

const max_entries = 500;
const min_ns = 10 * std.time.ns_per_s;
const tail_ns = 30 * std.time.ns_per_s;

gpa: std.mem.Allocator,
io: std.Io,
path: []u8,
/// Most recent first. Keys owned.
entries: std.ArrayList(Entry) = .empty,

const Entry = struct { path: []u8, ns: i64 };

pub fn load(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Resume {
    const dir = if (env.get("XDG_STATE_HOME")) |s| try std.fs.path.join(gpa, &.{ s, "nurnami" }) else try std.fs.path.join(gpa, &.{ env.get("HOME") orelse return error.NoHome, ".local", "state", "nurnami" });
    defer gpa.free(dir);
    var r: Resume = .{ .gpa = gpa, .io = io, .path = try std.fs.path.join(gpa, &.{ dir, "positions" }) };
    errdefer r.deinit();
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, r.path, gpa, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return r,
        else => return e,
    };
    defer gpa.free(bytes);
    try r.parse(bytes);
    return r;
}

fn parse(r: *Resume, bytes: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const secs = std.fmt.parseFloat(f64, line[0..tab]) catch continue;
        try r.entries.append(r.gpa, .{ .path = try r.gpa.dupe(u8, line[tab + 1 ..]), .ns = @intFromFloat(secs * std.time.ns_per_s) });
    }
}

pub fn deinit(r: *Resume) void {
    for (r.entries.items) |e| r.gpa.free(e.path);
    r.entries.deinit(r.gpa);
    r.gpa.free(r.path);
}

pub fn get(r: *const Resume, path: []const u8) ?i64 {
    for (r.entries.items) |e| if (std.mem.eql(u8, e.path, path)) return e.ns;
    return null;
}

/// Record (or forget, outside the useful range) where `path` is at.
pub fn put(r: *Resume, path: []const u8, ns: i64, duration: i64) !void {
    for (r.entries.items, 0..) |e, i| if (std.mem.eql(u8, e.path, path)) {
        r.gpa.free(e.path);
        _ = r.entries.orderedRemove(i);
        break;
    };
    if (ns < min_ns or (duration > 0 and ns > duration - tail_ns)) return;
    try r.entries.insert(r.gpa, 0, .{ .path = try r.gpa.dupe(u8, path), .ns = ns });
    while (r.entries.items.len > max_entries) r.gpa.free(r.entries.pop().?.path);
}

pub fn save(r: *const Resume) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(r.gpa);
    for (r.entries.items) |e| try out.print(r.gpa, "{d:.3}\t{s}\n", .{ @as(f64, @floatFromInt(e.ns)) / std.time.ns_per_s, e.path });
    try std.Io.Dir.cwd().writeFile(r.io, .{ .sub_path = r.path, .data = out.items });
}

test "put/get, range rules, parse round trip" {
    const gpa = std.testing.allocator;
    var r: Resume = .{ .gpa = gpa, .io = undefined, .path = try gpa.dupe(u8, "unused") };
    defer r.deinit();
    const s = std.time.ns_per_s;
    try r.put("/a.mkv", 60 * s, 600 * s);
    try r.put("/b.mkv", 5 * s, 600 * s); // too early: not kept
    try r.put("/c.mkv", 590 * s, 600 * s); // near the end: not kept
    try std.testing.expectEqual(@as(?i64, 60 * s), r.get("/a.mkv"));
    try std.testing.expectEqual(@as(?i64, null), r.get("/b.mkv"));
    try std.testing.expectEqual(@as(?i64, null), r.get("/c.mkv"));
    var r2: Resume = .{ .gpa = gpa, .io = undefined, .path = try gpa.dupe(u8, "unused") };
    defer r2.deinit();
    try r2.parse("60.000\t/a.mkv\n12.5\t/x y.mp4\n");
    try std.testing.expectEqual(@as(?i64, 12_500_000_000), r2.get("/x y.mp4"));
}
