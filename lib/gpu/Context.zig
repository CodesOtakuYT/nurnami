//! One logical device on one usable GPU (see Instance.usable): queues, memory, DRM
//! identity. Any number may exist (one per GPU, or several on one GPU). Headless:
//! presentation goes through dmabuf export in the `present` layer.
const Context = @This();
const std = @import("std");
const vk = @import("vulkan");
const features = @import("features.zig");
const Instance = @import("Instance.zig");
const Memory = @import("Memory.zig");
const Retire = @import("Retire.zig");
const Arena = @import("Arena.zig");
const Resources = @import("Resources.zig");


pub const Queue = struct {
    family: u32,
    handle: vk.Queue,
};

instance: vk.InstanceProxy,
vkd: *vk.DeviceWrapper,
device: vk.DeviceProxy,
physical: vk.PhysicalDevice,
props: vk.PhysicalDeviceProperties,
/// All device memory goes through here. Pointer so `*const Context` users can allocate.
memory: *Memory,
/// The one removal queue (resources freed when the GPU passes a timeline point).
retire: *Retire,
/// Megabuffers: every gpu.Buffer is a range of one of these.
arena: *Arena,
/// Every image and buffer, by id (gpu.Resources).
resources: *Resources,


/// graphics + compute + transfer
main: Queue,
/// async compute, distinct family from `main`
compute: Queue,
video_decode: Queue,
video_encode: Queue,
optical_flow: Queue,
/// DRM nodes of this GPU as dev_t, to match against compositor dmabuf feedback.
drm_primary: u64,
drm_render: u64,
heap_props: vk.PhysicalDeviceDescriptorHeapPropertiesEXT,
/// The exact feature chain the device was created with (for libraries that must
/// know it, e.g. FFmpeg's AVVulkanDeviceContext). Pointer: the chain is self-referential.
enabled: *features.Features,

/// `physical` must come from `inst.usable`.
pub fn init(gpa: std.mem.Allocator, inst: *const Instance, physical: vk.PhysicalDevice) !Context {
    std.debug.assert(std.mem.indexOfScalar(vk.PhysicalDevice, inst.usable, physical) != null);
    var self: Context = undefined;
    self.instance = inst.proxy;
    self.physical = physical;
    self.props = self.instance.getPhysicalDeviceProperties(physical);

    var drm: vk.PhysicalDeviceDrmPropertiesEXT = .{ .has_primary = .false, .has_render = .false, .primary_major = 0, .primary_minor = 0, .render_major = 0, .render_minor = 0 };
    self.heap_props = std.mem.zeroInit(vk.PhysicalDeviceDescriptorHeapPropertiesEXT, .{ .p_next = &drm });
    var props2: vk.PhysicalDeviceProperties2 = .{ .p_next = &self.heap_props, .properties = undefined };
    self.instance.getPhysicalDeviceProperties2(physical, &props2);
    self.drm_primary = makedev(drm.primary_major, drm.primary_minor);
    self.drm_render = makedev(drm.render_major, drm.render_minor);

    const qfams = try self.instance.getPhysicalDeviceQueueFamilyPropertiesAlloc(physical, gpa);
    defer gpa.free(qfams);
    var fams: [features.queue_roles.len]u32 = undefined;
    for (features.queue_roles, &fams) |role, *f| f.* = features.findFamily(qfams, role.want, role.avoid).?;

    const prio = [_]f32{1.0};
    var qcis: [features.queue_roles.len]vk.DeviceQueueCreateInfo = undefined;
    var nq: u32 = 0;
    for (fams) |fam| {
        for (qcis[0..nq]) |q| {
            if (q.queue_family_index == fam) break;
        } else {
            qcis[nq] = .{ .flags = .{ .internally_synchronized_khr = true }, .queue_family_index = fam, .queue_count = 1, .p_queue_priorities = &prio };
            nq += 1;
        }
    }

    self.enabled = try gpa.create(features.Features);
    self.enabled.* = .{};
    const device = try self.instance.createDevice(physical, &.{
        .p_next = self.enabled.chain(),
        .queue_create_info_count = nq,
        .p_queue_create_infos = &qcis,
        .enabled_extension_count = features.extensions.len,
        .pp_enabled_extension_names = &features.extensions,
    }, null);

    self.vkd = try gpa.create(vk.DeviceWrapper);
    self.vkd.* = vk.DeviceWrapper.load(device, self.instance.wrapper.dispatch.vkGetDeviceProcAddr.?);
    // Every command we record is observed (counters; frame capture on demand).
    try @import("Trace.zig").install(self.vkd, device, self.props.limits.timestamp_period);
    self.device = vk.DeviceProxy.init(device, self.vkd);
    self.retire = try gpa.create(Retire);
    self.retire.* = Retire.init(gpa);
    self.memory = try gpa.create(Memory);
    self.memory.* = Memory.init(gpa, self.device, self.instance.getPhysicalDeviceMemoryProperties(physical));
    self.memory.requireRebar();
    self.arena = try gpa.create(Arena);
    self.arena.* = Arena.init(gpa);
    self.resources = try gpa.create(Resources);
    self.resources.* = Resources.init(gpa);


    self.main = self.queue(fams[0]);
    self.compute = self.queue(fams[1]);
    self.video_decode = self.queue(fams[2]);
    self.video_encode = self.queue(fams[3]);
    self.optical_flow = self.queue(fams[4]);
    return self;
}

/// One snapshot of everything the context owns (debug overlay, logs).
pub const Stats = struct {
    memory: std.EnumArray(Memory.Kind, Memory.Stats),
    /// Device-local VRAM: what this process uses vs what the driver budgets for it
    /// (VK_EXT_memory_budget; other processes' use is in the budget).
    vram_usage: u64,
    vram_budget: u64,
    vram_size: u64,
    images: Memory.BlockStats,
    arena: std.EnumArray(Arena.Class, Arena.ClassStats),
    resources: Resources.Counts,
    retire_pending: usize,
};

pub fn stats(self: *const Context) Stats {
    var budget: vk.PhysicalDeviceMemoryBudgetPropertiesEXT = .{ .heap_budget = @splat(0), .heap_usage = @splat(0) };
    var props2: vk.PhysicalDeviceMemoryProperties2 = .{ .p_next = &budget, .memory_properties = undefined };
    self.instance.getPhysicalDeviceMemoryProperties2(self.physical, &props2);
    const mp = props2.memory_properties;
    var usage: u64 = 0;
    var bud: u64 = 0;
    var size: u64 = 0;
    for (mp.memory_heaps[0..mp.memory_heap_count], 0..) |h, i| if (h.flags.device_local) {
        usage += budget.heap_usage[i];
        bud += budget.heap_budget[i];
        size += h.size;
    };
    self.memory.lock.lock();
    const mem = self.memory.stats;
    const img = self.memory.image_stats;
    self.memory.lock.unlock();
    return .{
        .memory = mem,
        .vram_usage = usage,
        .vram_budget = bud,
        .vram_size = size,
        .images = img,
        .arena = self.arena.stats(),
        .resources = self.resources.counts(),
        .retire_pending = self.retire.pending(),
    };
}

pub fn deinit(self: *Context, gpa: std.mem.Allocator) void {
    self.retire.drain(self); // may free buffers (arena ranges)
    gpa.destroy(self.retire);
    self.resources.deinit(self); // reports leaks
    gpa.destroy(self.resources);


    self.arena.deinit(self);
    gpa.destroy(self.arena);
    self.memory.deinit();
    gpa.destroy(self.memory);
    @import("Trace.zig").uninstall(self.vkd, self.device.handle);
    self.device.destroyDevice(null);
    gpa.destroy(self.vkd);
    gpa.destroy(self.enabled);
}

pub fn name(self: *const Context) []const u8 {
    return std.mem.sliceTo(&self.props.device_name, 0);
}

/// glibc dev_t encoding (what wl_array dev_t payloads carry).
fn makedev(major: i64, minor: i64) u64 {
    const ma: u64 = @intCast(major);
    const mi: u64 = @intCast(minor);
    return ((ma & 0xfffff000) << 32) | ((ma & 0xfff) << 8) | ((mi & 0xffffff00) << 12) | (mi & 0xff);
}

fn queue(self: *Context, family: u32) Queue {
    return .{ .family = family, .handle = self.device.getDeviceQueue2(&.{ .flags = .{ .internally_synchronized_khr = true }, .queue_family_index = family, .queue_index = 0 }) };
}
