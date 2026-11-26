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
//! Every allocation is currently dedicated (one VkDeviceMemory per resource) — the
//! NVIDIA-preferred path for images and the only legal one for exported dmabufs.
//! Sub-allocation for small buffers can be added here without touching callers.
//! Thread-safe: worker threads (video decode) allocate too; bookkeeping is under a
//! spinlock, the Vulkan calls themselves are thread-safe.
const Memory = @This();
const std = @import("std");
const vk = @import("vulkan");
const SpinLock = @import("sys").SpinLock;

pub const Kind = enum { device, mapped, dmabuf, imported };

pub const Allocation = struct {
    memory: vk.DeviceMemory,
    size: u64,
    kind: Kind,
    /// Persistent mapping for `.mapped`, empty otherwise.
    mapped: []u8 = &.{},
};

pub const Stats = struct { count: u32 = 0, bytes: u64 = 0 };

device: vk.DeviceProxy,
props: vk.PhysicalDeviceMemoryProperties,
stats: std.EnumArray(Kind, Stats) = .initFill(.{}),
lock: SpinLock = .{},

pub fn init(device: vk.DeviceProxy, props: vk.PhysicalDeviceMemoryProperties) Memory {
    return .{ .device = device, .props = props };
}

pub fn deinit(self: *Memory) void {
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

/// Allocate and bind dedicated memory for `image`.
pub fn image(self: *Memory, handle: vk.Image, kind: Kind) !Allocation {
    std.debug.assert(kind != .mapped); // images are never host-mapped; host image copy instead
    const req = self.device.getImageMemoryRequirements(handle);
    const a = try self.allocate(req, kind, .{ .image = handle }, false);
    errdefer self.free(a);
    try self.device.bindImageMemory(handle, a.memory, 0);
    return a;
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
    self.device.freeMemory(a.memory, null); // also unmaps
    self.lock.lock();
    defer self.lock.unlock();
    const s = self.stats.getPtr(a.kind);
    s.count -= 1;
    s.bytes -= a.size;
}

/// Bind an external dma-buf (`fd`, not consumed: dup'd for Vulkan) to `handle`.
pub fn importDmabuf(self: *Memory, handle: vk.Image, fd: std.posix.fd_t) !Allocation {
    const req = self.device.getImageMemoryRequirements(handle);
    var fd_props: vk.MemoryFdPropertiesKHR = .{ .memory_type_bits = 0 };
    try self.device.getMemoryFdPropertiesKHR(.{ .dma_buf_ext = true }, fd, &fd_props);
    const dup: std.posix.fd_t = @intCast(std.os.linux.fcntl(fd, std.os.linux.F.DUPFD_CLOEXEC, 3));
    const import: vk.ImportMemoryFdInfoKHR = .{ .handle_type = .{ .dma_buf_ext = true }, .fd = dup }; // Vulkan owns `dup` on success
    const ded: vk.MemoryDedicatedAllocateInfo = .{ .p_next = &import, .image = handle };
    const memory = try self.device.allocateMemory(&.{
        .p_next = &ded,
        .allocation_size = req.size,
        .memory_type_index = self.typeIndex(req.memory_type_bits & fd_props.memory_type_bits, .imported),
    }, null);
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
