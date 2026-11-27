//! The one 2D image type. Lives in GENERAL forever (unified image layouts).
//! Memory comes from `ctx.memory` like every other resource.
//!
//! `Desc.tiling`:
//!   host      — optimal tiling, `.device` memory, host-transfer usage on: uploads and
//!               readbacks are host image copies (no staging), and the UNDEFINED →
//!               GENERAL transition happens on the host at creation.
//!   device    — optimal tiling, GPU-only: for formats/usages that can't take host
//!               transfer (video decode targets, multi-planar YUV).
//!   dmabuf    — DRM-format-modifier tiling (driver picks one of the modifiers),
//!               `.dmabuf` memory, exported fd + plane layout for zero-copy handoff.
//!   import    — someone else's dma-buf (fd + modifier + plane layouts), e.g. a
//!               screencast frame: our image over their memory, zero copy.
//! `device` and `dmabuf` images get their first layout transition on the GPU:
//! `initBarrier` records it on first use (see `needs_init`).
//! Multi-planar formats get no default view; use `Heap.plane` for per-plane views.
const Image = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Memory = @import("Memory.zig");

handle: vk.Image,
allocation: Memory.Allocation,
/// `.null` when the usage allows no view (e.g. transfer-only / decode-only images).
view: vk.ImageView,
format: vk.Format,
extent: vk.Extent2D,
/// Set for dmabuf images until `initBarrier` is recorded.
needs_init: bool = false,
/// Only for dmabuf images: owned fd and plane-0 layout.
dmabuf: ?Dmabuf = null,

pub const Dmabuf = struct {
    fd: std.posix.fd_t,
    modifier: u64,
    offset: u32,
    stride: u32,
};

pub const Tiling = union(enum) {
    host,
    device,
    /// Export as dma-buf with one of these DRM format modifiers.
    dmabuf: []const u64,
    import: Import,
};

pub const Import = struct {
    fd: std.posix.fd_t,
    modifier: u64,
    /// Per memory plane: offset and row pitch.
    planes: []const struct { offset: u64, stride: u64 },
};

pub const Desc = struct {
    format: vk.Format,
    extent: vk.Extent2D,
    usage: vk.ImageUsageFlags,
    tiling: Tiling = .host,
    flags: vk.ImageCreateFlags = .{},
    /// Extra create-info chain (e.g. a video profile list). Must outlive `init`.
    p_next: ?*const anyopaque = null,
    /// Queue families that use the image without ownership transfers (e.g. video
    /// decode + main). Empty or one family = exclusive.
    queue_families: []const u32 = &.{},
};

/// Plane count of the formats we use (multi-planar YUV from video decode).
pub fn planes(format: vk.Format) u32 {
    return switch (format) {
        .g8_b8r8_2plane_420_unorm, .g10x6_b10x6r10x6_2plane_420_unorm_3pack16, .g16_b16r16_2plane_420_unorm => 2,
        .g8_b8_r8_3plane_420_unorm => 3,
        else => 1,
    };
}

pub const layout: vk.ImageLayout = .general;

pub fn range() vk.ImageSubresourceRange {
    return .{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 };
}

/// Through `Resources.createImage` (the registry owns every image).
pub fn create(ctx: *const Context, desc: Desc) !Image {
    var usage = desc.usage;
    var ext_mem: vk.ExternalMemoryImageCreateInfo = .{ .handle_types = .{ .dma_buf_ext = true } };
    var mod_list: vk.ImageDrmFormatModifierListCreateInfoEXT = undefined;
    var explicit: vk.ImageDrmFormatModifierExplicitCreateInfoEXT = undefined;
    var layouts: [4]vk.SubresourceLayout = undefined;
    var p_next: ?*const anyopaque = desc.p_next;
    var tiling: vk.ImageTiling = .optimal;
    switch (desc.tiling) {
        .host => usage.host_transfer = true,
        .device => {},
        .dmabuf => |mods| {
            ext_mem.p_next = p_next;
            mod_list = .{ .p_next = &ext_mem, .drm_format_modifier_count = @intCast(mods.len), .p_drm_format_modifiers = mods.ptr };
            p_next = &mod_list;
            tiling = .drm_format_modifier_ext;
        },
        .import => |im| {
            for (im.planes, 0..) |pl, i| layouts[i] = .{ .offset = pl.offset, .size = 0, .row_pitch = pl.stride, .array_pitch = 0, .depth_pitch = 0 };
            ext_mem.p_next = p_next;
            explicit = .{ .p_next = &ext_mem, .drm_format_modifier = im.modifier, .drm_format_modifier_plane_count = @intCast(im.planes.len), .p_plane_layouts = &layouts };
            p_next = &explicit;
            tiling = .drm_format_modifier_ext;
        },
    }
    const is_dmabuf = desc.tiling == .dmabuf;

    const handle = try ctx.device.createImage(&.{
        .p_next = p_next,
        .flags = desc.flags,
        .image_type = .@"2d",
        .format = desc.format,
        .extent = .{ .width = desc.extent.width, .height = desc.extent.height, .depth = 1 },
        .mip_levels = 1,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = tiling,
        .usage = usage,
        .sharing_mode = if (desc.queue_families.len > 1) .concurrent else .exclusive,
        .queue_family_index_count = if (desc.queue_families.len > 1) @intCast(desc.queue_families.len) else 0,
        .p_queue_family_indices = if (desc.queue_families.len > 1) desc.queue_families.ptr else null,
        .initial_layout = .undefined,
    }, null);
    errdefer ctx.device.destroyImage(handle, null);

    const allocation = switch (desc.tiling) {
        .import => |im| try ctx.memory.importDmabuf(handle, im.fd),
        else => try ctx.memory.image(handle, if (is_dmabuf) .dmabuf else .device),
    };
    errdefer ctx.memory.free(allocation);

    var dmabuf: ?Dmabuf = null;
    if (is_dmabuf) {
        var mod_props: vk.ImageDrmFormatModifierPropertiesEXT = .{ .drm_format_modifier = 0 };
        try ctx.device.getImageDrmFormatModifierPropertiesEXT(handle, &mod_props);
        const plane = ctx.device.getImageSubresourceLayout(handle, &.{ .aspect_mask = .{ .memory_plane_0_ext = true }, .mip_level = 0, .array_layer = 0 });
        dmabuf = .{
            .fd = try ctx.memory.exportDmabuf(allocation),
            .modifier = mod_props.drm_format_modifier,
            .offset = @intCast(plane.offset),
            .stride = @intCast(plane.row_pitch),
        };
    } else if (desc.tiling == .host) {
        try ctx.device.transitionImageLayout(&.{.{ .image = handle, .old_layout = .undefined, .new_layout = layout, .subresource_range = range() }});
    }

    const viewable = planes(desc.format) == 1 and (usage.sampled or usage.storage or usage.color_attachment or usage.input_attachment);
    const view: vk.ImageView = if (!viewable) .null else try ctx.device.createImageView(&.{
        .image = handle,
        .view_type = .@"2d",
        .format = desc.format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = range(),
    }, null);

    return .{
        .handle = handle,
        .allocation = allocation,
        .view = view,
        .format = desc.format,
        .extent = desc.extent,
        // Imported images hold someone else's content: no discarding UNDEFINED
        // transition — their user acquires them from the foreign queue each frame.
        .needs_init = desc.tiling != .host and desc.tiling != .import,
        .dmabuf = dmabuf,
    };
}

pub fn deinit(self: *Image, ctx: *const Context) void {
    if (self.dmabuf) |d| _ = std.os.linux.close(d.fd);
    if (self.view != .null) ctx.device.destroyImageView(self.view, null);
    ctx.device.destroyImage(self.handle, null);
    ctx.memory.free(self.allocation);
}

/// Barrier taking an imported image from its external producer (foreign queue)
/// before `use` — every frame, the producer wrote it since we last read it.
/// `family`: the queue family `cmd` runs on.
pub fn acquireForeign(self: *const Image, cmd: vk.CommandBufferProxy, family: u32, use: @import("root.zig").Scope) void {
    const b: vk.ImageMemoryBarrier2 = .{
        .src_stage_mask = .{},
        .src_access_mask = .{},
        .dst_stage_mask = use.stage,
        .dst_access_mask = use.access,
        .old_layout = layout,
        .new_layout = layout,
        .src_queue_family_index = vk.QUEUE_FAMILY_FOREIGN_EXT,
        .dst_queue_family_index = family,
        .image = self.handle,
        .subresource_range = range(),
    };
    cmd.pipelineBarrier2(&.{ .image_memory_barrier_count = 1, .p_image_memory_barriers = @ptrCast(&b) });
}

/// Barrier handing an exported image to its external consumer (foreign queue, e.g.
/// the compositor) after `from` (the stages/accesses that last wrote it) — every
/// frame; `acquireForeign` takes it back before the next write.
pub fn releaseForeign(self: *const Image, cmd: vk.CommandBufferProxy, family: u32, from: @import("root.zig").Scope) void {
    const b: vk.ImageMemoryBarrier2 = .{
        .src_stage_mask = from.stage,
        .src_access_mask = from.access,
        .dst_stage_mask = .{},
        .dst_access_mask = .{},
        .old_layout = layout,
        .new_layout = layout,
        .src_queue_family_index = family,
        .dst_queue_family_index = vk.QUEUE_FAMILY_FOREIGN_EXT,
        .image = self.handle,
        .subresource_range = range(),
    };
    cmd.pipelineBarrier2(&.{ .image_memory_barrier_count = 1, .p_image_memory_barriers = @ptrCast(&b) });
}

/// Record UNDEFINED → GENERAL if this image still needs it (dmabuf images, first use),
/// ordered before `first_use` (the stages/accesses that will touch it next).
pub fn initBarrier(self: *Image, cmd: vk.CommandBufferProxy, first_use: @import("root.zig").Scope) void {
    if (!self.needs_init) return;
    self.needs_init = false;
    const b: vk.ImageMemoryBarrier2 = .{
        .src_stage_mask = .{},
        .src_access_mask = .{},
        .dst_stage_mask = first_use.stage,
        .dst_access_mask = first_use.access,
        .old_layout = .undefined,
        .new_layout = layout,
        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .image = self.handle,
        .subresource_range = range(),
    };
    cmd.pipelineBarrier2(&.{ .image_memory_barrier_count = 1, .p_image_memory_barriers = @ptrCast(&b) });
}

fn subresource() vk.ImageSubresourceLayers {
    return .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
}

/// CPU → whole image, tightly packed. Optimal-tiling images only.
pub fn upload(self: *const Image, ctx: *const Context, src: []const u8) !void {
    try self.uploadRect(ctx, 0, 0, self.extent.width, self.extent.height, src);
}

/// CPU → sub-rectangle; `src` rows are `w` texels, tightly packed.
pub fn uploadRect(self: *const Image, ctx: *const Context, x: i32, y: i32, w: u32, h: u32, src: []const u8) !void {
    std.debug.assert(self.dmabuf == null);
    const r: vk.MemoryToImageCopy = .{
        .p_host_pointer = src.ptr,
        .memory_row_length = 0,
        .memory_image_height = 0,
        .image_subresource = subresource(),
        .image_offset = .{ .x = x, .y = y, .z = 0 },
        .image_extent = .{ .width = w, .height = h, .depth = 1 },
    };
    try ctx.device.copyMemoryToImage(&.{ .dst_image = self.handle, .dst_image_layout = layout, .region_count = 1, .p_regions = @ptrCast(&r) });
}

/// Image → CPU. Caller must have waited for GPU work touching the image.
pub fn readback(self: *const Image, ctx: *const Context, dst: []u8) !void {
    std.debug.assert(self.dmabuf == null);
    const r: vk.ImageToMemoryCopy = .{
        .p_host_pointer = dst.ptr,
        .memory_row_length = 0,
        .memory_image_height = 0,
        .image_subresource = subresource(),
        .image_offset = .{ .x = 0, .y = 0, .z = 0 },
        .image_extent = .{ .width = self.extent.width, .height = self.extent.height, .depth = 1 },
    };
    try ctx.device.copyImageToMemory(&.{ .src_image = self.handle, .src_image_layout = layout, .region_count = 1, .p_regions = @ptrCast(&r) });
}

/// DRM modifiers this device supports for `format` with all of `features` (single plane).
pub fn supportedModifiers(ctx: *const Context, gpa: std.mem.Allocator, format: vk.Format, features: vk.FormatFeatureFlags2) ![]u64 {
    var list: vk.DrmFormatModifierPropertiesList2EXT = .{};
    var props: vk.FormatProperties2 = .{ .p_next = &list, .format_properties = undefined };
    ctx.instance.getPhysicalDeviceFormatProperties2(ctx.physical, format, &props);
    const entries = try gpa.alloc(vk.DrmFormatModifierProperties2EXT, list.drm_format_modifier_count);
    defer gpa.free(entries);
    list.p_drm_format_modifier_properties = entries.ptr;
    ctx.instance.getPhysicalDeviceFormatProperties2(ctx.physical, format, &props);

    var out: std.ArrayList(u64) = .empty;
    const want: vk.Flags64 = @bitCast(features);
    for (entries) |e| {
        const have: vk.Flags64 = @bitCast(e.drm_format_modifier_tiling_features);
        if (e.drm_format_modifier_plane_count == 1 and have & want == want) try out.append(gpa, e.drm_format_modifier);
    }
    return out.toOwnedSlice(gpa);
}
