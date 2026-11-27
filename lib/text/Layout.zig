//! Paragraph layout: Unicode line breaking (libunibreak), bidi (SheenBidi), shaping
//! (HarfBuzz) and greedy line filling to a max width.
//!
//! The paragraph is cut into segments at every break opportunity and every bidi
//! level change. Each segment is shaped once in its own direction; lines are filled
//! greedily from segment widths (trailing spaces may overhang); then each line's
//! segments are put into visual order with UAX #9 rule L2.
const Layout = @This();
const std = @import("std");
const c = @import("c");
const Font = @import("Font.zig");

pub const Placed = struct {
    run: Font.Run,
    /// Pen x of the run's origin within the line.
    x: f32,
};

pub const Line = struct {
    runs: []Placed,
    width: f32,
    /// Baseline y from the paragraph top.
    baseline: f32,
};

lines: []Line,
height: f32,

const Segment = struct {
    start: usize,
    end: usize,
    level: i8,
    must_break_after: bool,
    run: Font.Run,
    /// Width excluding trailing whitespace (what must fit on the line).
    fit: f32,
};

pub fn init(gpa: std.mem.Allocator, font: *const Font, text: []const u8, max_width: f32) !Layout {
    // Codepoints with their byte offsets.
    var cps: std.ArrayList(u32) = .empty;
    defer cps.deinit(gpa);
    var offs: std.ArrayList(usize) = .empty;
    defer offs.deinit(gpa);
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (true) {
        const off = it.i;
        const cp = it.nextCodepoint() orelse break;
        try cps.append(gpa, cp);
        try offs.append(gpa, off);
    }
    const n = cps.items.len;

    const levels = try gpa.alloc(i8, n);
    defer gpa.free(levels);
    bidiLevels(cps.items, levels);

    // Break opportunities (per byte; the entry at a character's last byte applies after it).
    const brks = try gpa.alloc(u8, text.len);
    defer gpa.free(brks);
    c.set_linebreaks_utf8(text.ptr, text.len, "en", brks.ptr);

    // Segments: cut after break opportunities and at level changes.
    var segs: std.ArrayList(Segment) = .empty;
    defer {
        for (segs.items) |s| s.run.deinit(gpa);
        segs.deinit(gpa);
    }
    var start: usize = 0;
    for (0..n) |i| {
        const last_byte = (if (i + 1 < n) offs.items[i + 1] else text.len) - 1;
        const b = brks[last_byte];
        const level_change = i + 1 < n and levels[i + 1] != levels[i];
        const cut = b == c.LINEBREAK_MUSTBREAK or b == c.LINEBREAK_ALLOWBREAK or level_change or i + 1 == n;
        if (!cut) continue;
        const end = i + 1;
        const bs = offs.items[start];
        const be = if (end < n) offs.items[end] else text.len;
        const must = b == c.LINEBREAK_MUSTBREAK and end < n;
        // Don't shape the newline itself.
        var shaped_end = be;
        while (shaped_end > bs and (text[shaped_end - 1] == '\n' or text[shaped_end - 1] == '\r')) shaped_end -= 1;
        var trimmed = shaped_end;
        while (trimmed > bs and text[trimmed - 1] == ' ') trimmed -= 1;
        const dir: Font.Direction = if (@mod(levels[start], 2) == 1) .rtl else .ltr;
        const run = try font.shapeDir(gpa, text[bs..shaped_end], dir);
        const fit = if (trimmed == shaped_end) run.advance else blk: {
            const r = try font.shapeDir(gpa, text[bs..trimmed], dir);
            defer r.deinit(gpa);
            break :blk r.advance;
        };
        try segs.append(gpa, .{ .start = start, .end = end, .level = levels[start], .must_break_after = must, .run = run, .fit = fit });
        start = end;
    }

    // Greedy line filling over segments (logical order).
    var lines: std.ArrayList(Line) = .empty;
    errdefer {
        for (lines.items) |l| {
            for (l.runs) |p| p.run.deinit(gpa);
            gpa.free(l.runs);
        }
        lines.deinit(gpa);
    }
    const line_h = font.lineHeight();
    var first: usize = 0;
    while (first < segs.items.len) {
        var last = first;
        var width: f32 = 0;
        while (true) {
            const s = segs.items[last];
            const fits = width + s.fit <= max_width;
            if (!fits and last > first) {
                last -= 1;
                break;
            }
            width += s.run.advance;
            if (s.must_break_after or last + 1 == segs.items.len) break;
            last += 1;
        }
        try lines.append(gpa, try placeLine(gpa, segs.items[first .. last + 1], line_h * @as(f32, @floatFromInt(lines.items.len)) + font.ascent()));
        first = last + 1;
    }

    // Ownership of runs moved into lines.
    for (segs.items) |*s| s.run = .{ .glyphs = &.{}, .advance = 0 };
    // Height before handing the list over (toOwnedSlice empties it).
    const height = line_h * @as(f32, @floatFromInt(lines.items.len));
    return .{ .lines = try lines.toOwnedSlice(gpa), .height = height };
}

pub fn deinit(self: Layout, gpa: std.mem.Allocator) void {
    for (self.lines) |l| {
        for (l.runs) |p| p.run.deinit(gpa);
        gpa.free(l.runs);
    }
    gpa.free(self.lines);
}

/// UAX #9 L2: from the highest level down to the lowest odd level, reverse every
/// maximal sequence of segments at that level or higher. Then lay out left to right.
fn placeLine(gpa: std.mem.Allocator, segs: []Segment, baseline: f32) !Line {
    const order = try gpa.alloc(usize, segs.len);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = i;
    var hi: i8 = 0;
    var lo_odd: i8 = std.math.maxInt(i8);
    for (segs) |s| {
        hi = @max(hi, s.level);
        if (@mod(s.level, 2) == 1) lo_odd = @min(lo_odd, s.level);
    }
    var lvl = hi;
    while (lvl >= lo_odd and lvl > 0) : (lvl -= 1) {
        var i: usize = 0;
        while (i < order.len) {
            if (segs[order[i]].level < lvl) {
                i += 1;
                continue;
            }
            var j = i;
            while (j < order.len and segs[order[j]].level >= lvl) j += 1;
            std.mem.reverse(usize, order[i..j]);
            i = j;
        }
    }
    const runs = try gpa.alloc(Placed, segs.len);
    var x: f32 = 0;
    for (order, runs) |o, *p| {
        p.* = .{ .run = segs[o].run, .x = x };
        x += segs[o].run.advance;
    }
    return .{ .runs = runs, .width = x, .baseline = baseline };
}

/// Bidi embedding levels (UAX #9, SheenBidi) per code point, paragraph by
/// paragraph; each paragraph's direction comes from its first strong character
/// (LTR if none). Bracket pairs (N0) are resolved by the algorithm.
pub fn bidiLevels(cps: []const u32, levels: []i8) void {
    std.debug.assert(levels.len == cps.len);
    const n = cps.len;
    if (n == 0) return;
    const seq: c.SBCodepointSequence = .{ .stringEncoding = c.SBStringEncodingUTF32, .stringBuffer = cps.ptr, .stringLength = n };
    const algo = c.SBAlgorithmCreate(&seq) orelse std.debug.panic("text: SBAlgorithmCreate failed", .{});
    defer c.SBAlgorithmRelease(algo);
    var off: usize = 0;
    while (off < n) {
        const para = c.SBAlgorithmCreateParagraph(algo, off, n - off, c.SBLevelDefaultLTR) orelse
            std.debug.panic("text: SBAlgorithmCreateParagraph failed", .{});
        defer c.SBParagraphRelease(para);
        const len = c.SBParagraphGetLength(para);
        const lv = c.SBParagraphGetLevelsPtr(para);
        for (0..len) |k| levels[off + k] = @intCast(lv[k]);
        off += len;
    }
}

test "bidi levels: bracket pairs resolve per UAX #9 N0" {
    // RTL paragraph "א (b) ב": the pair encloses only L (opposite of the R
    // embedding) and the context before is R, so N0 c.2 makes the brackets R.
    const rtl = [_]u32{ 0x5d0, ' ', '(', 'b', ')', ' ', 0x5d1 };
    var lv: [rtl.len]i8 = undefined;
    bidiLevels(&rtl, &lv);
    try std.testing.expectEqualSlices(i8, &.{ 1, 1, 1, 2, 1, 1, 1 }, &lv);
    // LTR paragraph "a (א) b": pair encloses R, context before is L -> brackets L.
    const ltr = [_]u32{ 'a', ' ', '(', 0x5d0, ')', ' ', 'b' };
    var lv2: [ltr.len]i8 = undefined;
    bidiLevels(&ltr, &lv2);
    try std.testing.expectEqualSlices(i8, &.{ 0, 0, 0, 1, 0, 0, 0 }, &lv2);
    // RTL paragraph "ا(a) b": pair encloses L, context before is R -> brackets R;
    // the trailing " b" stays L at level 2.
    const ar = [_]u32{ 0x627, '(', 'a', ')', ' ', 'b' };
    var lv3: [ar.len]i8 = undefined;
    bidiLevels(&ar, &lv3);
    try std.testing.expectEqualSlices(i8, &.{ 1, 1, 2, 1, 1, 2 }, &lv3);
    // A mismatched "(a]" is not a pair: "(" between R and L takes the embedding (R).
    const mis = [_]u32{ 0x627, '(', 'a', ']' };
    var lv4: [mis.len]i8 = undefined;
    bidiLevels(&mis, &lv4);
    try std.testing.expectEqualSlices(i8, &.{ 1, 1, 2, 1 }, &lv4);
}

test "wraps at spaces and honors newlines" {
    const fonts = @import("test_fonts");
    const gpa = std.testing.allocator;
    var lib = Font.Library.init();
    defer lib.deinit();
    var f = Font.init(&lib, fonts.inter_regular, 16);
    defer f.deinit();
    const l = try Layout.init(gpa, &f, "the quick brown fox jumps over the lazy dog\nnew line", 120);
    defer l.deinit(gpa);
    try std.testing.expect(l.lines.len >= 4);
    for (l.lines) |line| try std.testing.expect(line.width <= 120 + 8); // trailing space may overhang
}

test "rtl runs are reordered visually" {
    const fonts = @import("test_fonts");
    const gpa = std.testing.allocator;
    var lib = Font.Library.init();
    defer lib.deinit();
    var f = Font.init(&lib, fonts.inter_regular, 16);
    defer f.deinit();
    // Hebrew is two segments (break at the space); in an LTR paragraph the RTL pair
    // must appear right-to-left: second word placed before the first.
    const l = try Layout.init(gpa, &f, "ab \u{5d0}\u{5d1} \u{5d2}\u{5d3}", 1000);
    defer l.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), l.lines.len);
    const runs = l.lines[0].runs;
    try std.testing.expectEqual(@as(usize, 3), runs.len);
    // run[0] = "ab ", run[1] = "גד" (logically last), run[2] = "אב "
    try std.testing.expectEqual(@as(usize, 2), runs[1].run.glyphs.len);
    try std.testing.expect(runs[1].x < runs[2].x);
}

test "height covers every line" {
    const gpa = std.testing.allocator;
    var lib = Font.Library.init();
    defer lib.deinit();
    var f = Font.init(&lib, @import("test_fonts").inter_regular, 20);
    defer f.deinit();
    const l = try init(gpa, &f, "a fairly long sentence that must wrap", 120);
    defer l.deinit(gpa);
    try std.testing.expect(l.lines.len > 1);
    try std.testing.expectEqual(f.lineHeight() * @as(f32, @floatFromInt(l.lines.len)), l.height);
}
