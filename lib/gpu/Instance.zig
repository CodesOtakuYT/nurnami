//! Vulkan instance: loader, validation, and the list of usable GPUs.
//!
//! A GPU is usable iff it supports *everything* in features.zig (extensions, features,
//! queue capabilities). There is no fallback tier: unusable GPUs are reported and
//! ignored. Any number of usable GPUs may exist; each gets its own `Context`.
const Instance = @This();
const std = @import("std");
const log = std.log.scoped(.gpu);
const builtin = @import("builtin");
const vk = @import("vulkan");
const features = @import("features.zig");

pub extern fn vkGetInstanceProcAddr(instance: ?vk.Instance, name: [*:0]const u8) vk.PfnVoidFunction;

vkb: vk.BaseWrapper,
vki: *vk.InstanceWrapper,
proxy: vk.InstanceProxy,
messenger: vk.DebugUtilsMessengerEXT,
/// Physical devices meeting every requirement, in enumeration order.
usable: []vk.PhysicalDevice,

pub const Options = struct {
    validation: bool = builtin.mode == .debug,
};

pub fn init(gpa: std.mem.Allocator, opts: Options) !Instance {
    const vkb = vk.BaseWrapper.load(vkGetInstanceProcAddr);
    const layers: []const [*:0]const u8 = if (opts.validation) &.{"VK_LAYER_KHRONOS_validation"} else &.{};
    const exts: []const [*:0]const u8 = if (opts.validation) &.{ vk.instance_extensions.ext_debug_utils.name, vk.instance_extensions.ext_validation_features.name } else &.{};
    // Debug builds also run synchronization validation: barriers and semaphore waits
    // name exact stages/accesses (gpu.Scope), so a too-narrow one must be caught.
    const sync_validation = [_]vk.ValidationFeatureEnableEXT{.synchronization_validation_ext};
    const validation_features: vk.ValidationFeaturesEXT = .{
        .p_next = &messenger_info,
        .enabled_validation_feature_count = sync_validation.len,
        .p_enabled_validation_features = &sync_validation,
    };
    const handle = try vkb.createInstance(&.{
        .p_next = if (opts.validation) &validation_features else null,
        .p_application_info = &.{
            .p_application_name = "nurnami",
            .application_version = 0,
            .p_engine_name = "nurnami",
            .engine_version = 0,
            .api_version = @bitCast(vk.API_VERSION_1_4),
        },
        .enabled_layer_count = @intCast(layers.len),
        .pp_enabled_layer_names = layers.ptr,
        .enabled_extension_count = @intCast(exts.len),
        .pp_enabled_extension_names = exts.ptr,
    }, null);

    const vki = try gpa.create(vk.InstanceWrapper);
    vki.* = vk.InstanceWrapper.load(handle, vkb.dispatch.vkGetInstanceProcAddr.?);
    const proxy = vk.InstanceProxy.init(handle, vki);
    errdefer proxy.destroyInstance(null);

    var self: Instance = .{
        .vkb = vkb,
        .vki = vki,
        .proxy = proxy,
        .messenger = if (opts.validation) try proxy.createDebugUtilsMessengerEXT(&messenger_info, null) else .null,
        .usable = &.{},
    };

    const all = try proxy.enumeratePhysicalDevicesAlloc(gpa);
    defer gpa.free(all);
    var usable: std.ArrayList(vk.PhysicalDevice) = .empty;
    for (all) |p| {
        const name_buf = proxy.getPhysicalDeviceProperties(p).device_name;
        const name = std.mem.sliceTo(&name_buf, 0);
        if (try self.unmet(gpa, p)) |why| {
            log.info("skipping {s}: missing {s}", .{ name, why });
            continue;
        }
        try usable.append(gpa, p);
    }
    if (usable.items.len == 0) std.debug.panic("gpu: no GPU meets the requirements in features.zig", .{});
    self.usable = try usable.toOwnedSlice(gpa);
    return self;
}

pub fn deinit(self: *Instance, gpa: std.mem.Allocator) void {
    gpa.free(self.usable);
    if (self.messenger != .null) self.proxy.destroyDebugUtilsMessengerEXT(self.messenger, null);
    self.proxy.destroyInstance(null);
    gpa.destroy(self.vki);
}

/// First unmet requirement of `p`, or null if it is usable.
fn unmet(self: *const Instance, gpa: std.mem.Allocator, p: vk.PhysicalDevice) !?[]const u8 {
    const props = self.proxy.getPhysicalDeviceProperties(p);
    if (@as(u32, @bitCast(props.api_version)) < @as(u32, @bitCast(vk.API_VERSION_1_4))) return "Vulkan 1.4";

    const exts = try self.proxy.enumerateDeviceExtensionPropertiesAlloc(p, null, gpa);
    defer gpa.free(exts);
    for (features.extensions) |want| {
        const w = std.mem.span(want);
        for (exts) |e| {
            if (std.mem.eql(u8, std.mem.sliceTo(&e.extension_name, 0), w)) break;
        } else return w;
    }

    var have = features.Features.empty();
    self.proxy.getPhysicalDeviceFeatures2(p, have.chain());
    const required: features.Features = .{};
    if (required.missing(&have)) |m| return m;

    const fams = try self.proxy.getPhysicalDeviceQueueFamilyPropertiesAlloc(p, gpa);
    defer gpa.free(fams);
    for (features.queue_roles) |role| {
        if (features.findFamily(fams, role.want, role.avoid) == null) return role.name;
    }
    return null;
}

/// Validation errors raised by third-party code we drive but don't control. Each entry
/// is a specific VUID with the reason; everything else stays fatal.
const known_external = [_]struct { vuid: []const u8, why: []const u8 }{
    // FFmpeg 9.1 vulkan_decode.c: on COINCIDE-only profiles without
    // SEPARATE_REFERENCE_IMAGES (NVIDIA 620 H.264/HEVC/AV1) it deliberately keeps
    // per-frame reference images ("layered DPB capability; continuing"); the driver
    // supports it, the spec VUID doesn't. Not expressible through AVVkFrame.
    .{ .vuid = "VUID-VkVideoBeginCodingInfoKHR-flags-07244", .why = "FFmpeg COINCIDE DPB on NVIDIA" },
};

var known_reported: [known_external.len]std.atomic.Value(bool) = @splat(.init(false));

/// Validation goes to stderr (stdout is the zig test-runner protocol). Errors are fatal.
const messenger_info: vk.DebugUtilsMessengerCreateInfoEXT = .{
    .message_severity = .{ .warning_ext = true, .error_ext = true },
    .message_type = .{ .general_ext = true, .validation_ext = true, .performance_ext = true },
    .pfn_user_callback = onValidation,
};

fn onValidation(
    severity: vk.DebugUtilsMessageSeverityFlagsEXT,
    _: vk.DebugUtilsMessageTypeFlagsEXT,
    data: ?*const vk.DebugUtilsMessengerCallbackDataEXT,
    _: ?*anyopaque,
) callconv(vk.vulkan_call_conv) vk.Bool32 {
    const msg = if (data) |d| d.p_message orelse "?" else "?";
    const id: []const u8 = if (data) |d| (if (d.p_message_id_name) |n| std.mem.span(n) else "") else "";
    for (&known_external, &known_reported) |k, *reported| if (std.mem.eql(u8, id, k.vuid)) {
        // Report once per process; it recurs every decode submit.
        if (!reported.swap(true, .monotonic)) log.info("known external validation message (once; {s}): {s}", .{ k.why, id });
        return .false;
    };
    if (severity.error_ext) std.debug.panic("vulkan validation: {s}", .{msg});
    log.err("validation: {s}", .{msg});
    return .false;
}
