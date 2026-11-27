//! What a shader is (name, stage, code) and what the
//! driver made of it (VK_KHR_pipeline_executable_properties: registers, shared and
//! local memory, spills, instruction counts — whatever the driver reports).
//!
//! Shader objects have no statistics query, so the same SPIR-V (with the same
//! descriptor mapping) is compiled once more into a throwaway pipeline with
//! CAPTURE_STATISTICS, read, and destroyed. Machine code for a pipeline and a shader
//! object can differ slightly; this is the driver's best equivalent.
//!
//! Statistics are computed when a shader is created (gpu.Shader), and kept with it
//! in the registry (`ctx.resources`, kind `.shader`).
const Shaders = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Shader = @import("Shader.zig");
const Ycbcr = @import("Ycbcr.zig");
const log = std.log.scoped(.gpu);

pub const max_stats = 16;

pub const Stat = struct {
    name: [48]u8 = @splat(0),
    name_len: u8 = 0,
    value: f64 = 0,

    pub fn label(s: *const Stat) []const u8 {
        return s.name[0..s.name_len];
    }
};

pub const Info = struct {
    name: []const u8,
    stage: Shader.Stage,
    code: []align(4) const u8,
    /// Graphics: the other stage of the pair (a pipeline needs both).
    partner: ?[]align(4) const u8 = null,
    ycbcr: ?*const Ycbcr = null,
    heap_stride: u32 = 0,
};

pub const Entry = struct {
    handle: vk.ShaderEXT,
    info: Info,
    subgroup_size: u32 = 0,
    stats: [max_stats]Stat = undefined,
    n_stats: u8 = 0,

    pub fn get(e: *const Entry, name: []const u8) ?f64 {
        for (e.stats[0..e.n_stats]) |*s| if (std.ascii.eqlIgnoreCase(s.label(), name)) return s.value;
        return null;
    }

    /// Resident warps per SM as limited by registers alone, on this GPU class
    /// (GA10x, compute capability 8.6: 64K registers, 48 warps, 256-register
    /// allocation granularity per warp) — null if the driver gave no register count.
    pub fn warpsByRegisters(e: *const Entry) ?u32 {
        const regs = e.get("Register Count") orelse return null;
        const per_warp = std.mem.alignForward(u32, @as(u32, @intFromFloat(regs)) * 32, 256);
        if (per_warp == 0) return 48;
        return @min(48, 65536 / per_warp);
    }
};

/// Compile `e.info` into a statistics-capturing pipeline, keep the executable of
/// `e.info.stage`.
pub fn capture(ctx: *const Context, e: *Entry) !void {
    const info = e.info;
    var flags2: vk.PipelineCreateFlags2CreateInfo = .{ .flags = .{ .capture_statistics_khr = true, .descriptor_heap_ext = true } };
    var m: vk.DescriptorSetAndBindingMappingEXT = undefined;
    var map_info = Shader.mapping(.{ .ycbcr = info.ycbcr, .heap_stride = info.heap_stride }, &m);
    var pipeline: vk.Pipeline = .null;
    switch (info.stage) {
        .compute => {
            const ci: vk.ComputePipelineCreateInfo = .{
                .p_next = &flags2,
                .flags = .{},
                .stage = .{ .p_next = if (map_info) |*mi| mi else null, .stage = .{ .compute = true }, .module = .null, .p_name = "main", .p_specialization_info = null },
                .layout = .null,
                .base_pipeline_handle = .null,
                .base_pipeline_index = -1,
            };
            // SPIR-V inline (maintenance5): a module chained into the stage.
            var mod: vk.ShaderModuleCreateInfo = .{ .code_size = info.code.len, .p_code = @ptrCast(info.code.ptr) };
            var c = ci;
            if (map_info) |*mi| mi.p_next = &mod else c.stage.p_next = &mod;
            _ = try ctx.device.createComputePipelines(.null, &.{c}, null, @ptrCast(&pipeline));
        },
        .vertex, .fragment => {
            const vs_code = if (info.stage == .vertex) info.code else info.partner.?;
            const fs_code = if (info.stage == .fragment) info.code else info.partner.?;
            var vmod: vk.ShaderModuleCreateInfo = .{ .code_size = vs_code.len, .p_code = @ptrCast(vs_code.ptr) };
            var fmod: vk.ShaderModuleCreateInfo = .{ .code_size = fs_code.len, .p_code = @ptrCast(fs_code.ptr) };
            const stages = [_]vk.PipelineShaderStageCreateInfo{
                .{ .p_next = &vmod, .stage = .{ .vertex = true }, .module = .null, .p_name = "main", .p_specialization_info = null },
                .{ .p_next = &fmod, .stage = .{ .fragment = true }, .module = .null, .p_name = "main", .p_specialization_info = null },
            };
            const fmt: vk.Format = .r16g16b16a16_sfloat;
            var rendering: vk.PipelineRenderingCreateInfo = .{ .p_next = &flags2, .view_mask = 0, .color_attachment_count = 1, .p_color_attachment_formats = @ptrCast(&fmt), .depth_attachment_format = .undefined, .stencil_attachment_format = .undefined };
            const vi: vk.PipelineVertexInputStateCreateInfo = .{};
            const ia: vk.PipelineInputAssemblyStateCreateInfo = .{ .topology = .triangle_list, .primitive_restart_enable = .false };
            const vp: vk.PipelineViewportStateCreateInfo = .{ .viewport_count = 1, .scissor_count = 1 };
            const rs: vk.PipelineRasterizationStateCreateInfo = .{ .depth_clamp_enable = .false, .rasterizer_discard_enable = .false, .polygon_mode = .fill, .cull_mode = .{}, .front_face = .counter_clockwise, .depth_bias_enable = .false, .depth_bias_constant_factor = 0, .depth_bias_clamp = 0, .depth_bias_slope_factor = 0, .line_width = 1 };
            const ms: vk.PipelineMultisampleStateCreateInfo = .{ .rasterization_samples = .{ .@"1" = true }, .sample_shading_enable = .false, .min_sample_shading = 0, .alpha_to_coverage_enable = .false, .alpha_to_one_enable = .false };
            const att: vk.PipelineColorBlendAttachmentState = .{ .blend_enable = .true, .src_color_blend_factor = .one, .dst_color_blend_factor = .one_minus_src_alpha, .color_blend_op = .add, .src_alpha_blend_factor = .one, .dst_alpha_blend_factor = .one_minus_src_alpha, .alpha_blend_op = .add, .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true } };
            const cb: vk.PipelineColorBlendStateCreateInfo = .{ .logic_op_enable = .false, .logic_op = .copy, .attachment_count = 1, .p_attachments = @ptrCast(&att), .blend_constants = .{ 0, 0, 0, 0 } };
            const dyn_states = [_]vk.DynamicState{ .viewport, .scissor };
            const dyn: vk.PipelineDynamicStateCreateInfo = .{ .dynamic_state_count = dyn_states.len, .p_dynamic_states = &dyn_states };
            const gi: vk.GraphicsPipelineCreateInfo = .{
                .p_next = &rendering,
                .stage_count = stages.len,
                .p_stages = &stages,
                .p_vertex_input_state = &vi,
                .p_input_assembly_state = &ia,
                .p_viewport_state = &vp,
                .p_rasterization_state = &rs,
                .p_multisample_state = &ms,
                .p_color_blend_state = &cb,
                .p_dynamic_state = &dyn,
                .layout = .null,
                .render_pass = .null,
                .subpass = 0,
                .base_pipeline_handle = .null,
                .base_pipeline_index = -1,
            };
            _ = try ctx.device.createGraphicsPipelines(.null, &.{gi}, null, @ptrCast(&pipeline));
        },
    }
    defer ctx.device.destroyPipeline(pipeline, null);

    var props: [4]vk.PipelineExecutablePropertiesKHR = @splat(.{ .stages = .{}, .name = undefined, .description = undefined, .subgroup_size = 0 });
    var n: u32 = props.len;
    _ = try ctx.device.getPipelineExecutablePropertiesKHR(&.{ .pipeline = pipeline }, &n, &props);
    const want = Shader.flagsOf(info.stage);
    for (props[0..n], 0..) |p, i| {
        if (!p.stages.contains(want)) continue;
        e.subgroup_size = p.subgroup_size;
        var stats: [max_stats]vk.PipelineExecutableStatisticKHR = @splat(.{ .name = undefined, .description = undefined, .format = .uint64_khr, .value = .{ .u_64 = 0 } });
        var ns: u32 = stats.len;
        _ = try ctx.device.getPipelineExecutableStatisticsKHR(&.{ .pipeline = pipeline, .executable_index = @intCast(i) }, &ns, &stats);
        for (stats[0..ns]) |st| {
            var out: Stat = .{};
            const nm = std.mem.sliceTo(&st.name, 0);
            const len = @min(nm.len, out.name.len);
            @memcpy(out.name[0..len], nm[0..len]);
            out.name_len = @intCast(len);
            out.value = switch (st.format) {
                .bool32_khr => @floatFromInt(@intFromEnum(st.value.b_32)),
                .int64_khr => @floatFromInt(st.value.i_64),
                // NVIDIA sets bit 36 of "Local Memory Size" on every executable
                // (2^36 with no local memory, 2^36 + 128 for a 128-byte spilled
                // array): the size is the low 32 bits.
                .uint64_khr => @floatFromInt(if (std.mem.eql(u8, nm, "Local Memory Size")) st.value.u_64 & 0xffff_ffff else st.value.u_64),
                .float64_khr => st.value.f_64,
                _ => 0,
            };
            e.stats[e.n_stats] = out;
            e.n_stats += 1;
        }
        return;
    }
}
