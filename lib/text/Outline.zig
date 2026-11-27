//! Glyphs as outlines (vectors, not pixels): the font's own contours — lines and
//! cubics (quadratic TrueType curves raised to cubics) —, placed in pixels at the
//! font's size, y down, ready for a path renderer (lib/vector's `Scene.path` takes
//! these commands). Unhinted: the shape the designer drew, sharp at any scale.
const Outline = @This();
const std = @import("std");
const c = @import("c");
const Font = @import("Font.zig");
const Layout = @import("Layout.zig");

/// Path commands (lib/vector's codes): a move takes 1 point, a line 1, a cubic 3
/// (two controls, the end), a close none (back to the contour's start).
pub const Cmd = enum(u8) { close = 0, move = 1, line = 2, cubic = 3 };

gpa: std.mem.Allocator,
cmds: std.ArrayList(u8) = .empty,
pts: std.ArrayList([2]f32) = .empty,

pub fn init(gpa: std.mem.Allocator) Outline {
    return .{ .gpa = gpa };
}

pub fn deinit(o: *Outline) void {
    o.cmds.deinit(o.gpa);
    o.pts.deinit(o.gpa);
}

/// Glyph `id` of `font` with its pen (baseline origin) at (x, y) pixels.
pub fn glyph(o: *Outline, font: *const Font, id: u32, x: f32, y: f32) !void {
    if (c.FT_Load_Glyph(font.face, id, c.FT_LOAD_NO_BITMAP | c.FT_LOAD_NO_HINTING) != 0) return error.NoGlyph;
    const slot = font.face.*.glyph;
    if (slot.*.format != c.FT_GLYPH_FORMAT_OUTLINE) return; // (a bitmap-only glyph: nothing to trace)
    var w: Walk = .{ .o = o, .x = x, .y = y };
    const funcs: c.FT_Outline_Funcs = .{ .move_to = Walk.moveTo, .line_to = Walk.lineTo, .conic_to = Walk.conicTo, .cubic_to = Walk.cubicTo, .shift = 0, .delta = 0 };
    if (c.FT_Outline_Decompose(&slot.*.outline, &funcs, &w) != 0) return w.failed orelse error.BadOutline;
    if (w.failed) |e| return e;
    if (w.open) try o.cmds.append(o.gpa, @intFromEnum(Cmd.close));
}

/// Every glyph of a laid-out paragraph whose top-left is at (x, y); each line
/// offset by `line_x[i]` (its alignment).
pub fn layout(o: *Outline, font: *const Font, l: Layout, x: f32, y: f32, line_x: []const f32) !void {
    for (l.lines, line_x) |line, lx| for (line.runs) |p| for (p.run.glyphs) |g| {
        try o.glyph(font, g.id, x + lx + p.x + g.x, y + line.baseline + g.y);
    };
}

const Walk = struct {
    o: *Outline,
    x: f32,
    y: f32,
    last: [2]f32 = .{ 0, 0 },
    open: bool = false,
    failed: ?anyerror = null,

    fn at(w: *const Walk, v: [*c]const c.FT_Vector) [2]f32 {
        // 26.6 fixed point, y up → pixels, y down.
        return .{ w.x + @as(f32, @floatFromInt(v.*.x)) / 64, w.y - @as(f32, @floatFromInt(v.*.y)) / 64 };
    }

    fn push(w: *Walk, cmd: Cmd, pts: []const [2]f32) c_int {
        w.o.cmds.append(w.o.gpa, @intFromEnum(cmd)) catch |e| {
            w.failed = e;
            return 1;
        };
        w.o.pts.appendSlice(w.o.gpa, pts) catch |e| {
            w.failed = e;
            return 1;
        };
        w.last = pts[pts.len - 1];
        return 0;
    }

    fn self(user: ?*anyopaque) *Walk {
        return @ptrCast(@alignCast(user));
    }

    fn moveTo(to: [*c]const c.FT_Vector, user: ?*anyopaque) callconv(.c) c_int {
        const w = self(user);
        if (w.open) w.o.cmds.append(w.o.gpa, @intFromEnum(Cmd.close)) catch |e| {
            w.failed = e;
            return 1;
        };
        w.open = true;
        return w.push(.move, &.{w.at(to)});
    }

    fn lineTo(to: [*c]const c.FT_Vector, user: ?*anyopaque) callconv(.c) c_int {
        const w = self(user);
        return w.push(.line, &.{w.at(to)});
    }

    fn conicTo(ctl: [*c]const c.FT_Vector, to: [*c]const c.FT_Vector, user: ?*anyopaque) callconv(.c) c_int {
        const w = self(user);
        // A quadratic as the cubic it is: controls 2/3 of the way to its one.
        const p0 = w.last;
        const q = w.at(ctl);
        const p3 = w.at(to);
        const c1: [2]f32 = .{ p0[0] + (q[0] - p0[0]) * 2 / 3, p0[1] + (q[1] - p0[1]) * 2 / 3 };
        const c2: [2]f32 = .{ p3[0] + (q[0] - p3[0]) * 2 / 3, p3[1] + (q[1] - p3[1]) * 2 / 3 };
        return w.push(.cubic, &.{ c1, c2, p3 });
    }

    fn cubicTo(c1: [*c]const c.FT_Vector, c2: [*c]const c.FT_Vector, to: [*c]const c.FT_Vector, user: ?*anyopaque) callconv(.c) c_int {
        const w = self(user);
        return w.push(.cubic, &.{ w.at(c1), w.at(c2), w.at(to) });
    }
};

test "outline: a glyph's contours, closed, where its pen is" {
    const gpa = std.testing.allocator;
    var lib = Font.Library.init();
    defer lib.deinit();
    var f = Font.init(&lib, @import("test_fonts").inter_regular, 64);
    defer f.deinit();
    const run = try f.shape(gpa, "O");
    defer run.deinit(gpa);
    var o = Outline.init(gpa);
    defer o.deinit();
    try o.glyph(&f, run.glyphs[0].id, 100, 200);
    // An O: two contours (outside and the hole), each moved to and closed.
    var moves: usize = 0;
    var closes: usize = 0;
    for (o.cmds.items) |k| {
        if (k == @intFromEnum(Cmd.move)) moves += 1;
        if (k == @intFromEnum(Cmd.close)) closes += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), moves);
    try std.testing.expectEqual(moves, closes);
    // Above the baseline (y down: smaller), right of the pen, about the em's height.
    var lo: [2]f32 = .{ 1e9, 1e9 };
    var hi: [2]f32 = .{ -1e9, -1e9 };
    for (o.pts.items) |p| {
        lo = .{ @min(lo[0], p[0]), @min(lo[1], p[1]) };
        hi = .{ @max(hi[0], p[0]), @max(hi[1], p[1]) };
    }
    try std.testing.expect(lo[0] >= 100 and hi[0] < 100 + 64);
    try std.testing.expect(hi[1] <= 201 and lo[1] > 200 - 64);
}
