//! Hardware YUV sampling: a VkSamplerYcbcrConversion plus the (embedded) sampler that
//! uses it. The texture unit does chroma reconstruction, range expansion and the
//! YCbCr→RGB matrix.
//!
//! Under VK_EXT_descriptor_heap, YCbCr samplers cannot live in the sampler heap; the
//! spec requires embedding them through the descriptor *mapping* API. That is the one
//! place nurnami uses mapping: a shader declares a single combined sampler at
//! (set 0, binding 0) and `Shader.create(.., .{ .ycbcr = .. })` maps it to "resource
//! heap slot from push data offset 0" + this embedded sampler. Everything else is
//! plain heap indexing.
const Ycbcr = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Resources = @import("Resources.zig");

/// The matrix (one definition: gpu.color).
pub const Model = @import("color.zig").Matrix;

/// Where chroma samples sit relative to luma, per axis (Vulkan can express
/// co-sited-with-even-luma or midpoint).
pub const Siting = enum { cosited_even, midpoint };

pub const Desc = struct {
    format: vk.Format,
    model: Model,
    full_range: bool,
    x_chroma: Siting,
    y_chroma: Siting,
};

fn location(s: Siting) vk.ChromaLocation {
    return switch (s) {
        .cosited_even => .cosited_even,
        .midpoint => .midpoint,
    };
}

desc: Desc,
id: Resources.Id(.ycbcr),
conversion: vk.SamplerYcbcrConversion,
/// Links the conversion into image views and the sampler.
info: vk.SamplerYcbcrConversionInfo,
sampler: vk.SamplerCreateInfo,

/// In place: `sampler` points at `info`.
pub fn init(self: *Ycbcr, ctx: *const Context, desc: Desc) !void {
    const conversion = try ctx.device.createSamplerYcbcrConversion(&.{
        .format = desc.format,
        .ycbcr_model = switch (desc.model) {
            .bt601 => .ycbcr_601,
            .bt709 => .ycbcr_709,
            .bt2020 => .ycbcr_2020,
        },
        .ycbcr_range = if (desc.full_range) .itu_full else .itu_narrow,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .x_chroma_offset = location(desc.x_chroma),
        .y_chroma_offset = location(desc.y_chroma),
        .chroma_filter = .linear,
        .force_explicit_reconstruction = .false,
    }, null);
    errdefer ctx.device.destroySamplerYcbcrConversion(conversion, null);
    self.* = .{
        .desc = desc,
        .id = try ctx.resources.add(.ycbcr, "ycbcr conversion", conversion),
        .conversion = conversion,
        .info = .{ .conversion = conversion },
        .sampler = undefined,
    };
    self.sampler = .{
        .p_next = &self.info,
        .mag_filter = .linear,
        .min_filter = .linear,
        .mipmap_mode = .nearest,
        .address_mode_u = .clamp_to_edge,
        .address_mode_v = .clamp_to_edge,
        .address_mode_w = .clamp_to_edge,
        .mip_lod_bias = 0,
        .anisotropy_enable = .false,
        .max_anisotropy = 1,
        .compare_enable = .false,
        .compare_op = .always,
        .min_lod = 0,
        .max_lod = 0,
        .border_color = .float_transparent_black,
        .unnormalized_coordinates = .false,
    };
}

pub fn deinit(self: *Ycbcr, ctx: *const Context) void {
    ctx.resources.destroy(ctx, .ycbcr, self.id);
}

/// Heap slots one YCbCr image descriptor of `format` occupies: the larger of the
/// format's combinedImageSamplerDescriptorCount and the device-wide
/// samplerYcbcrConversionCount. NVIDIA 620 reports 1 for NV12/P010 but uses 3
/// (writing a YCbCr descriptor into a 1-slot run clobbered the next slot), and the
/// spec only requires the written range to be *at least* the reported size.
pub fn descriptorCount(ctx: *const Context, format: vk.Format, usage: vk.ImageUsageFlags, flags: vk.ImageCreateFlags) !u32 {
    var ycbcr_props: vk.SamplerYcbcrConversionImageFormatProperties = .{ .combined_image_sampler_descriptor_count = 0 };
    var props: vk.ImageFormatProperties2 = .{ .p_next = &ycbcr_props, .image_format_properties = undefined };
    try ctx.instance.getPhysicalDeviceImageFormatProperties2(ctx.physical, &.{
        .format = format,
        .type = .@"2d",
        .tiling = .optimal,
        .usage = usage,
        .flags = flags,
    }, &props);
    return @max(ycbcr_props.combined_image_sampler_descriptor_count, ctx.heap_props.sampler_ycbcr_conversion_count);
}
