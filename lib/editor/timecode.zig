//! Typed times: what someone enters to go somewhere on the timeline.
//!
//!   83.2          seconds
//!   1:23.5        minutes:seconds
//!   1:02:03.5     hours:minutes:seconds
//!   0:01:23:12    hours:minutes:seconds:frames (at the project's rate)
//!
//! Spaces around are ignored; a leading + or - is relative to `from`.
const std = @import("std");

const S = std.time.ns_per_s;

/// The time `text` names, in ns (null: not a time).
pub fn parse(text_in: []const u8, fps: u32, from: i64) ?i64 {
    var text = std.mem.trim(u8, text_in, " \t");
    var sign: i64 = 0;
    if (text.len > 0 and (text[0] == '+' or text[0] == '-')) {
        sign = if (text[0] == '+') 1 else -1;
        text = std.mem.trimStart(u8, text[1..], " ");
    }
    if (text.len == 0) return null;
    var parts: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, ':');
    while (it.next()) |p| {
        if (n == parts.len) return null;
        parts[n] = p;
        n += 1;
    }
    var ns: i64 = 0;
    switch (n) {
        1 => ns = seconds(parts[0]) orelse return null,
        2 => ns = (whole(parts[0]) orelse return null) * 60 * S + (seconds(parts[1]) orelse return null),
        3 => ns = (whole(parts[0]) orelse return null) * 3600 * S + (whole(parts[1]) orelse return null) * 60 * S + (seconds(parts[2]) orelse return null),
        4 => {
            const f = whole(parts[3]) orelse return null;
            if (fps == 0 or f >= fps) return null;
            ns = (whole(parts[0]) orelse return null) * 3600 * S + (whole(parts[1]) orelse return null) * 60 * S + (whole(parts[2]) orelse return null) * S + @divTrunc(f * S, fps);
        },
        else => return null,
    }
    if (sign != 0) return @max(0, from + sign * ns);
    return ns;
}

fn whole(t: []const u8) ?i64 {
    if (t.len == 0) return null;
    return std.fmt.parseInt(i64, t, 10) catch null;
}

fn seconds(t: []const u8) ?i64 {
    if (t.len == 0) return null;
    const v = std.fmt.parseFloat(f64, t) catch return null;
    if (v < 0 or !std.math.isFinite(v)) return null;
    return @intFromFloat(@round(v * S));
}

test "timecodes" {
    try std.testing.expectEqual(@as(?i64, 83_200_000_000), parse("83.2", 30, 0));
    try std.testing.expectEqual(@as(?i64, 83_500_000_000), parse("1:23.5", 30, 0));
    try std.testing.expectEqual(@as(?i64, 3723_500_000_000), parse(" 1:02:03.5 ", 30, 0));
    try std.testing.expectEqual(@as(?i64, 83 * S + 12 * S / 30), parse("0:01:23:12", 30, 0));
    try std.testing.expectEqual(@as(?i64, 15 * S), parse("+5", 30, 10 * S));
    try std.testing.expectEqual(@as(?i64, 0), parse("-30", 30, 10 * S));
    try std.testing.expect(parse("0:00:01:30", 30, 0) == null); // frame 30 of 30
    try std.testing.expect(parse("abc", 30, 0) == null);
    try std.testing.expect(parse("", 30, 0) == null);
    try std.testing.expect(parse("1::2", 30, 0) == null);
}
