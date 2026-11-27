//! The streams of a media file a player offers a choice of (audio, subtitles), with
//! the container's labels. Copied out: valid after the file is closed.
const std = @import("std");
const c = @import("c");
const Demux = @import("container").Demux;

pub const Track = struct {
    /// Container stream index (what decoders take).
    index: u32,
    kind: Demux.Kind,
    codec: []const u8,
    language: []const u8,
    title: []const u8,
    default: bool,
};

pub const List = struct {
    items: []Track,
    /// Owns the strings.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(l: *List) void {
        l.arena.deinit();
    }

    /// Tracks of `kind`, in container order.
    pub fn of(l: *const List, kind: Demux.Kind, buf: []Track) []Track {
        var n: usize = 0;
        for (l.items) |t| if (t.kind == kind and n < buf.len) {
            buf[n] = t;
            n += 1;
        };
        return buf[0..n];
    }
};

/// No tracks (a project with no files yet).
pub fn none(gpa: std.mem.Allocator) List {
    return .{ .items = &.{}, .arena = std.heap.ArenaAllocator.init(gpa) };
}

pub fn list(gpa: std.mem.Allocator, path: []const u8) !List {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const d = try Demux.open(gpa, path);
    defer d.close();
    var out: std.ArrayList(Track) = .empty;
    for (0..d.count()) |i| {
        const s = d.stream(@intCast(i));
        if (s.kind != .audio and s.kind != .subtitle) continue;
        try out.append(a, .{ .index = s.index, .kind = s.kind, .codec = try a.dupe(u8, s.codec), .language = try a.dupe(u8, s.language), .title = try a.dupe(u8, s.title), .default = s.default });
    }
    return .{ .items = try out.toOwnedSlice(a), .arena = arena };
}

test "tracks of a multi-track file, with labels" {
    var l = try list(std.testing.allocator, @import("test_media").multi);
    defer l.deinit();
    var buf: [8]Track = undefined;
    const audio = l.of(.audio, &buf);
    try std.testing.expectEqual(@as(usize, 2), audio.len);
    try std.testing.expectEqualStrings("eng", audio[0].language);
    try std.testing.expectEqualStrings("fra", audio[1].language);
    try std.testing.expectEqualStrings("Second", audio[1].title);
    try std.testing.expectEqual(@as(usize, 1), l.of(.subtitle, &buf).len);
}

/// What an editor needs to know of a file before placing it.
pub const Info = struct {
    duration: i64,
    has_video: bool,
    has_audio: bool,
    /// The video's coded size (0 without video).
    size: [2]u32,
    /// More than 8 bits a sample (10-bit HDR …).
    deep: bool = false,
};

pub fn probe(gpa: std.mem.Allocator, path: []const u8) !Info {
    const d = try Demux.open(gpa, path);
    defer d.close();
    const v = d.best(.video);
    return .{
        .duration = d.durationNs(),
        .has_video = v != null,
        .has_audio = d.best(.audio) != null,
        .size = if (v) |i| .{ @intCast(d.stream(i).params.width), @intCast(d.stream(i).params.height) } else .{ 0, 0 },
        .deep = if (v) |i| deep: {
            const desc = c.av_pix_fmt_desc_get(d.stream(i).params.format) orelse break :deep false;
            break :deep desc.*.comp[0].depth > 8;
        } else false,
    };
}

test "probe: a file's length, streams and size" {
    const i = try probe(std.testing.allocator, @import("test_media").av);
    try std.testing.expect(i.has_video and i.has_audio);
    try std.testing.expectEqual([2]u32{ 320, 180 }, i.size);
    try std.testing.expectApproxEqAbs(@as(f64, 2), @as(f64, @floatFromInt(i.duration)) / 1e9, 0.1);
}
