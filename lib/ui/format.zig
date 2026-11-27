//! Text every interface formats the same way: media times, track names, and
//! messages fitted into a fixed buffer (cut with an ellipsis, never dropped).
const std = @import("std");

/// A media time: h:mm:ss (an hour or more) or m:ss; `fine` adds milliseconds
/// (m:ss.mmm). `round`: to the nearest second (a short clock), else truncated.
pub const Clock = struct {
    ns: i64,
    fine: bool = false,
    round: bool = false,
    pub fn format(c: Clock, wr: *std.Io.Writer) std.Io.Writer.Error!void {
        const half: i64 = if (c.round and !c.fine) std.time.ns_per_s / 2 else 0;
        const ns: i64 = @max(0, c.ns + half);
        const ms: u64 = @intCast(@divTrunc(ns, std.time.ns_per_ms));
        const s = ms / 1000;
        if (s >= 3600) try wr.print("{d}:{d:0>2}:{d:0>2}", .{ s / 3600, (s / 60) % 60, s % 60 }) else try wr.print("{d}:{d:0>2}", .{ s / 60, s % 60 });
        if (c.fine) try wr.print(".{d:0>3}", .{ms % 1000});
    }
};

/// "English · Commentary (aac)" from a media track's labels (any value with
/// `language`, `title`, `codec` strings and an `index`).
pub fn TrackName(comptime Track: type) type {
    return struct {
        t: Track,
        pub fn format(n: @This(), wr: *std.Io.Writer) std.Io.Writer.Error!void {
            const t = n.t;
            var any = false;
            if (t.language.len > 0) {
                try wr.print("{s}", .{languageName(t.language)});
                any = true;
            }
            if (t.title.len > 0) {
                try wr.print("{s}{s}", .{ if (any) " · " else "", t.title });
                any = true;
            }
            if (!any) try wr.print("Track {d}", .{t.index});
            try wr.print(" ({s})", .{t.codec});
        }
    };
}

pub fn trackName(t: anytype) TrackName(@TypeOf(t)) {
    return .{ .t = t };
}

/// An ISO 639-2 code's English name (the code itself when unknown).
pub fn languageName(code: []const u8) []const u8 {
    const names = .{
        .{ "eng", "English" }, .{ "fra", "French" },     .{ "fre", "French" },   .{ "deu", "German" },
        .{ "ger", "German" },  .{ "spa", "Spanish" },    .{ "ita", "Italian" },  .{ "jpn", "Japanese" },
        .{ "ara", "Arabic" },  .{ "por", "Portuguese" }, .{ "rus", "Russian" }, .{ "chi", "Chinese" },
        .{ "zho", "Chinese" }, .{ "kor", "Korean" },
    };
    inline for (names) |n| if (std.mem.eql(u8, code, n[0])) return n[1];
    return code;
}

/// `f` formatted into `buf`; what doesn't fit is cut at a character boundary and
/// ends with "…".
pub fn fitted(buf: []u8, comptime f: []const u8, args: anytype) []u8 {
    var wr = std.Io.Writer.fixed(buf);
    wr.print(f, args) catch {
        const ell = "…";
        if (buf.len < ell.len) return buf[0..0];
        var end = @min(wr.end, buf.len - ell.len);
        while (end > 0 and (buf[end] & 0xc0) == 0x80) end -= 1; // not inside a character
        @memcpy(buf[end..][0..ell.len], ell);
        return buf[0 .. end + ell.len];
    };
    return buf[0..wr.end];
}

test "format: clocks" {
    var b: [32]u8 = undefined;
    const s = std.time.ns_per_s;
    try std.testing.expectEqualStrings("1:05", try std.fmt.bufPrint(&b, "{f}", .{Clock{ .ns = 65 * s + s / 2 }}));
    try std.testing.expectEqualStrings("1:06", try std.fmt.bufPrint(&b, "{f}", .{Clock{ .ns = 65 * s + s / 2, .round = true }}));
    try std.testing.expectEqualStrings("1:02:03", try std.fmt.bufPrint(&b, "{f}", .{Clock{ .ns = 3723 * s }}));
    try std.testing.expectEqualStrings("0:01.250", try std.fmt.bufPrint(&b, "{f}", .{Clock{ .ns = 1250 * std.time.ns_per_ms, .fine = true }}));
    try std.testing.expectEqualStrings("0:00", try std.fmt.bufPrint(&b, "{f}", .{Clock{ .ns = -5 }}));
}

test "format: track names" {
    const T = struct { language: []const u8, title: []const u8, codec: []const u8, index: u32 };
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("English · Commentary (aac)", try std.fmt.bufPrint(&b, "{f}", .{trackName(T{ .language = "eng", .title = "Commentary", .codec = "aac", .index = 1 })}));
    try std.testing.expectEqualStrings("Track 3 (opus)", try std.fmt.bufPrint(&b, "{f}", .{trackName(T{ .language = "", .title = "", .codec = "opus", .index = 3 })}));
}

test "format: fitted messages are cut with an ellipsis" {
    var b: [12]u8 = undefined;
    try std.testing.expectEqualStrings("short", fitted(&b, "{s}", .{"short"}));
    try std.testing.expectEqualStrings("Saved a-v…", fitted(&b, "Saved {s}", .{"a-very-long-name.png"}));
    // Never inside a character: "é" is two bytes.
    try std.testing.expectEqualStrings("éééé…", fitted(&b, "{s}", .{"ééééééé"}));
}
