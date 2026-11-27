//! Megabuffers: every `gpu.Buffer` is a sub-range of a few large buffers, not its own
//! VkBuffer + VkDeviceMemory. Blocks are created through `gpu.Memory` (the one
//! allocator), one block list per class, all device-addressable:
//!   storage         — mapped (device-local + host-visible, ReBAR): CPU writes
//!                     directly; per-frame and small data.
//!   device          — device-local only, never mapped: large, mostly-static GPU
//!                     data (weights, geometry), filled by GPU copies from an upload
//!                     ring (`Recorder.copyToBuffer`).
//!   descriptor_heap — descriptor heap memory (mapped; descriptors are host-written).
//! Ranges within a block come from a `sys.RangeAllocator` (TLSF; the math lives
//! there). Owned by `Context` (`ctx.arena`); thread-safe.
const Arena = @This();
const std = @import("std");
const vk = @import("vulkan");
const sys = @import("sys");
const Memory = @import("Memory.zig");
const Context = @import("Context.zig");

pub const block_size: u64 = 64 << 20;

/// What a buffer is bound as: blocks of different classes have different usage.
pub const Class = enum {
    /// Storage/vertex/index data reached by device address, CPU-mapped.
    storage,
    /// GPU-only data (not mapped); filled by transfers.
    device,
    /// Descriptor heap memory (VK_EXT_descriptor_heap).
    descriptor_heap,

    fn usage(c: Class) vk.BufferUsageFlags {
        return switch (c) {
            .storage, .device => .{ .storage_buffer = true, .shader_device_address = true, .transfer_src = true, .transfer_dst = true },
            .descriptor_heap => .{ .descriptor_heap_ext = true, .shader_device_address = true },
        };
    }

    fn memory(c: Class) Memory.Kind {
        return switch (c) {
            .storage, .descriptor_heap => .mapped,
            .device => .device,
        };
    }
};

/// Live sub-ranges per block (bounds each block's allocator node pool).
const max_per_block = 4096;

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
    handle: sys.RangeAllocator.Allocation,
    offset: u64,
    size: u64,
    address: vk.DeviceAddress,
    mapped: []u8,
};

gpa: std.mem.Allocator,
blocks: std.ArrayList(*Block) = .empty,
lock: sys.SpinLock = .{},

pub const ClassStats = struct {
    blocks: u32 = 0,
    /// Bytes reserved in blocks / handed out in slices.
    reserved: u64 = 0,
    used: u64 = 0,
    slices: usize = 0,
    free_ranges: u32 = 0,
    largest_free: u64 = 0,
};

pub fn stats(self: *Arena) std.EnumArray(Class, ClassStats) {
    self.lock.lock();
    defer self.lock.unlock();
    var out: std.EnumArray(Class, ClassStats) = .initFill(.{});
    for (self.blocks.items) |b| {
        const r = b.ranges.stats();
        const c = out.getPtr(b.class);
        c.blocks += 1;
        c.reserved += r.capacity;
        c.used += r.used;
        c.slices += r.live;
        c.free_ranges += r.free_ranges;
        c.largest_free = @max(c.largest_free, r.largest_free);
    }
    return out;
}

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
        if (b.ranges.alloc(size, alignment)) |a| return slice(b, a, size);
    };
    // A large request gets its own block, with headroom: TLSF rounds a request
    // up to its size class, so a block exactly the request's size can't hold it.
    const big = std.mem.alignForward(u64, size + size / 8 + alignment, 1 << 16);
    const b = try self.newBlock(ctx, class, @max(block_size, big));
    return slice(b, b.ranges.alloc(size, alignment).?, size);
}

pub fn free(self: *Arena, s: Slice) void {
    self.lock.lock();
    defer self.lock.unlock();
    s.block.ranges.release(s.handle);
}

fn slice(b: *Block, a: sys.RangeAllocator.Allocation, size: u64) Slice {
    const mapped: []u8 = if (b.allocation.mapped.len > 0) b.allocation.mapped[a.offset..][0..size] else &.{};
    return .{ .block = b, .handle = a, .offset = a.offset, .size = size, .address = b.address + a.offset, .mapped = mapped };
}

/// The VkBuffer and offset of a slice (transfer commands).
pub fn bufferOf(s: Slice) struct { vk.Buffer, u64 } {
    return .{ s.block.handle, s.offset };
}

fn newBlock(self: *Arena, ctx: *const Context, class: Class, size: u64) !*Block {
    const handle = try ctx.device.createBuffer(&.{ .size = size, .usage = class.usage(), .sharing_mode = .exclusive }, null);
    errdefer ctx.device.destroyBuffer(handle, null);
    const allocation = try ctx.memory.buffer(handle, class.memory());
    errdefer ctx.memory.free(allocation);
    const b = try self.gpa.create(Block);
    errdefer self.gpa.destroy(b);
    b.* = .{ .handle = handle, .allocation = allocation, .address = ctx.device.getBufferDeviceAddress(&.{ .buffer = handle }), .class = class, .ranges = try sys.RangeAllocator.init(self.gpa, size, max_per_block) };
    try self.blocks.append(self.gpa, b);
    return b;
}

test "arena: allocations larger than a block get their own" {
    const gpa = std.testing.allocator;
    var single: @import("root.zig").Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    // 121 MB (10.5 min of stereo half-float audio) and an odd size above a block.
    for ([_]u64{ 121_708_544, block_size + 12_345 }) |size| {
        const id = try ctx.resources.createDeviceBuffer(ctx, "test: big", size);
        ctx.resources.destroy(ctx, .buffer, id);
    }
}
