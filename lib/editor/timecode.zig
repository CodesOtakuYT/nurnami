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
    // Each component bounded (no overflow, however large what's typed).
    const ns: i64 = switch (n) {
        1 => seconds(parts[0]) orelse return null,
        2 => sum(&.{ scaled(whole(parts[0]), 60 * S), seconds(parts[1]) }) orelse return null,
        3 => sum(&.{ scaled(whole(parts[0]), 3600 * S), scaled(whole(parts[1]), 60 * S), seconds(parts[2]) }) orelse return null,
        4 => blk: {
            const f = whole(parts[3]) orelse return null;
            if (fps == 0 or f >= fps) return null;
            break :blk sum(&.{ scaled(whole(parts[0]), 3600 * S), scaled(whole(parts[1]), 60 * S), scaled(whole(parts[2]), S), @divTrunc(f * S, fps) }) orelse return null;
        },
        else => return null,
    };
    if (ns > max_ns) return null;
    if (sign != 0) return std.math.clamp(from + sign * ns, 0, max_ns);
    return ns;
}

/// The longest time that can be typed: a million hours (far past any project,
/// far from overflowing).
pub const max_ns: i64 = 1_000_000 * 3600 * S;

/// Unsigned digits only (no sign: "1:-30" isn't a time), at most 12.
fn whole(t: []const u8) ?i64 {
    if (t.len == 0 or t.len > 12) return null;
    for (t) |ch| if (ch < '0' or ch > '9') return null;
    return std.fmt.parseInt(i64, t, 10) catch null;
}

fn scaled(v: ?i64, k: i64) ?i64 {
    return std.math.mul(i64, v orelse return null, k) catch null;
}

fn sum(xs: []const ?i64) ?i64 {
    var t: i64 = 0;
    for (xs) |x| t = std.math.add(i64, t, x orelse return null) catch return null;
    return t;
}

/// Unsigned decimal seconds ("12", "12.5"), within max_ns.
fn seconds(t: []const u8) ?i64 {
    if (t.len == 0) return null;
    for (t) |ch| if ((ch < '0' or ch > '9') and ch != '.') return null;
    const v = std.fmt.parseFloat(f64, t) catch return null;
    if (!std.math.isFinite(v) or v * S > @as(f64, @floatFromInt(max_ns))) return null;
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
    // Huge or signed components: not times (and no overflow).
    try std.testing.expect(parse("1e12", 30, 0) == null);
    try std.testing.expect(parse("99999999999:00", 30, 0) == null);
    try std.testing.expect(parse("999999999999:00:00", 30, 0) == null);
    try std.testing.expect(parse("1:-30", 30, 0) == null);
    try std.testing.expect(parse("+999999999999999", 30, 0) == null);
}
