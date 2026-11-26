//! URI lists (text/uri-list, RFC 2483): what drag-and-drop and file pickers hand over.
const std = @import("std");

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
        const prefix = "file://";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        var rest = line[prefix.len..];
        // file://host/path: skip an authority up to the path.
        if (rest.len > 0 and rest[0] != '/') rest = rest[(std.mem.indexOfScalar(u8, rest, '/') orelse continue)..];
        var p: std.ArrayList(u8) = .empty;
        errdefer p.deinit(gpa);
        var i: usize = 0;
        while (i < rest.len) {
            if (rest[i] == '%' and i + 2 < rest.len) {
                const v = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch {
                    try p.append(gpa, rest[i]);
                    i += 1;
                    continue;
                };
                try p.append(gpa, v);
                i += 3;
            } else {
                try p.append(gpa, rest[i]);
                i += 1;
            }
        }
        try out.append(gpa, try p.toOwnedSliceSentinel(gpa, 0));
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
