//! The single place that declares what nurnami requires from the device.
//! No optional paths: anything listed here is asserted at init.
const std = @import("std");
const vk = @import("vulkan");

pub const extensions = [_][*:0]const u8{
    vk.device_extensions.khr_unified_image_layouts.name,
    vk.device_extensions.ext_memory_budget.name,
    vk.device_extensions.khr_pipeline_executable_properties.name,
    vk.device_extensions.khr_internally_synchronized_queues.name,
    vk.device_extensions.ext_descriptor_heap.name,
    vk.device_extensions.khr_shader_untyped_pointers.name,
    vk.device_extensions.ext_shader_object.name,
    vk.device_extensions.khr_cooperative_matrix.name,
    vk.device_extensions.nv_cooperative_matrix_2.name,
    vk.device_extensions.khr_shader_bfloat_16.name,
    vk.device_extensions.nv_optical_flow.name,
    vk.device_extensions.ext_shader_atomic_float.name,
    vk.device_extensions.khr_external_memory_fd.name,
    vk.device_extensions.ext_external_memory_dma_buf.name,
    // Imported dmabufs (screencast frames) are acquired from their producer's queue.
    vk.device_extensions.ext_queue_family_foreign.name,
    vk.device_extensions.ext_image_drm_format_modifier.name,
    vk.device_extensions.ext_physical_device_drm.name,
    vk.device_extensions.khr_external_semaphore_fd.name,
    vk.device_extensions.khr_video_queue.name,
    vk.device_extensions.khr_video_decode_queue.name,
    vk.device_extensions.khr_video_decode_h_264.name,
    vk.device_extensions.khr_video_decode_h_265.name,
    vk.device_extensions.khr_video_decode_av_1.name,
    vk.device_extensions.khr_video_maintenance_1.name,
    // Encode (Ampere: H.264/HEVC; AV1 encode is Ada+).
    vk.device_extensions.khr_video_encode_queue.name,
    vk.device_extensions.khr_video_encode_h_264.name,
    vk.device_extensions.khr_video_encode_h_265.name,
};

/// Every feature struct we enable. Field order is the pNext chain order.
pub const Features = struct {
    core: vk.PhysicalDeviceFeatures2 = .{ .features = .{
        .shader_int_64 = .true,
        .shader_int_16 = .true,
        .shader_float_64 = .true,
        // Write BGRA dmabufs and other formats from compute without format qualifiers.
        .shader_storage_image_write_without_format = .true,
        .shader_storage_image_read_without_format = .true,
    } },
    v11: vk.PhysicalDeviceVulkan11Features = .{
        .storage_buffer_16_bit_access = .true,
        .shader_draw_parameters = .true,
        .sampler_ycbcr_conversion = .true,
    },
    v12: vk.PhysicalDeviceVulkan12Features = .{
        .buffer_device_address = .true,
        .timeline_semaphore = .true,
        // Frame capture resets its timestamp queries from the CPU (gpu.Trace).
        .host_query_reset = .true,
        .vulkan_memory_model = .true,
        .vulkan_memory_model_device_scope = .true,
        .shader_float_16 = .true,
        .shader_int_8 = .true,
        .storage_buffer_8_bit_access = .true,
        .scalar_block_layout = .true,
        .runtime_descriptor_array = .true,
        // gpu.Quads: each instance may sample a different texture in one draw.
        .shader_sampled_image_array_non_uniform_indexing = .true,
    },
    v13: vk.PhysicalDeviceVulkan13Features = .{
        .dynamic_rendering = .true,
        .synchronization_2 = .true,
        .maintenance_4 = .true,
        .subgroup_size_control = .true,
        .compute_full_subgroups = .true,
    },
    v14: vk.PhysicalDeviceVulkan14Features = .{
        .host_image_copy = .true,
        .maintenance_5 = .true,
        .maintenance_6 = .true,
        .push_descriptor = .true,
    },
    unified_layouts: vk.PhysicalDeviceUnifiedImageLayoutsFeaturesKHR = .{
        .unified_image_layouts = .true,
        .unified_image_layouts_video = .true,
    },
    /// Any thread may submit to any queue (FFmpeg's decode threads, audio, …) with
    /// no app-side queue locks.
    sync_queues: vk.PhysicalDeviceInternallySynchronizedQueuesFeaturesKHR = .{ .internally_synchronized_queues = .true },
    descriptor_heap: vk.PhysicalDeviceDescriptorHeapFeaturesEXT = .{ .descriptor_heap = .true },
    untyped_pointers: vk.PhysicalDeviceShaderUntypedPointersFeaturesKHR = .{ .shader_untyped_pointers = .true },
    shader_object: vk.PhysicalDeviceShaderObjectFeaturesEXT = .{ .shader_object = .true },
    executable_properties: vk.PhysicalDevicePipelineExecutablePropertiesFeaturesKHR = .{ .pipeline_executable_info = .true },
    coopmat: vk.PhysicalDeviceCooperativeMatrixFeaturesKHR = .{ .cooperative_matrix = .true },
    coopmat2: vk.PhysicalDeviceCooperativeMatrix2FeaturesNV = .{
        .cooperative_matrix_workgroup_scope = .true,
        .cooperative_matrix_flexible_dimensions = .true,
        .cooperative_matrix_reductions = .true,
        .cooperative_matrix_conversions = .true,
        .cooperative_matrix_per_element_operations = .true,
        .cooperative_matrix_tensor_addressing = .true,
        .cooperative_matrix_block_loads = .true,
    },
    bf16: vk.PhysicalDeviceShaderBfloat16FeaturesKHR = .{
        .shader_b_float_16_type = .true,
        .shader_b_float_16_cooperative_matrix = .true,
    },
    optical_flow: vk.PhysicalDeviceOpticalFlowFeaturesNV = .{ .optical_flow = .true },
    /// Float atomic add on buffers (softmax splatting accumulates colors).
    atomic_float: vk.PhysicalDeviceShaderAtomicFloatFeaturesEXT = .{ .shader_buffer_float_32_atomic_add = .true },
    video_maintenance1: vk.PhysicalDeviceVideoMaintenance1FeaturesKHR = .{ .video_maintenance_1 = .true },

    /// All-false copy with the same chain, for querying.
    pub fn empty() Features {
        var f: Features = undefined;
        inline for (@typeInfo(Features).@"struct".field_names) |name| {
            @field(f, name) = if (@TypeOf(@field(f, name)) == vk.PhysicalDeviceFeatures2) .{ .features = .{} } else .{};
        }
        return f;
    }

    /// Link the pNext chain in field order. `self` must not move afterwards.
    pub fn chain(self: *Features) *vk.PhysicalDeviceFeatures2 {
        const names = @typeInfo(Features).@"struct".field_names;
        inline for (names, 0..) |name, i| {
            @field(self, name).p_next = if (i + 1 < names.len) @ptrCast(&@field(self, names[i + 1])) else null;
        }
        return &self.core;
    }

    /// Name of the first required feature `have` lacks, or null if all are present.
    pub fn missing(required: *const Features, have: *const Features) ?[]const u8 {
        inline for (@typeInfo(Features).@"struct".field_names) |name| {
            const R = @TypeOf(@field(required, name));
            const m = if (R == vk.PhysicalDeviceFeatures2)
                firstMissing(vk.PhysicalDeviceFeatures, &required.core.features, &have.core.features, "core")
            else
                firstMissing(R, &@field(required, name), &@field(have, name), name);
            if (m) |x| return x;
        }
        return null;
    }

    fn firstMissing(comptime T: type, req: *const T, have: *const T, comptime group: []const u8) ?[]const u8 {
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types) |name, ty| {
            if (ty == vk.Bool32 and @field(req, name) == .true and @field(have, name) != .true) return group ++ "." ++ name;
        }
        return null;
    }
};

/// Queue roles every usable GPU must provide. `Context` creates one queue per role
/// (sharing a family where roles land on the same one).
pub const QueueRole = struct { name: []const u8, want: vk.QueueFlags, avoid: vk.QueueFlags = .{} };

pub const queue_roles = [_]QueueRole{
    .{ .name = "main (graphics+compute) queue", .want = .{ .graphics = true, .compute = true } },
    .{ .name = "async compute queue", .want = .{ .compute = true }, .avoid = .{ .graphics = true } },
    .{ .name = "video decode queue", .want = .{ .video_decode_khr = true } },
    .{ .name = "video encode queue", .want = .{ .video_encode_khr = true } },
    .{ .name = "optical flow queue", .want = .{ .optical_flow_nv = true } },
};

pub fn findFamily(fams: []const vk.QueueFamilyProperties, want: vk.QueueFlags, avoid: vk.QueueFlags) ?u32 {
    const w: vk.Flags = @bitCast(want);
    const a: vk.Flags = @bitCast(avoid);
    for (fams, 0..) |f, i| {
        const have: vk.Flags = @bitCast(f.queue_flags);
        if (have & w == w and have & a == 0) return @intCast(i);
    }
    return null;
}
