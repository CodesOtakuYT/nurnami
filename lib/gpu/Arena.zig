//! Megabuffers: every `gpu.Buffer` is a sub-range of a few large buffers, not its own
//! VkBuffer + VkDeviceMemory. Blocks are `.mapped` memory (device-local +
//! host-visible, ReBAR) with device addresses, created through `gpu.Memory` (the one
//! allocator), one block list per usage class; ranges within a block come from a
//! `sys.RangeAllocator` (the math lives there). Owned by `Context` (`ctx.arena`);
//! thread-safe.
const Arena = @This();
const std = @import("std");
const vk = @import("vulkan");
const sys = @import("sys");
const Memory = @import("Memory.zig");
const Context = @import("Context.zig");

pub const block_size: u64 = 64 << 20;

/// What a buffer is bound as: blocks of different classes have different usage.
pub const Class = enum {
    /// Storage/vertex/index data reached by device address.
    storage,
    /// Descriptor heap memory (VK_EXT_descriptor_heap).
    descriptor_heap,

    fn usage(c: Class) vk.BufferUsageFlags {
        return switch (c) {
            .storage => .{ .storage_buffer = true, .shader_device_address = true, .transfer_src = true, .transfer_dst = true },
            .descriptor_heap => .{ .descriptor_heap_ext = true, .shader_device_address = true },
        };
    }
};

const Block = struct {
    handle: vk.Buffer,
    allocation: Memory.Allocation,
    address: vk.DeviceAddress,
    class: Class,
    ranges: sys.RangeAllocator,
};

/// A sub-range handed out (what `gpu.Buffer` holds).
pub const Slice = struct {
    block: *Block,
    offset: u64,
    size: u64,
    address: vk.DeviceAddress,
    mapped: []u8,
};

gpa: std.mem.Allocator,
blocks: std.ArrayList(*Block) = .empty,
lock: sys.SpinLock = .{},

pub fn init(gpa: std.mem.Allocator) Arena {
    return .{ .gpa = gpa };
}

/// After everything was freed (Context teardown).
pub fn deinit(self: *Arena, ctx: *const Context) void {
    for (self.blocks.items) |b| {
        std.debug.assert(b.ranges.empty()); // every Buffer was freed
        ctx.device.destroyBuffer(b.handle, null);
        ctx.memory.free(b.allocation);
        b.ranges.deinit(self.gpa);
        self.gpa.destroy(b);
    }
    self.blocks.deinit(self.gpa);
}

pub fn alloc(self: *Arena, ctx: *const Context, class: Class, size: u64, alignment: u64) !Slice {
    self.lock.lock();
    defer self.lock.unlock();
    for (self.blocks.items) |b| if (b.class == class) {
        if (try b.ranges.alloc(self.gpa, size, alignment)) |off| return slice(b, off, size);
    };
    const b = try self.newBlock(ctx, class, @max(block_size, std.mem.alignForward(u64, size, 1 << 16)));
    return slice(b, (try b.ranges.alloc(self.gpa, size, alignment)).?, size);
}

pub fn free(self: *Arena, s: Slice) void {
    self.lock.lock();
    defer self.lock.unlock();
    s.block.ranges.release(self.gpa, s.offset, s.size) catch @panic("oom");
}

fn slice(b: *Block, offset: u64, size: u64) Slice {
    return .{ .block = b, .offset = offset, .size = size, .address = b.address + offset, .mapped = b.allocation.mapped[offset..][0..size] };
}

fn newBlock(self: *Arena, ctx: *const Context, class: Class, size: u64) !*Block {
    const handle = try ctx.device.createBuffer(&.{ .size = size, .usage = class.usage(), .sharing_mode = .exclusive }, null);
    errdefer ctx.device.destroyBuffer(handle, null);
    const allocation = try ctx.memory.buffer(handle, .mapped);
    errdefer ctx.memory.free(allocation);
    const b = try self.gpa.create(Block);
    errdefer self.gpa.destroy(b);
    b.* = .{ .handle = handle, .allocation = allocation, .address = ctx.device.getBufferDeviceAddress(&.{ .buffer = handle }), .class = class, .ranges = try sys.RangeAllocator.init(self.gpa, size) };
    try self.blocks.append(self.gpa, b);
    return b;
}
