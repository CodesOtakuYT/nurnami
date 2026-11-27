//! Tool-side image helpers (not a runtime layer): RGBA8 buffers, PAM goldens, PNG export, diffing.
//! (Diffing moves to a GPU compute pass later; file I/O stays here.)
const std = @import("std");

pub const Rgba8 = struct {
    width: u32,
    height: u32,
    data: []u8,

    pub fn alloc(gpa: std.mem.Allocator, width: u32, height: u32) !Rgba8 {
        return .{ .width = width, .height = height, .data = try gpa.alloc(u8, @as(usize, width) * height * 4) };
    }

    pub fn free(self: Rgba8, gpa: std.mem.Allocator) void {
        gpa.free(self.data);
    }

    pub fn at(self: Rgba8, x: u32, y: u32) *[4]u8 {
        return self.data[(@as(usize, y) * self.width + x) * 4 ..][0..4];
    }
};

/// PAM header + raw RGBA rows. Viewable by most image tools, trivially diffable.
pub fn encodePam(gpa: std.mem.Allocator, img: Rgba8) ![]u8 {
    const header = try std.fmt.allocPrint(gpa, "P7\nWIDTH {d}\nHEIGHT {d}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n", .{ img.width, img.height });
    defer gpa.free(header);
    const out = try gpa.alloc(u8, header.len + img.data.len);
    @memcpy(out[0..header.len], header);
    @memcpy(out[header.len..], img.data);
    return out;
}

pub fn decodePam(gpa: std.mem.Allocator, bytes: []const u8) !Rgba8 {
    const end = std.mem.indexOf(u8, bytes, "ENDHDR\n") orelse return error.BadPam;
    var w: ?u32 = null;
    var h: ?u32 = null;
    var lines = std.mem.tokenizeScalar(u8, bytes[0..end], '\n');
    if (!std.mem.eql(u8, lines.next() orelse "", "P7")) return error.BadPam;
    while (lines.next()) |line| {
        var kv = std.mem.tokenizeScalar(u8, line, ' ');
        const k = kv.next() orelse continue;
        const v = kv.next() orelse continue;
        if (std.mem.eql(u8, k, "WIDTH")) w = try std.fmt.parseInt(u32, v, 10);
        if (std.mem.eql(u8, k, "HEIGHT")) h = try std.fmt.parseInt(u32, v, 10);
        if (std.mem.eql(u8, k, "DEPTH") and !std.mem.eql(u8, v, "4")) return error.BadPam;
    }
    const img = try Rgba8.alloc(gpa, w orelse return error.BadPam, h orelse return error.BadPam);
    const body = bytes[end + 7 ..];
    if (body.len != img.data.len) {
        img.free(gpa);
        return error.BadPam;
    }
    @memcpy(img.data, body);
    return img;
}

pub const Diff = struct {
    /// Pixels where any channel differs by more than `tolerance`.
    bad_pixels: usize,
    max_delta: u8,
    size_mismatch: bool,

    pub fn ok(self: Diff) bool {
        return !self.size_mismatch and self.bad_pixels == 0;
    }
};

/// How far two pixels are apart: the largest channel difference.
pub fn delta(a: [4]u8, b: [4]u8) u8 {
    var d: u8 = 0;
    for (a, b) |x, y| d = @max(d, @max(x, y) - @min(x, y));
    return d;
}

pub fn diff(a: Rgba8, b: Rgba8, tolerance: u8) Diff {
    if (a.width != b.width or a.height != b.height) return .{ .bad_pixels = 0, .max_delta = 0, .size_mismatch = true };
    var d: Diff = .{ .bad_pixels = 0, .max_delta = 0, .size_mismatch = false };
    var i: usize = 0;
    while (i < a.data.len) : (i += 4) {
        const px_max = delta(a.data[i..][0..4].*, b.data[i..][0..4].*);
        d.max_delta = @max(d.max_delta, px_max);
        if (px_max > tolerance) d.bad_pixels += 1;
    }
    return d;
}

test "pam roundtrip and diff" {
    const gpa = std.testing.allocator;
    const img = try Rgba8.alloc(gpa, 3, 2);
    defer img.free(gpa);
    for (img.data, 0..) |*p, i| p.* = @intCast(i);
    const enc = try encodePam(gpa, img);
    defer gpa.free(enc);
    const dec = try decodePam(gpa, enc);
    defer dec.free(gpa);
    try std.testing.expect(diff(img, dec, 0).ok());
    dec.at(1, 1)[2] +%= 5;
    const d = diff(img, dec, 2);
    try std.testing.expectEqual(@as(usize, 1), d.bad_pixels);
    try std.testing.expectEqual(@as(u8, 5), d.max_delta);
}
