//! The two global descriptor heaps (VK_EXT_descriptor_heap): one resource heap for
//! images, one sampler heap. No sets, no layouts, no mapping: shaders index the heap
//! directly (`layout(descriptor_heap) uniform texture2D t[]`), and indices travel in
//! push data. Buffers never get descriptors — shaders use device addresses.
const Heap = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Buffer = @import("Buffer.zig");
const Ycbcr = @import("Ycbcr.zig");
const SpinLock = @import("sys").SpinLock;

pub const capacity = 65536;
pub const sampler_capacity = 64;

pub const Index = enum(u32) { _ };

pub const Kind = enum {
    sampled,
    storage,
    fn descriptorType(k: Kind) vk.DescriptorType {
        return switch (k) {
            .sampled => .sampled_image,
            .storage => .storage_image,
        };
    }
};

resources: Buffer,
samplers: Buffer,
/// Bytes per resource descriptor slot (max of image/buffer sizes, aligned).
stride: u64,
sampler_stride: u64,
reserved: u64,
sampler_reserved: u64,
/// Free single slots / free runs of N slots (YCbCr descriptors span up to 3).
free: std.ArrayList(u32) = .empty,
free_runs: [4]std.ArrayList(u32) = @splat(.empty),
next: u32 = 0,
next_sampler: u32 = 0,
/// Standard samplers, written once at init. Shaders take their index in push data.
/// Guards slot allocation (take/release): decode threads write descriptors too.
/// Descriptor writes into distinct slots need no lock.
lock: SpinLock = .{},
nearest: u32 = undefined,
linear: u32 = undefined,

pub fn init(ctx: *const Context) !Heap {
    const p = ctx.heap_props;
    const stride = std.mem.alignForward(u64, @max(p.image_descriptor_size, p.buffer_descriptor_size), @max(p.image_descriptor_alignment, p.buffer_descriptor_alignment));
    const sampler_stride = std.mem.alignForward(u64, p.sampler_descriptor_size, p.sampler_descriptor_alignment);
    const reserved = std.mem.alignForward(u64, p.min_resource_heap_reserved_range, p.resource_heap_alignment);
    // Embedded (YCbCr) samplers are in use, so reserve the larger range.
    const sampler_reserved = std.mem.alignForward(u64, p.min_sampler_heap_reserved_range_with_embedded, p.sampler_heap_alignment);
    var self: Heap = .{
        .resources = try Buffer.init(ctx, stride * capacity + reserved, .{ .descriptor_heap_ext = true }),
        .samplers = try Buffer.init(ctx, sampler_stride * sampler_capacity + sampler_reserved, .{ .descriptor_heap_ext = true }),
        .stride = stride,
        .sampler_stride = sampler_stride,
        .reserved = reserved,
        .sampler_reserved = sampler_reserved,
    };
    self.nearest = try self.sampler(ctx, samplerInfo(.nearest));
    self.linear = try self.sampler(ctx, samplerInfo(.linear));
    return self;
}

fn samplerInfo(filter: vk.Filter) vk.SamplerCreateInfo {
    return .{
        .mag_filter = filter,
        .min_filter = filter,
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

pub fn deinit(self: *Heap, ctx: *const Context, gpa: std.mem.Allocator) void {
    self.free.deinit(gpa);
    for (&self.free_runs) |*r| r.deinit(gpa);
    self.resources.deinit(ctx);
    self.samplers.deinit(ctx);
}

/// Write an image view descriptor (layout GENERAL) and return its heap index.
pub fn image(self: *Heap, ctx: *const Context, kind: Kind, img: vk.Image, format: vk.Format) !Index {
    return self.view(ctx, kind, img, format, .{ .color = true });
}

/// One plane of a multi-planar image, viewed as `format` (e.g. r8 / r8g8 for NV12).
/// The image needs MUTABLE_FORMAT + EXTENDED_USAGE (video frames we allocate have them).
pub fn plane(self: *Heap, ctx: *const Context, kind: Kind, img: vk.Image, format: vk.Format, index: u2) !Index {
    return self.view(ctx, kind, img, format, switch (index) {
        0 => .{ .plane_0 = true },
        1 => .{ .plane_1 = true },
        else => .{ .plane_2 = true },
    });
}

fn take(self: *Heap, n: u32) u32 {
    self.lock.lock();
    defer self.lock.unlock();
    const list = if (n == 1) &self.free else &self.free_runs[n];
    return list.pop() orelse blk: {
        std.debug.assert(self.next + n <= capacity);
        self.next += n;
        break :blk self.next - n;
    };
}

/// A YCbCr image descriptor (view of the whole multi-planar image with the
/// conversion attached), spanning `Ycbcr.descriptorCount` slots. Sample it only
/// through a shader created with `.ycbcr` (see Ycbcr.zig). Release with `releaseRun`.
pub fn ycbcr(self: *Heap, ctx: *const Context, img: vk.Image, conv: *const Ycbcr, slots: u32) !Index {
    std.debug.assert(slots >= 1 and slots <= 3);
    const i = self.take(slots);
    // The multi-planar format itself supports only sampling; restrict the view's
    // usage so it doesn't inherit e.g. STORAGE from the (per-plane-usable) image.
    const usage: vk.ImageViewUsageCreateInfo = .{ .p_next = &conv.info, .usage = .{ .sampled = true } };
    const info_view: vk.ImageViewCreateInfo = .{
        .p_next = &usage,
        .image = img,
        .view_type = .@"2d",
        .format = conv.desc.format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 },
    };
    const info: vk.ImageDescriptorInfoEXT = .{ .p_view = &info_view, .layout = .general };
    try ctx.device.writeResourceDescriptorsEXT(
        &.{.{ .type = .sampled_image, .data = .{ .p_image = &info } }},
        &.{.{ .address = self.resources.mapped[i * self.stride ..].ptr, .size = self.stride * slots }},
    );
    return @enumFromInt(i);
}

pub fn releaseRun(self: *Heap, gpa: std.mem.Allocator, i: Index, slots: u32) void {
    if (slots == 1) return self.release(gpa, i);
    self.lock.lock();
    defer self.lock.unlock();
    self.free_runs[slots].append(gpa, @intFromEnum(i)) catch @panic("oom");
}

fn view(self: *Heap, ctx: *const Context, kind: Kind, img: vk.Image, format: vk.Format, aspect: vk.ImageAspectFlags) !Index {
    const i = self.take(1);
    const info_view: vk.ImageViewCreateInfo = .{
        .image = img,
        .view_type = .@"2d",
        .format = format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = aspect, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 },
    };
    const info: vk.ImageDescriptorInfoEXT = .{ .p_view = &info_view, .layout = .general };
    try ctx.device.writeResourceDescriptorsEXT(
        &.{.{ .type = kind.descriptorType(), .data = .{ .p_image = &info } }},
        &.{.{ .address = self.resources.mapped[i * self.stride ..].ptr, .size = self.stride }},
    );
    return @enumFromInt(i);
}

pub fn release(self: *Heap, gpa: std.mem.Allocator, i: Index) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.free.append(gpa, @intFromEnum(i)) catch @panic("oom");
}

fn sampler(self: *Heap, ctx: *const Context, info: vk.SamplerCreateInfo) !u32 {
    const i = self.next_sampler;
    std.debug.assert(i < sampler_capacity);
    self.next_sampler += 1;
    try ctx.device.writeSamplerDescriptorsEXT(&.{info}, &.{.{ .address = self.samplers.mapped[i * self.sampler_stride ..].ptr, .size = self.sampler_stride }});
    return i;
}

/// Bind both heaps; once per command buffer.
pub fn bind(self: *const Heap, cmd: vk.CommandBufferProxy) void {
    cmd.bindResourceHeapEXT(&.{
        .heap_range = self.resources.range(),
        .reserved_range_offset = self.resources.size - self.reserved,
        .reserved_range_size = self.reserved,
    });
    cmd.bindSamplerHeapEXT(&.{
        .heap_range = self.samplers.range(),
        .reserved_range_offset = self.samplers.size - self.sampler_reserved,
        .reserved_range_size = self.sampler_reserved,
    });
}

/// Push data replaces push constants (no layouts). Any extern struct.
pub fn push(cmd: vk.CommandBufferProxy, data: anytype) void {
    cmd.pushDataEXT(&.{ .offset = 0, .data = .{ .address = std.mem.asBytes(data), .size = @sizeOf(@TypeOf(data.*)) } });
}
