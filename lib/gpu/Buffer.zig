//! Buffer in `.mapped` memory (device-local + host-visible, ReBAR on the 3050): always
//! mapped, always addressable from shaders by device address. One kind of buffer, no staging.
const Buffer = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Memory = @import("Memory.zig");

handle: vk.Buffer,
allocation: Memory.Allocation,
size: u64,
address: vk.DeviceAddress,
mapped: []u8,

pub fn init(ctx: *const Context, size: u64, usage: vk.BufferUsageFlags) !Buffer {
    var u = usage;
    u.shader_device_address = true;
    const handle = try ctx.device.createBuffer(&.{ .size = size, .usage = u, .sharing_mode = .exclusive }, null);
    errdefer ctx.device.destroyBuffer(handle, null);
    const allocation = try ctx.memory.buffer(handle, .mapped);
    return .{
        .handle = handle,
        .allocation = allocation,
        .size = size,
        .address = ctx.device.getBufferDeviceAddress(&.{ .buffer = handle }),
        .mapped = allocation.mapped[0..size],
    };
}

pub fn deinit(self: *Buffer, ctx: *const Context) void {
    ctx.device.destroyBuffer(self.handle, null);
    ctx.memory.free(self.allocation);
}

pub fn slice(self: *const Buffer, comptime T: type) []T {
    return @alignCast(std.mem.bytesAsSlice(T, self.mapped));
}

pub fn range(self: *const Buffer) vk.DeviceAddressRangeEXT {
    return .{ .address = self.address, .size = self.size };
}
