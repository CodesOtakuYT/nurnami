//! The color model. One rule everywhere: what we render is **linear light**, in the
//! surface's primaries, normalized to the surface's luminance range
//! (0 = `min`, 1 = `max` cd/m²). The compositor is told exactly that (primaries by
//! chromaticity, transfer ext_linear, luminances) and maps it to each output.
//!
//!   * UI (views, text, solids, clear colors): sRGB primaries, SDR luminances. Colors
//!     are given sRGB-encoded (what designers write) and linearized at the boundary
//!     (`srgbToLinear`), so blending happens in linear light.
//!   * Video: the stream's own primaries; the mixer applies the source transfer
//!     function (SDR / PQ / HLG) per texel, so frame blending is linear too.
//!
//! SDR signals (sRGB UI colors and BT.709/601/2020 SDR video alike) are decoded with
//! a pure 2.2 power: that is how the desktop compositor (KWin: tf gamma22) displays
//! every untagged/sRGB surface, so our content matches every other app exactly.
//! (BT.1886's 2.4 is the broadcast dim-surround EOTF; on a desktop it reads as too
//! dark/contrasty next to everything else.) HDR keeps absolute luminance (PQ: up to 10000 cd/m², reference white
//!     203) for the compositor to tone-map.
//!
//! Shader side: `shaders/color.glsl` (Transfer ids match).
const std = @import("std");

pub const Primaries = enum {
    bt709,
    bt601_625,
    bt601_525,
    bt2020,
    display_p3,

    /// Relative luminance weights of linear R, G, B (the Y row of RGB→XYZ).
    pub fn luma(p: Primaries) [3]f32 {
        const c = p.xy();
        // XYZ of each primary at Y = 1, scaled so that R+G+B = white (Y = 1).
        var m: [3][3]f64 = undefined;
        for (0..3) |i| m[i] = .{ c[i][0] / c[i][1], 1, (1 - c[i][0] - c[i][1]) / c[i][1] };
        const w = [3]f64{ c[3][0] / c[3][1], 1, (1 - c[3][0] - c[3][1]) / c[3][1] };
        // Solve S·M = W for the primaries' scales S (Cramer's rule on the 3×3).
        const det = struct {
            fn f(a: [3][3]f64) f64 {
                return a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1]) - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0]) + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0]);
            }
        }.f;
        // rows of M are primaries; S·M = W  ⇔  Mᵀ·S = W
        var mt: [3][3]f64 = undefined;
        for (0..3) |i| for (0..3) |j| {
            mt[i][j] = m[j][i];
        };
        const d = det(mt);
        var out: [3]f32 = undefined;
        for (0..3) |k| {
            var a = mt;
            for (0..3) |i| a[i][k] = w[i];
            out[k] = @floatCast(det(a) / d); // Y of primary k = S_k · 1
        }
        return out;
    }

    /// CIE 1931 xy of red, green, blue, white.
    pub fn xy(p: Primaries) [4][2]f64 {
        const d65 = [2]f64{ 0.3127, 0.3290 };
        return switch (p) {
            .bt709 => .{ .{ 0.640, 0.330 }, .{ 0.300, 0.600 }, .{ 0.150, 0.060 }, d65 },
            .bt601_625 => .{ .{ 0.640, 0.330 }, .{ 0.290, 0.600 }, .{ 0.150, 0.060 }, d65 },
            .bt601_525 => .{ .{ 0.630, 0.340 }, .{ 0.310, 0.595 }, .{ 0.155, 0.070 }, d65 },
            .bt2020 => .{ .{ 0.708, 0.292 }, .{ 0.170, 0.797 }, .{ 0.131, 0.046 }, d65 },
            .display_p3 => .{ .{ 0.680, 0.320 }, .{ 0.265, 0.690 }, .{ 0.150, 0.060 }, d65 },
        };
    }
};

/// Y'CbCr matrix (BT.601 / BT.709 / BT.2020 non-constant luminance).
pub const Matrix = enum {
    bt601,
    bt709,
    bt2020,

    /// Luma weights of R and B (G = 1 − Kr − Kb).
    pub fn coefficients(m: Matrix) struct { kr: f32, kb: f32 } {
        return switch (m) {
            .bt601 => .{ .kr = 0.299, .kb = 0.114 },
            .bt709 => .{ .kr = 0.2126, .kb = 0.0722 },
            .bt2020 => .{ .kr = 0.2627, .kb = 0.0593 },
        };
    }
};

pub const Range = enum { limited, full };

/// A Y'CbCr encoding: matrix, range, bits per sample (8 → NV12, 10 → P010).
pub const Yuv = struct {
    matrix: Matrix = .bt709,
    range: Range = .limited,
    depth: u8 = 8,
};

/// Encoding of the samples (ids shared with color.glsl).
pub const Transfer = enum(u32) {
    linear = 0,
    /// Every SDR signal: sRGB UI colors and SDR video (see above).
    gamma22 = 1,
    pq = 3,
    hlg = 4,
};

/// cd/m².
pub const Luminance = struct {
    min: f32,
    max: f32,
    reference: f32,

    /// sRGB / SDR (the protocol's defaults).
    pub const sdr: Luminance = .{ .min = 0.2, .max = 80, .reference = 80 };
    pub const pq: Luminance = .{ .min = 0.005, .max = 10000, .reference = 203 };
    /// HLG with the BT.2100 nominal 1000 cd/m² display.
    pub const hlg: Luminance = .{ .min = 0.005, .max = 1000, .reference = 203 };
};

/// HDR10 static metadata, when the stream carries it.
pub const Mastering = struct {
    /// Mastering display primaries (r, g, b, white xy) and luminance range.
    primaries: [4][2]f64,
    min: f32,
    max: f32,
};

pub const Space = struct {
    primaries: Primaries = .bt709,
    /// How the *source samples* are encoded (what is rendered is always linear).
    transfer: Transfer = .gamma22,
    mastering: ?Mastering = null,
    /// Content light levels (cd/m²), 0 = unknown.
    max_cll: u32 = 0,
    max_fall: u32 = 0,

    /// The UI space: sRGB.
    pub const srgb: Space = .{};

    /// Luminance range linear output is normalized to.
    pub fn luminance(s: Space) Luminance {
        return switch (s.transfer) {
            .pq => Luminance.pq,
            .hlg => Luminance.hlg,
            .linear, .gamma22 => Luminance.sdr,
        };
    }

    pub fn eql(a: Space, b: Space) bool {
        return std.meta.eql(a, b);
    }
};

/// SDR-encoded component → linear (pure 2.2, as the compositor displays sRGB).
pub fn srgbDecode(v: f32) f32 {
    return std.math.pow(f32, @max(v, 0), 2.2);
}

pub fn srgbEncode(v: f32) f32 {
    return std.math.pow(f32, std.math.clamp(v, 0, 1), 1.0 / 2.2);
}

/// A premultiplied, sRGB-encoded RGBA color (API colors) → premultiplied linear.
/// Straight alpha → premultiplied (any encoding).
pub fn premultiply(c: [4]f32) [4]f32 {
    return .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
}

pub fn srgbToLinear(c: [4]f32) [4]f32 {
    const a = c[3];
    if (a <= 0) return .{ 0, 0, 0, 0 };
    var out: [4]f32 = undefined;
    for (0..3) |i| out[i] = srgbDecode(c[i] / a) * a;
    out[3] = a;
    return out;
}

test "luma weights: BT.709 and BT.2020" {
    const a = Primaries.bt709.luma();
    try std.testing.expectApproxEqAbs(@as(f32, 0.2126), a[0], 2e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7152), a[1], 2e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0722), a[2], 2e-4);
    const b = Primaries.bt2020.luma();
    try std.testing.expectApproxEqAbs(@as(f32, 0.2627), b[0], 2e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6780), b[1], 2e-4);
}

test "srgb round trip and premultiplied conversion" {
    for ([_]f32{ 0, 0.01, 0.2, 0.5, 0.9, 1 }) |v| try std.testing.expectApproxEqAbs(v, srgbEncode(srgbDecode(v)), 1e-5);
    const l = srgbToLinear(.{ 0.5, 0.5, 0.5, 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.2176), l[0], 1e-3);
    const half = srgbToLinear(.{ 0.25, 0, 0, 0.5 }); // 50% of sRGB 0.5 red
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * 0.2176), half[0], 1e-3);
}
