//! The only place device memory is allocated. Owned by `Context` (`ctx.memory`).
//!
//! Three kinds, chosen by what the resource is for — not by caller-picked flags:
//!   device  — device-local, GPU-only (images we render/sample).
//!   mapped  — device-local + host-visible + coherent (ReBAR), persistently mapped,
//!             device-address capable (every Buffer).
//!   dmabuf  — device-local, exportable as a dma-buf fd (images handed to the
//!             compositor or other processes).
//!   imported — someone else's dma-buf (e.g. a screencast frame) bound to our
//!             image; the memory is theirs, the VkDeviceMemory handle ours.
//!
//! Images of kind `device` are sub-allocated: ranges of shared 64 MiB blocks (one
//! block list per memory type, TLSF ranges via sys.RangeAllocator), unless the
//! driver prefers or requires a dedicated allocation for that image (large render
//! targets, video surfaces — VkMemoryDedicatedRequirements decides, not us).
//! Exported (`dmabuf`) and `imported` memory is dedicated by definition. Buffers are
//! sub-allocated one level up, by gpu.Arena, from dedicated megabuffers.
//! Thread-safe: worker threads (video decode) allocate too; bookkeeping is under a
//! spinlock, the Vulkan calls themselves are thread-safe.
const Memory = @This();
const std = @import("std");
const vk = @import("vulkan");
const sys = @import("sys");
const SpinLock = sys.SpinLock;

pub const Kind = enum { device, mapped, dmabuf, imported };

pub const Allocation = struct {
    memory: vk.DeviceMemory,
    /// Where the resource starts in `memory` (0 unless sub-allocated).
    offset: u64 = 0,
    size: u64,
    kind: Kind,
    /// Sub-allocated: the block and range (null = dedicated).
    block: ?*Block = null,
    range: sys.RangeAllocator.Allocation = undefined,
    /// A `device` image the driver wanted dedicated (counted in image_stats).
    dedicated_image: bool = false,
    /// Persistent mapping for `.mapped`, empty otherwise.
    mapped: []u8 = &.{},
};

pub const Stats = struct { count: u32 = 0, bytes: u64 = 0 };

/// One shared VkDeviceMemory images are bound into at offsets.
pub const Block = struct {
    memory: vk.DeviceMemory,
    type_index: u32,
    ranges: sys.RangeAllocator,
};

pub const block_size: u64 = 64 << 20;
const max_per_block = 4096;

/// Image sub-allocation numbers.
pub const BlockStats = struct {
    blocks: u32 = 0,
    reserved: u64 = 0,
    images: u32 = 0,
    used: u64 = 0,
    /// Images the driver wanted dedicated (not in blocks).
    dedicated_images: u32 = 0,
};

gpa: std.mem.Allocator,
device: vk.DeviceProxy,
props: vk.PhysicalDeviceMemoryProperties,
/// VkDeviceMemory objects per kind (a block counts once, as `device`).
stats: std.EnumArray(Kind, Stats) = .initFill(.{}),
blocks: std.ArrayList(*Block) = .empty,
image_stats: BlockStats = .{},
lock: SpinLock = .{},

pub fn init(gpa: std.mem.Allocator, device: vk.DeviceProxy, props: vk.PhysicalDeviceMemoryProperties) Memory {
    return .{ .gpa = gpa, .device = device, .props = props };
}

pub fn deinit(self: *Memory) void {
    for (self.blocks.items) |b| {
        std.debug.assert(b.ranges.empty());
        self.releaseBlock(b);
    }
    self.blocks.deinit(self.gpa);
    for (std.enums.values(Kind)) |k| {
        const s = self.stats.get(k);
        if (s.count != 0) std.debug.panic("gpu.Memory: {d} {t} allocations ({d} bytes) leaked", .{ s.count, k, s.bytes });
    }
}

fn properties(kind: Kind) vk.MemoryPropertyFlags {
    return switch (kind) {
        .device, .dmabuf => .{ .device_local = true },
        .imported => .{},
        .mapped => .{ .device_local = true, .host_visible = true, .host_coherent = true },
    };
}

fn typeIndex(self: *const Memory, bits: u32, kind: Kind) u32 {
    const want: vk.Flags = @bitCast(properties(kind));
    for (self.props.memory_types[0..self.props.memory_type_count], 0..) |t, i| {
        const have: vk.Flags = @bitCast(t.property_flags);
        if (bits & (@as(u32, 1) << @intCast(i)) != 0 and have & want == want) return @intCast(i);
    }
    std.debug.panic("gpu.Memory: no memory type for {t} (bits {b})", .{ kind, bits });
}

/// Allocate and bind memory for `image`: a block range for `device` images the
/// driver doesn't want dedicated, a dedicated allocation otherwise.
pub fn image(self: *Memory, handle: vk.Image, kind: Kind) !Allocation {
    std.debug.assert(kind != .mapped); // images are never host-mapped; host image copy instead
    var ded_req: vk.MemoryDedicatedRequirements = .{ .prefers_dedicated_allocation = .false, .requires_dedicated_allocation = .false };
    var req2: vk.MemoryRequirements2 = .{ .p_next = &ded_req, .memory_requirements = undefined };
    self.device.getImageMemoryRequirements2(&.{ .image = handle }, &req2);
    const req = req2.memory_requirements;
    const dedicated = kind != .device or ded_req.prefers_dedicated_allocation == .true or ded_req.requires_dedicated_allocation == .true or req.size > block_size / 2;
    var a = if (dedicated) try self.allocate(req, kind, .{ .image = handle }, false) else try self.subAllocate(req);
    if (kind == .device and dedicated) {
        a.dedicated_image = true;
        self.lock.lock();
        self.image_stats.dedicated_images += 1;
        self.lock.unlock();
    }
    errdefer self.free(a);
    try self.device.bindImageMemory(handle, a.memory, a.offset);
    return a;
}

fn subAllocate(self: *Memory, req: vk.MemoryRequirements) !Allocation {
    const type_index = self.typeIndex(req.memory_type_bits, .device);
    self.lock.lock();
    defer self.lock.unlock();
    const b, const r = for (self.blocks.items) |b| {
        if (b.type_index != type_index) continue;
        if (b.ranges.alloc(req.size, req.alignment)) |r| break .{ b, r };
    } else blk: {
        const b = try self.gpa.create(Block);
        errdefer self.gpa.destroy(b);
        const memory = try self.device.allocateMemory(&.{ .allocation_size = block_size, .memory_type_index = type_index }, null);
        errdefer self.device.freeMemory(memory, null);
        b.* = .{ .memory = memory, .type_index = type_index, .ranges = try sys.RangeAllocator.init(self.gpa, block_size, max_per_block) };
        try self.blocks.append(self.gpa, b);
        const s = self.stats.getPtr(.device);
        s.count += 1;
        s.bytes += block_size;
        self.image_stats.blocks += 1;
        self.image_stats.reserved += block_size;
        break :blk .{ b, b.ranges.alloc(req.size, req.alignment).? };
    };
    self.image_stats.images += 1;
    self.image_stats.used += req.size;
    return .{ .memory = b.memory, .offset = r.offset, .size = req.size, .kind = .device, .block = b, .range = r };
}

/// Free an empty block's memory (lock held, or at deinit).
fn releaseBlock(self: *Memory, b: *Block) void {
    self.device.freeMemory(b.memory, null);
    b.ranges.deinit(self.gpa);
    const s = self.stats.getPtr(.device);
    s.count -= 1;
    s.bytes -= block_size;
    self.image_stats.blocks -= 1;
    self.image_stats.reserved -= block_size;
    self.gpa.destroy(b);
}

/// Allocate, bind and (for `.mapped`) map dedicated memory for `buffer`.
/// Buffers are device-addressable: `.mapped` (CPU-visible, persistently mapped) or
/// `.device` (GPU-only).
pub fn buffer(self: *Memory, handle: vk.Buffer, kind: Kind) !Allocation {
    std.debug.assert(kind == .mapped or kind == .device);
    const req = self.device.getBufferMemoryRequirements(handle);
    var a = try self.allocate(req, kind, .{ .buffer = handle }, true);
    errdefer self.free(a);
    try self.device.bindBufferMemory(handle, a.memory, 0);
    if (kind == .mapped) {
        const ptr = (try self.device.mapMemory(a.memory, 0, vk.WHOLE_SIZE, .{})).?;
        a.mapped = @as([*]u8, @ptrCast(ptr))[0..req.size];
    }
    return a;
}

/// Resizable BAR: the mapped kind must reach (nearly) all of VRAM, or megabuffers
/// and upload rings would exhaust a 256 MB BAR window. Required, like every other
/// device feature (no smaller-BAR path).
pub fn requireRebar(self: *const Memory) void {
    const want: vk.Flags = @bitCast(properties(.mapped));
    var vram: u64 = 0;
    var bar: u64 = 0;
    for (self.props.memory_heaps[0..self.props.memory_heap_count]) |h| if (h.flags.device_local) {
        vram = @max(vram, h.size);
    };
    for (self.props.memory_types[0..self.props.memory_type_count]) |t| {
        const have: vk.Flags = @bitCast(t.property_flags);
        if (have & want == want) bar = @max(bar, self.props.memory_heaps[t.heap_index].size);
    }
    if (bar < vram / 2) std.debug.panic("gpu: Resizable BAR is off (host-visible VRAM {d} MiB of {d} MiB): enable it in the firmware/driver", .{ bar >> 20, vram >> 20 });
}

fn allocate(self: *Memory, req: vk.MemoryRequirements, kind: Kind, dedicated: vk.MemoryDedicatedAllocateInfo, addressable: bool) !Allocation {
    var ded = dedicated;
    const flags: vk.MemoryAllocateFlagsInfo = .{ .flags = .{ .device_address = true }, .device_mask = 0 };
    const exp: vk.ExportMemoryAllocateInfo = .{ .handle_types = .{ .dma_buf_ext = true } };
    ded.p_next = switch (kind) {
        .device, .mapped => if (addressable) &flags else null,
        .dmabuf => &exp,
        .imported => unreachable,
    };
    const memory = try self.device.allocateMemory(&.{
        .p_next = &ded,
        .allocation_size = req.size,
        .memory_type_index = self.typeIndex(req.memory_type_bits, kind),
    }, null);

    self.lock.lock();
    defer self.lock.unlock();
    const s = self.stats.getPtr(kind);
    s.count += 1;
    s.bytes += req.size;
    return .{ .memory = memory, .size = req.size, .kind = kind };
}

pub fn free(self: *Memory, a: Allocation) void {
    if (a.block) |b| {
        self.lock.lock();
        defer self.lock.unlock();
        b.ranges.release(a.range);
        self.image_stats.images -= 1;
        self.image_stats.used -= a.size;
        // An empty block goes back to the driver unless it's the last of its type.
        if (b.ranges.empty()) {
            var same: usize = 0;
            for (self.blocks.items) |x| same += @intFromBool(x.type_index == b.type_index);
            if (same > 1) {
                for (self.blocks.items, 0..) |x, i| if (x == b) {
                    _ = self.blocks.swapRemove(i);
                    break;
                };
                self.releaseBlock(b);
            }
        }
        return;
    }
    self.device.freeMemory(a.memory, null); // also unmaps
    self.lock.lock();
    defer self.lock.unlock();
    if (a.dedicated_image) self.image_stats.dedicated_images -= 1;
    const s = self.stats.getPtr(a.kind);
    s.count -= 1;
    s.bytes -= a.size;
}

/// Bind an external dma-buf (`fd`, not consumed: dup'd for Vulkan) to `handle`.
pub fn importDmabuf(self: *Memory, handle: vk.Image, fd: std.posix.fd_t) !Allocation {
    const req = self.device.getImageMemoryRequirements(handle);
    var fd_props: vk.MemoryFdPropertiesKHR = .{ .memory_type_bits = 0 };
    try self.device.getMemoryFdPropertiesKHR(.{ .dma_buf_ext = true }, fd, &fd_props);
    const r = std.os.linux.fcntl(fd, std.os.linux.F.DUPFD_CLOEXEC, 3);
    if (std.os.linux.errno(r) != .SUCCESS) return error.DupFailed;
    const dup: std.posix.fd_t = @intCast(r);
    const import: vk.ImportMemoryFdInfoKHR = .{ .handle_type = .{ .dma_buf_ext = true }, .fd = dup }; // Vulkan owns `dup` on success
    const ded: vk.MemoryDedicatedAllocateInfo = .{ .p_next = &import, .image = handle };
    const memory = self.device.allocateMemory(&.{
        .p_next = &ded,
        .allocation_size = req.size,
        .memory_type_index = self.typeIndex(req.memory_type_bits & fd_props.memory_type_bits, .imported),
    }, null) catch |e| {
        _ = std.os.linux.close(dup);
        return e;
    };
    errdefer self.device.freeMemory(memory, null);
    try self.device.bindImageMemory(handle, memory, 0);
    self.lock.lock();
    defer self.lock.unlock();
    const s = self.stats.getPtr(.imported);
    s.count += 1;
    s.bytes += req.size;
    return .{ .memory = memory, .size = req.size, .kind = .imported };
}

/// New dma-buf fd for an allocation of kind `.dmabuf`. Caller owns it.
pub fn exportDmabuf(self: *const Memory, a: Allocation) !std.posix.fd_t {
    std.debug.assert(a.kind == .dmabuf);
    return self.device.getMemoryFdKHR(&.{ .memory = a.memory, .handle_type = .{ .dma_buf_ext = true } });
}
