//! A GPU buffer: a range of a megabuffer (`ctx.arena`), in `.mapped` memory
//! (device-local + host-visible, ReBAR): always mapped, always addressable from
//! shaders by device address. One kind of buffer, no staging, no per-buffer memory.
const Buffer = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Arena = @import("Arena.zig");

range_: Arena.Slice,
size: u64,
address: vk.DeviceAddress,
mapped: []u8,

/// Storage data (by device address), CPU-mapped. 256-byte aligned: covers every
/// buffer use.
pub fn init(ctx: *const Context, size: u64) !Buffer {
    return initIn(ctx, .storage, size, 256);
}

/// GPU-only storage (not mapped; `mapped` is empty): fill it with
/// `Recorder.copyToBuffer`.
pub fn initDevice(ctx: *const Context, size: u64) !Buffer {
    return initIn(ctx, .device, size, 256);
}

pub fn initIn(ctx: *const Context, class: Arena.Class, size: u64, alignment: u64) !Buffer {
    const s = try ctx.arena.alloc(ctx, class, size, alignment);
    return .{ .range_ = s, .size = size, .address = s.address, .mapped = s.mapped };
}

pub fn deinit(self: *Buffer, ctx: *const Context) void {
    ctx.arena.free(self.range_);
}

pub fn slice(self: *const Buffer, comptime T: type) []T {
    return @alignCast(std.mem.bytesAsSlice(T, self.mapped));
}

pub fn range(self: *const Buffer) vk.DeviceAddressRangeEXT {
    return .{ .address = self.address, .size = self.size };
}
