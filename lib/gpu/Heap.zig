//! The two global descriptor heaps (VK_EXT_descriptor_heap): one resource heap for
//! images, one sampler heap. No sets, no layouts, no mapping: shaders index the heap
//! directly (`layout(descriptor_heap) uniform texture2D t[]`), and indices travel in
//! push data. Buffers never get descriptors — shaders use device addresses.
const Heap = @This();
const std = @import("std");
const sys = @import("sys");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Buffer = @import("Buffer.zig");
const Resources = @import("Resources.zig");
const Ycbcr = @import("Ycbcr.zig");
const SpinLock = @import("sys").SpinLock;

pub const capacity = 65536;
pub const sampler_capacity = 64;

/// A descriptor in the heap: the slot shaders index (`slot()`, what goes in push
/// data) plus a generation, so releasing or reusing a stale index panics instead of
/// silently pointing at whatever took the slot next.
pub const Index = enum(u64) {
    _,
    pub fn slot(i: Index) u32 {
        return @truncate(@intFromEnum(i));
    }
    fn generation(i: Index) u32 {
        return @intCast(@intFromEnum(i) >> 32);
    }
    fn make(s: u32, g: u32) Index {
        return @enumFromInt((@as(u64, g) << 32) | s);
    }
};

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

/// Heap memory: owned by id in ctx.resources; the pointers are stable while live.
resources_id: Resources.BufferId,
samplers_id: Resources.BufferId,
resources: *Buffer,
samplers: *Buffer,
/// Bytes per resource descriptor slot (max of image/buffer sizes, aligned).
stride: u64,
sampler_stride: u64,
reserved: u64,
sampler_reserved: u64,
/// Descriptor slots (runs of up to 3 for YCbCr): the range math is sys.RangeAllocator;
/// `handles[slot]` is the allocation starting at that slot (release by index).
slots: sys.RangeAllocator,
handles: []sys.RangeAllocator.Allocation,
/// Per slot: bumped on take and release (odd = live).
generations: []u32,
gpa: std.mem.Allocator,
next_sampler: u32 = 0,
/// Standard samplers, written once at init. Shaders take their index in push data.
/// Guards slot allocation (take/release): decode threads write descriptors too.
/// Descriptor writes into distinct slots need no lock.
lock: SpinLock = .{},
nearest: u32 = undefined,
linear: u32 = undefined,

pub fn init(ctx: *const Context, gpa: std.mem.Allocator) !Heap {
    const p = ctx.heap_props;
    const stride = std.mem.alignForward(u64, @max(p.image_descriptor_size, p.buffer_descriptor_size), @max(p.image_descriptor_alignment, p.buffer_descriptor_alignment));
    const sampler_stride = std.mem.alignForward(u64, p.sampler_descriptor_size, p.sampler_descriptor_alignment);
    const reserved = std.mem.alignForward(u64, p.min_resource_heap_reserved_range, p.resource_heap_alignment);
    // Embedded (YCbCr) samplers are in use, so reserve the larger range.
    const sampler_reserved = std.mem.alignForward(u64, p.min_sampler_heap_reserved_range_with_embedded, p.sampler_heap_alignment);
    const res_id = try ctx.resources.createBufferIn(ctx, "descriptor heap: resources", .descriptor_heap, stride * capacity + reserved, p.resource_heap_alignment);
    errdefer ctx.resources.destroy(ctx, .buffer, res_id);
    const smp_id = try ctx.resources.createBufferIn(ctx, "descriptor heap: samplers", .descriptor_heap, sampler_stride * sampler_capacity + sampler_reserved, p.sampler_heap_alignment);
    errdefer ctx.resources.destroy(ctx, .buffer, smp_id);
    var self: Heap = .{
        .resources_id = res_id,
        .samplers_id = smp_id,
        .resources = ctx.resources.get(.buffer, res_id),
        .samplers = ctx.resources.get(.buffer, smp_id),
        .slots = try sys.RangeAllocator.init(gpa, capacity, capacity),
        .handles = try gpa.alloc(sys.RangeAllocator.Allocation, capacity),
        .generations = blk: {
            const g = try gpa.alloc(u32, capacity);
            @memset(g, 0);
            break :blk g;
        },
        .gpa = gpa,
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
    _ = gpa;
    self.slots.deinit(self.gpa);
    self.gpa.free(self.handles);
    self.gpa.free(self.generations);
    ctx.resources.destroy(ctx, .buffer, self.resources_id);
    ctx.resources.destroy(ctx, .buffer, self.samplers_id);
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

fn take(self: *Heap, n: u32) Index {
    self.lock.lock();
    defer self.lock.unlock();
    const a = self.slots.alloc(n, 1) orelse std.debug.panic("gpu.Heap: {d} descriptor slots in use", .{capacity});
    self.handles[a.offset] = a;
    self.generations[a.offset] +%= 1;
    return Index.make(@intCast(a.offset), self.generations[a.offset]);
}

/// A YCbCr image descriptor (view of the whole multi-planar image with the
/// conversion attached), spanning `Ycbcr.descriptorCount` slots. Sample it only
/// through a shader created with `.ycbcr` (see Ycbcr.zig). `release` frees the run.
pub fn ycbcr(self: *Heap, ctx: *const Context, img: vk.Image, conv: *const Ycbcr, slots: u32) !Index {
    std.debug.assert(slots >= 1 and slots <= 3);
    const idx = self.take(slots);
    const i = idx.slot();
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
    return idx;
}

fn view(self: *Heap, ctx: *const Context, kind: Kind, img: vk.Image, format: vk.Format, aspect: vk.ImageAspectFlags) !Index {
    const idx = self.take(1);
    const i = idx.slot();
    // A descriptor's view is used only as that descriptor: its usage says so, not
    // the image's (an encoder frame is also VIDEO_ENCODE_SRC, which its R8/RG8
    // plane views don't support).
    const usage: vk.ImageViewUsageCreateInfo = .{ .usage = switch (kind) {
        .storage => .{ .storage = true },
        .sampled => .{ .sampled = true },
    } };
    const info_view: vk.ImageViewCreateInfo = .{
        .p_next = &usage,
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
    return idx;
}

/// Free a descriptor (its whole run, for YCbCr). Panics on a stale index.
pub fn release(self: *Heap, i: Index) void {
    self.lock.lock();
    defer self.lock.unlock();
    const s = i.slot();
    if (self.generations[s] != i.generation()) std.debug.panic("gpu.Heap: stale descriptor index (slot {d} v{d}, now v{d})", .{ s, i.generation(), self.generations[s] });
    self.generations[s] +%= 1;
    self.slots.release(self.handles[s]);
}

fn sampler(self: *Heap, ctx: *const Context, info: vk.SamplerCreateInfo) !u32 {
    const i = self.next_sampler;
    std.debug.assert(i < sampler_capacity);
    self.next_sampler += 1;
    try ctx.device.writeSamplerDescriptorsEXT(&.{info}, &.{.{ .address = self.samplers.mapped[i * self.sampler_stride ..].ptr, .size = self.sampler_stride }});
    return i;
}

/// Bind both heaps; once per command buffer.
pub const Stats = struct { slots: u64, capacity: u64, descriptors: usize, largest_run: u64 };

pub fn stats(self: *Heap) Stats {
    self.lock.lock();
    defer self.lock.unlock();
    const r = self.slots.stats();
    return .{ .slots = r.used, .capacity = capacity, .descriptors = r.live, .largest_run = r.largest_free };
}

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
