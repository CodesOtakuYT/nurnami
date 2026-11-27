//! What plays: spans of source files (or gaps), end to end, on a timeline from 0.
//! The whole file is one span [0, duration) of source 0; a project's track is its
//! clips with gaps between them. Decoders (VideoSource, the runtime's
//! Sound) play spans in order; looping, the timeline continues past the end
//! (pass n covers [n·total, (n+1)·total)), so clocks never jump back.
//!
//! Times: timeline ns (from 0, passes included where noted) and source ns
//! (presentation times in the file).
const EditList = @This();
const std = @import("std");

/// A span's `source` for a gap: nothing plays (transparent video, silence).
pub const gap: u32 = std.math.maxInt(u32);

pub const Span = struct {
    /// Which file (the player's source list), or `gap`.
    source: u32 = 0,
    /// Source ns, [in, out) (for a gap: only its length counts).
    in: i64,
    out: i64,
    /// Where the picture sits in a canvas (VideoSource with a canvas): centre
    /// offset in canvas fractions, scale (1: fitted), opacity.
    x: f32 = 0,
    y: f32 = 0,
    scale: f32 = 1,
    opacity: f32 = 1,

    pub fn isGap(s: Span) bool {
        return s.source == gap;
    }

    pub fn len(s: Span) i64 {
        return s.out - s.in;
    }
};

spans: []Span,
/// Timeline start of each span (within a pass).
starts: []i64,
total: i64,

pub fn init(gpa: std.mem.Allocator, spans: []const Span) !EditList {
    if (spans.len == 0) return error.EmptyEditList;
    const own = try gpa.dupe(Span, spans);
    errdefer gpa.free(own);
    const starts = try gpa.alloc(i64, spans.len);
    errdefer gpa.free(starts);
    var t: i64 = 0;
    for (own, starts) |s, *st| {
        if (s.out <= s.in) return error.EmptySpan;
        st.* = t;
        t += s.len();
    }
    return .{ .spans = own, .starts = starts, .total = t };
}

/// The whole file.
pub fn whole(gpa: std.mem.Allocator, duration: i64) !EditList {
    return init(gpa, &.{.{ .in = 0, .out = @max(1, duration) }});
}

pub fn deinit(e: EditList, gpa: std.mem.Allocator) void {
    gpa.free(e.spans);
    gpa.free(e.starts);
}

pub fn clone(e: EditList, gpa: std.mem.Allocator) !EditList {
    return init(gpa, e.spans);
}

pub fn eql(a: EditList, b: EditList) bool {
    return std.mem.eql(Span, a.spans, b.spans);
}

/// Where timeline time `t` (passes included) plays.
pub const Location = struct {
    span: usize,
    /// Timeline time the pass begins at (n·total).
    pass: i64,
    source: i64,
};

pub fn locate(e: EditList, t: i64) Location {
    const pass = t - @mod(t, e.total);
    const w = t - pass;
    var i = e.spans.len - 1;
    while (i > 0 and e.starts[i] > w) i -= 1;
    return .{ .span = i, .pass = pass, .source = e.spans[i].in + (w - e.starts[i]) };
}

/// Timeline time (passes included) of source time `src` in span `span` of the
/// pass beginning at `pass`.
pub fn timelineOf(e: EditList, pass: i64, span: usize, src: i64) i64 {
    return pass + e.starts[span] + (src - e.spans[span].in);
}

/// The span after `span` (wrapping into the next pass when `looping`); null at the
/// end.
pub fn next(e: EditList, pass: i64, span: usize, looping: bool) ?struct { pass: i64, span: usize } {
    if (span + 1 < e.spans.len) return .{ .pass = pass, .span = span + 1 };
    if (!looping) return null;
    return .{ .pass = pass + e.total, .span = 0 };
}

const testing = std.testing;

test "edit list: timeline ↔ source across spans and passes" {
    const gpa = testing.allocator;
    const e = try init(gpa, &.{ .{ .in = 100, .out = 200 }, .{ .in = 500, .out = 550 } });
    defer e.deinit(gpa);
    try testing.expectEqual(@as(i64, 150), e.total);
    // Timeline 120 is 20 into span 1 (source 520).
    const l = e.locate(120);
    try testing.expectEqual(@as(usize, 1), l.span);
    try testing.expectEqual(@as(i64, 520), l.source);
    try testing.expectEqual(@as(i64, 120), e.timelineOf(l.pass, l.span, l.source));
    // Second pass: 150 + 10 is span 0's source 110.
    const l2 = e.locate(160);
    try testing.expectEqual(@as(usize, 0), l2.span);
    try testing.expectEqual(@as(i64, 150), l2.pass);
    try testing.expectEqual(@as(i64, 110), l2.source);
    // Boundaries belong to the span starting there.
    try testing.expectEqual(@as(usize, 1), e.locate(100).span);
    try testing.expectEqual(@as(i64, 500), e.locate(100).source);
    // Next: span 1 → (looping) the next pass's span 0, else the end.
    try testing.expectEqual(@as(usize, 0), e.next(0, 1, true).?.span);
    try testing.expectEqual(@as(i64, 150), e.next(0, 1, true).?.pass);
    try testing.expect(e.next(0, 1, false) == null);
}

test "edit list: refuses empty lists and spans" {
    try testing.expectError(error.EmptyEditList, init(testing.allocator, &.{}));
    try testing.expectError(error.EmptySpan, init(testing.allocator, &.{.{ .in = 5, .out = 5 }}));
}

test "edit list: sources and gaps" {
    const gpa = testing.allocator;
    const e = try init(gpa, &.{ .{ .source = 1, .in = 0, .out = 100 }, .{ .source = gap, .in = 0, .out = 50 }, .{ .source = 0, .in = 10, .out = 20 } });
    defer e.deinit(gpa);
    try testing.expectEqual(@as(i64, 160), e.total);
    try testing.expect(e.spans[e.locate(120).span].isGap());
    try testing.expectEqual(@as(u32, 0), e.spans[e.locate(155).span].source);
}
