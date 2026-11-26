//! L0 — formats: the one table that ties format systems together.
//!
//! Each row names one memory layout in every system that has it: Vulkan, DRM fourcc
//! (= Wayland dmabuf/shm formats; libdrm's drm_fourcc.h, pinned), PipeWire SPA and
//! FFmpeg. No layer converts between format enums itself; it looks the row up here.
//! Values come from the defining headers (translated, nothing linked), so a typo can
//! only be a wrong row, never a wrong number.
//!
//! Existing databases and what they cover: drm_fourcc.h (fourccs, the authority);
//! Khronos Vulkan-Utility-Libraries vk_format_utils.h (per-VkFormat properties:
//! element size, planes, sRGB); FFmpeg av_vkfmt_from_pixfmt / pixdesc; SPA enums.
//! None maps *across* systems (Mesa's u_format.csv does, internally) — that mapping
//! is this table.
const std = @import("std");
const vk = @import("vulkan");
pub const c = @import("c");

pub const Pixel = struct {
    name: []const u8,
    vk: vk.Format,
    /// DRM fourcc (also the Wayland format code).
    drm: u32,
    /// Same layout in PipeWire / FFmpeg, where one exists.
    spa: ?u32 = null,
    av: ?i32 = null,
    /// Bytes per texel.
    bytes: u8,
    /// Has a meaningful alpha channel (X* variants: same memory, alpha ignored).
    alpha: bool = true,
};

/// Little-endian packed layouts (DRM names list components from the MSB).
pub const pixels = [_]Pixel{
    .{ .name = "ABGR8888", .vk = .r8g8b8a8_unorm, .drm = c.DRM_FORMAT_ABGR8888, .spa = c.SPA_VIDEO_FORMAT_RGBA, .av = c.AV_PIX_FMT_RGBA, .bytes = 4 },
    .{ .name = "ARGB8888", .vk = .b8g8r8a8_unorm, .drm = c.DRM_FORMAT_ARGB8888, .spa = c.SPA_VIDEO_FORMAT_BGRA, .av = c.AV_PIX_FMT_BGRA, .bytes = 4 },
    .{ .name = "XBGR8888", .vk = .r8g8b8a8_unorm, .drm = c.DRM_FORMAT_XBGR8888, .spa = c.SPA_VIDEO_FORMAT_RGBx, .av = c.AV_PIX_FMT_RGB0, .bytes = 4, .alpha = false },
    .{ .name = "XRGB8888", .vk = .b8g8r8a8_unorm, .drm = c.DRM_FORMAT_XRGB8888, .spa = c.SPA_VIDEO_FORMAT_BGRx, .av = c.AV_PIX_FMT_BGR0, .bytes = 4, .alpha = false },
    .{ .name = "ABGR2101010", .vk = .a2b10g10r10_unorm_pack32, .drm = c.DRM_FORMAT_ABGR2101010, .spa = c.SPA_VIDEO_FORMAT_ABGR_210LE, .bytes = 4 },
    .{ .name = "ARGB2101010", .vk = .a2r10g10b10_unorm_pack32, .drm = c.DRM_FORMAT_ARGB2101010, .spa = c.SPA_VIDEO_FORMAT_ARGB_210LE, .bytes = 4 },
    .{ .name = "ABGR16161616", .vk = .r16g16b16a16_unorm, .drm = c.DRM_FORMAT_ABGR16161616, .av = c.AV_PIX_FMT_RGBA64LE, .bytes = 8 },
    .{ .name = "ABGR16161616F", .vk = .r16g16b16a16_sfloat, .drm = c.DRM_FORMAT_ABGR16161616F, .av = c.AV_PIX_FMT_RGBAF16LE, .bytes = 8 },
    .{ .name = "R8", .vk = .r8_unorm, .drm = c.DRM_FORMAT_R8, .spa = c.SPA_VIDEO_FORMAT_GRAY8, .av = c.AV_PIX_FMT_GRAY8, .bytes = 1 },
};

/// The row for a Vulkan format (its alpha variant where X/A share the format).
pub fn byVk(f: vk.Format) *const Pixel {
    for (&pixels) |*p| if (p.vk == f and p.alpha) return p;
    std.debug.panic("formats: {t} is not in the table", .{f});
}

pub fn bySpa(v: u32) ?*const Pixel {
    for (&pixels) |*p| if (p.spa != null and p.spa.? == v) return p;
    return null;
}

pub fn byDrm(fourcc: u32) ?*const Pixel {
    for (&pixels) |*p| if (p.drm == fourcc) return p;
    return null;
}

pub const Sample = struct {
    name: []const u8,
    spa: u32,
    av: i32,
    bytes: u8,
};

/// Interleaved 32-bit float: what decoders produce and streams consume.
pub const f32_interleaved: Sample = .{ .name = "F32", .spa = c.SPA_AUDIO_FORMAT_F32, .av = c.AV_SAMPLE_FMT_FLT, .bytes = 4 };

test "rows are unique per system and round-trip" {
    for (pixels, 0..) |a, i| {
        if (a.alpha) try std.testing.expectEqual(&pixels[i], byVk(a.vk));
        try std.testing.expectEqual(&pixels[i], byDrm(a.drm).?);
        if (a.spa) |s| try std.testing.expectEqual(&pixels[i], bySpa(s).?);
        for (pixels[i + 1 ..]) |b| {
            try std.testing.expect(!(a.vk == b.vk and a.alpha == b.alpha) and a.drm != b.drm);
        }
    }
    // A fourcc is its four ASCII characters, little-endian.
    try std.testing.expectEqualStrings("AB24", std.mem.asBytes(&byVk(.r8g8b8a8_unorm).drm));
}
