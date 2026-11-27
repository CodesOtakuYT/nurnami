//! L0 — geometry and the small numeric helpers everything else uses: one Rect,
//! one Edges, alignment in free space, interpolation and easing. No dependencies;
//! units are whatever the caller works in (logical units, pixels).
const std = @import("std");

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub const everywhere: Rect = .{ .x = -1e9, .y = -1e9, .w = 2e9, .h = 2e9 };

    pub fn contains(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
    pub fn isEmpty(r: Rect) bool {
        return r.w <= 0 or r.h <= 0;
    }
    /// The overlap (empty, positioned at the clamped corner, when they don't meet).
    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }
    /// Smaller by `e` on each side (never negative).
    pub fn inset(r: Rect, e: Edges) Rect {
        return .{ .x = r.x + e.left, .y = r.y + e.top, .w = @max(0, r.w - e.horizontal()), .h = @max(0, r.h - e.vertical()) };
    }
    /// Larger by `e` on each side.
    pub fn outset(r: Rect, e: Edges) Rect {
        return .{ .x = r.x - e.left, .y = r.y - e.top, .w = r.w + e.horizontal(), .h = r.h + e.vertical() };
    }
    pub fn translate(r: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = r.x + dx, .y = r.y + dy, .w = r.w, .h = r.h };
    }
    pub fn scale(r: Rect, k: f32) Rect {
        return .{ .x = r.x * k, .y = r.y * k, .w = r.w * k, .h = r.h * k };
    }
    /// The shorter side's half: the largest corner radius that fits.
    pub fn maxRadius(r: Rect) f32 {
        return @min(r.w, r.h) / 2;
    }
    pub fn array(r: Rect) [4]f32 {
        return .{ r.x, r.y, r.w, r.h };
    }
};

pub const Edges = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,

    pub fn all(v: f32) Edges {
        return .{ .left = v, .top = v, .right = v, .bottom = v };
    }
    pub fn xy(x: f32, y: f32) Edges {
        return .{ .left = x, .top = y, .right = x, .bottom = y };
    }
    pub fn horizontal(e: Edges) f32 {
        return e.left + e.right;
    }
    pub fn vertical(e: Edges) f32 {
        return e.top + e.bottom;
    }
};

pub const Align = enum { start, center, end };

/// Where something of free space `free` (container − item) starts for `a`.
pub fn alignOffset(a: Align, free: f32) f32 {
    return switch (a) {
        .start => 0,
        .center => free / 2,
        .end => free,
    };
}

pub fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

/// Componentwise lerp (colors, points).
pub fn lerpN(comptime n: usize, a: [n]f32, b: [n]f32, t: f32) [n]f32 {
    var r: [n]f32 = undefined;
    for (&r, a, b) |*o, x, y| o.* = lerp(x, y, t);
    return r;
}

/// Where `v` sits between `a` and `b` (0..1, unclamped).
pub fn invLerp(a: f32, b: f32, v: f32) f32 {
    return if (b == a) 0 else (v - a) / (b - a);
}

pub fn clamp01(v: f32) f32 {
    return std.math.clamp(v, 0, 1);
}

/// Hermite smoothstep (GLSL's), 0 below `e0`, 1 above `e1`.
pub fn smoothstep(e0: f32, e1: f32, x: f32) f32 {
    const t = clamp01((x - e0) / (e1 - e0));
    return t * t * (3 - 2 * t);
}

pub const Easing = enum {
    linear,
    /// Fast start, gentle stop (UI motion).
    out_cubic,
    in_out_cubic,

    pub fn apply(e: Easing, t: f32) f32 {
        const x = clamp01(t);
        return switch (e) {
            .linear => x,
            .out_cubic => 1 - std.math.pow(f32, 1 - x, 3),
            .in_out_cubic => if (x < 0.5) 4 * x * x * x else 1 - std.math.pow(f32, -2 * x + 2, 3) / 2,
        };
    }
};

test "rect: intersect, inset/outset round trip, contains" {
    const a: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const b: Rect = .{ .x = 5, .y = -5, .w = 10, .h = 10 };
    try std.testing.expectEqual(Rect{ .x = 5, .y = 0, .w = 5, .h = 5 }, a.intersect(b));
    try std.testing.expect(a.intersect(.{ .x = 20, .y = 20, .w = 1, .h = 1 }).isEmpty());
    const e = Edges.xy(2, 3);
    try std.testing.expectEqual(a, a.inset(e).outset(e));
    try std.testing.expect(a.contains(0, 0) and !a.contains(10, 5));
}

test "easing and interpolation" {
    try std.testing.expectEqual(@as(f32, 0), Easing.out_cubic.apply(0));
    try std.testing.expectEqual(@as(f32, 1), Easing.out_cubic.apply(1));
    try std.testing.expectEqual(@as(f32, 0.875), Easing.out_cubic.apply(0.5));
    try std.testing.expectEqual(@as(f32, 0.5), smoothstep(0, 2, 1));
    try std.testing.expectEqual(@as(f32, 0.25), invLerp(10, 50, 20));
    try std.testing.expectEqual([2]f32{ 1, 5 }, lerpN(2, .{ 0, 0 }, .{ 2, 10 }, 0.5));
    try std.testing.expectEqual(@as(f32, 5), alignOffset(.center, 10));
}

/// A 2D affine map: (x, y) → (a·x + c·y + e, b·x + d·y + f). Compose with
/// `mul` (m.mul(n): n first, then m), undo with `invert`.
pub const Affine = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    pub const identity: Affine = .{};

    pub fn translate(x: f32, y: f32) Affine {
        return .{ .e = x, .f = y };
    }

    pub fn scale(sx: f32, sy: f32) Affine {
        return .{ .a = sx, .d = sy };
    }

    /// Clockwise in y-down coordinates (screen: x right, y down).
    pub fn rotate(rad: f32) Affine {
        const co = @cos(rad);
        const si = @sin(rad);
        return .{ .a = co, .b = si, .c = -si, .d = co };
    }

    /// `n` first, then `m`.
    pub fn mul(m: Affine, n: Affine) Affine {
        return .{
            .a = m.a * n.a + m.c * n.b,
            .b = m.b * n.a + m.d * n.b,
            .c = m.a * n.c + m.c * n.d,
            .d = m.b * n.c + m.d * n.d,
            .e = m.a * n.e + m.c * n.f + m.e,
            .f = m.b * n.e + m.d * n.f + m.f,
        };
    }

    pub fn invert(m: Affine) Affine {
        const det = m.a * m.d - m.b * m.c;
        const k = if (det != 0) 1 / det else 0;
        return .{
            .a = m.d * k,
            .b = -m.b * k,
            .c = -m.c * k,
            .d = m.a * k,
            .e = (m.c * m.f - m.d * m.e) * k,
            .f = (m.b * m.e - m.a * m.f) * k,
        };
    }

    pub fn apply(m: Affine, p: [2]f32) [2]f32 {
        return .{ m.a * p[0] + m.c * p[1] + m.e, m.b * p[0] + m.d * p[1] + m.f };
    }

    /// How much it scales lengths (the square root of its area scale).
    pub fn linearScale(m: Affine) f32 {
        return @sqrt(@abs(m.a * m.d - m.b * m.c));
    }

    /// As six floats (a, b, c, d, e, f): a shader's mat2x3 by columns.
    pub fn array(m: Affine) [6]f32 {
        return .{ m.a, m.b, m.c, m.d, m.e, m.f };
    }
};

test "affine: compose, invert, apply" {
    const m = Affine.translate(10, 5).mul(Affine.rotate(std.math.pi / 2.0)).mul(Affine.scale(2, 2));
    // (1, 0): scaled to (2, 0), rotated clockwise (y down) to (0, 2), moved.
    const p = m.apply(.{ 1, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, 10), p[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 7), p[1], 1e-5);
    const back = m.invert().apply(p);
    try std.testing.expectApproxEqAbs(@as(f32, 1), back[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), back[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2), m.linearScale(), 1e-5);
}
