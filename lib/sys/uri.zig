//! URIs of local files: what drag-and-drop (text/uri-list, RFC 2483) and file
//! pickers (the portal's file:// URIs) hand over. One decoder for both.
const std = @import("std");

/// file:///a%20b or file://host/a%20b → "/a b" (null: not a file:// URI, or
/// no path).
pub fn localPath(gpa: std.mem.Allocator, uri: []const u8) !?[:0]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    var rest = uri[prefix.len..];
    // file://host/path: skip an authority up to the path.
    if (rest.len > 0 and rest[0] != '/') rest = rest[(std.mem.indexOfScalar(u8, rest, '/') orelse return null)..];
    var p: std.ArrayList(u8) = .empty;
    errdefer p.deinit(gpa);
    var i: usize = 0;
    while (i < rest.len) {
        if (rest[i] == '%' and i + 3 <= rest.len) if (std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16)) |v| {
            try p.append(gpa, v);
            i += 3;
            continue;
        } else |_| {};
        try p.append(gpa, rest[i]);
        i += 1;
    }
    return try p.toOwnedSliceSentinel(gpa, 0);
}

/// text/uri-list (RFC 2483) → local paths: comment lines skipped, file:// only,
/// percent-decoded.
pub fn localPaths(gpa: std.mem.Allocator, list: []const u8) ![][:0]u8 {
    var out: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        const p = try localPath(gpa, line) orelse continue;
        errdefer gpa.free(p);
        try out.append(gpa, p);
    }
    return out.toOwnedSlice(gpa);
}

test "uri-list → paths" {
    const gpa = std.testing.allocator;
    const paths = try localPaths(gpa, "# comment\r\nfile:///home/me/My%20Movie.mkv\r\nhttps://example.com/x\r\nfile://localhost/tmp/a%2Bb.srt\r\n");
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("/home/me/My Movie.mkv", paths[0]);
    try std.testing.expectEqualStrings("/tmp/a+b.srt", paths[1]);
}

test "file uris decode to paths" {
    const gpa = std.testing.allocator;
    const p = (try localPath(gpa, "file:///home/me/My%20Videos/clip%231.mp4")).?;
    defer gpa.free(p);
    try std.testing.expectEqualStrings("/home/me/My Videos/clip#1.mp4", p);
    try std.testing.expect(try localPath(gpa, "https://example.com/x") == null);
    // A trailing escape, a host, a stray '%'.
    const h = (try localPath(gpa, "file://localhost/tmp/a%20")).?;
    defer gpa.free(h);
    try std.testing.expectEqualStrings("/tmp/a ", h);
    const s = (try localPath(gpa, "file:///100%")).?;
    defer gpa.free(s);
    try std.testing.expectEqualStrings("/100%", s);
}
