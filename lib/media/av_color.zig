//! FFmpeg colour tags → our colour model: the one place "unspecified" (and any tag
//! we don't model) gets its default. Decoding (Y'CbCr → RGB) and encoding (RGB →
//! Y'CbCr, smart-render segments) both use it, so a stream converted one way and
//! back uses the same matrix.
//!
//! Default for untagged video: the height convention players use (above 576 lines
//! HD: BT.709; SD: BT.601, 625-line primaries).
const std = @import("std");
const c = @import("c");
const gpu = @import("gpu");

fn hd(height: c_int) bool {
    return height > 576;
}

/// The Y'CbCr matrix of a stream/frame tagged `space`, `height` lines tall.
pub fn matrix(space: c.enum_AVColorSpace, height: c_int) gpu.color.Matrix {
    return switch (space) {
        c.AVCOL_SPC_BT709 => .bt709,
        c.AVCOL_SPC_BT2020_NCL, c.AVCOL_SPC_BT2020_CL => .bt2020,
        c.AVCOL_SPC_SMPTE170M, c.AVCOL_SPC_BT470BG => .bt601,
        else => if (hd(height)) .bt709 else .bt601,
    };
}

pub fn primaries(pri: c.enum_AVColorPrimaries, height: c_int) gpu.color.Primaries {
    return switch (pri) {
        c.AVCOL_PRI_BT709 => .bt709,
        c.AVCOL_PRI_BT2020 => .bt2020,
        c.AVCOL_PRI_BT470BG => .bt601_625,
        c.AVCOL_PRI_SMPTE170M, c.AVCOL_PRI_SMPTE240M => .bt601_525,
        c.AVCOL_PRI_SMPTE432 => .display_p3,
        else => if (hd(height)) .bt709 else .bt601_625,
    };
}

/// Every SDR transfer is one curve in our model (see gpu.color).
pub fn transfer(trc: c.enum_AVColorTransferCharacteristic) gpu.color.Transfer {
    return switch (trc) {
        c.AVCOL_TRC_SMPTE2084 => .pq,
        c.AVCOL_TRC_ARIB_STD_B67 => .hlg,
        c.AVCOL_TRC_LINEAR => .linear,
        else => .gamma22,
    };
}

pub fn range(r: c.enum_AVColorRange) gpu.color.Range {
    return if (r == c.AVCOL_RANGE_JPEG) .full else .limited;
}

test "untagged SD and HD follow the height convention" {
    try std.testing.expectEqual(gpu.color.Matrix.bt601, matrix(c.AVCOL_SPC_UNSPECIFIED, 480));
    try std.testing.expectEqual(gpu.color.Matrix.bt709, matrix(c.AVCOL_SPC_UNSPECIFIED, 720));
    try std.testing.expectEqual(gpu.color.Primaries.bt601_625, primaries(c.AVCOL_PRI_UNSPECIFIED, 576));
    try std.testing.expectEqual(gpu.color.Primaries.bt709, primaries(c.AVCOL_PRI_UNSPECIFIED, 1080));
}
