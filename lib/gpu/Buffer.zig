//! A GPU buffer: a range of a megabuffer (`ctx.arena`) of one class (mapped
//! storage, GPU-only, descriptor heap), always addressable by device address; no
//! per-buffer memory. Created and named through `ctx.resources` (a `BufferId`).
const Buffer = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Arena = @import("Arena.zig");

range_: Arena.Slice,
size: u64,
address: vk.DeviceAddress,
mapped: []u8,

/// Through `Resources.createBuffer*` (the registry owns every buffer). `.device`
/// buffers have an empty `mapped`.
pub fn init(ctx: *const Context, class: Arena.Class, size: u64, alignment: u64) !Buffer {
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
