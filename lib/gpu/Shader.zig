//! Shader objects (VK_EXT_shader_object) over the descriptor heap: no pipelines,
//! no pipeline layouts. Every shader is created here and registered in
//! `ctx.shaders` (name, stage, statistics). Graphics state is fully dynamic; `defaultGraphicsState`
//! sets the baseline every draw starts from.
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Ycbcr = @import("Ycbcr.zig");
const Resources = @import("Resources.zig");
const Shaders = @import("Shaders.zig");

pub const Stage = enum { compute, vertex, fragment };

fn flags(stage: Stage) vk.ShaderStageFlags {
    return switch (stage) {
        .compute => .{ .compute = true },
        .vertex => .{ .vertex = true },
        .fragment => .{ .fragment = true },
    };
}

pub const Options = struct {
    /// Map the shader's combined sampler at (set 0, binding 0) to the resource-heap
    /// slot whose index is the u32 at push-data offset 0, sampled with this embedded
    /// YCbCr sampler. See Ycbcr.zig for why this is the only mapping we use.
    ycbcr: ?*const Ycbcr = null,
    /// Bytes per heap slot (Heap.stride) — required with `ycbcr`.
    heap_stride: u32 = 0,
};

/// A live shader: its registry id (ownership, destroy) and handle (binding).
pub const Ref = struct { id: Resources.ShaderId, handle: vk.ShaderEXT };

/// Register `handle`: driver statistics are captured now and kept with it.
fn register(ctx: *const Context, handle: vk.ShaderEXT, info: Shaders.Info) !Ref {
    var e: Shaders.Entry = .{ .handle = handle, .info = info };
    Shaders.capture(ctx, &e) catch |err| std.log.scoped(.gpu).err("shader statistics for '{s}': {t}", .{ info.name, err });
    return .{ .id = try ctx.resources.add(.shader, info.name, e), .handle = handle };
}

/// A compute shader. `Code`: a shader type from a generated `spirv` module (name,
/// stage, code).
pub fn create(ctx: *const Context, comptime Code: type) !Ref {
    return createWith(ctx, Code, .{});
}

pub fn createWith(ctx: *const Context, comptime Code: type, opts: Options) !Ref {
    comptime std.debug.assert(Code.stage == .compute);
    const sh = try createOne(ctx, .compute, Code.code, opts);
    errdefer ctx.device.destroyShaderEXT(sh, null);
    return register(ctx, sh, .{ .name = Code.name, .stage = .compute, .code = Code.code, .ycbcr = opts.ycbcr, .heap_stride = opts.heap_stride });
}

pub const Graphics = struct { vs: Ref, fs: Ref };

/// A vertex + fragment pair (linked through `next_stage`; registered together so
/// their statistics come from one pipeline).
pub fn createGraphics(ctx: *const Context, comptime V: type, comptime F: type) !Graphics {
    comptime std.debug.assert(V.stage == .vertex and F.stage == .fragment);
    // Each handle is ours to destroy until registered; then the registry's.
    const vs = try createOne(ctx, .vertex, V.code, .{});
    var vs_owned = true;
    errdefer if (vs_owned) ctx.device.destroyShaderEXT(vs, null);
    const fs = try createOne(ctx, .fragment, F.code, .{});
    errdefer ctx.device.destroyShaderEXT(fs, null);
    const v = try register(ctx, vs, .{ .name = V.name, .stage = .vertex, .code = V.code, .partner = F.code });
    vs_owned = false;
    errdefer ctx.resources.destroy(ctx, .shader, v.id);
    return .{ .vs = v, .fs = try register(ctx, fs, .{ .name = F.name, .stage = .fragment, .code = F.code, .partner = V.code }) };
}

pub fn mapping(opts: Options, out: *vk.DescriptorSetAndBindingMappingEXT) ?vk.ShaderDescriptorSetAndBindingMappingInfoEXT {
    const y = opts.ycbcr orelse return null;
    std.debug.assert(opts.heap_stride != 0);
    out.* = .{
        .descriptor_set = 0,
        .first_binding = 0,
        .binding_count = 1,
        .resource_mask = .{ .combined_sampled_image_ext = true },
        .source = .heap_with_push_index_ext,
        .source_data = .{ .push_index = .{
            .heap_offset = 0,
            .push_offset = 0,
            .heap_index_stride = opts.heap_stride,
            .heap_array_stride = 0,
            .p_embedded_sampler = &y.sampler,
            .use_combined_image_sampler_index = .false,
            .sampler_heap_offset = 0,
            .sampler_push_offset = 0,
            .sampler_heap_index_stride = 0,
            .sampler_heap_array_stride = 0,
        } },
    };
    return .{ .mapping_count = 1, .p_mappings = @ptrCast(out) };
}

fn createOne(ctx: *const Context, stage: Stage, spirv: []align(4) const u8, opts: Options) !vk.ShaderEXT {
    var m: vk.DescriptorSetAndBindingMappingEXT = undefined;
    const info = mapping(opts, &m);
    var out: [1]vk.ShaderEXT = undefined;
    _ = try ctx.device.createShadersEXT(&.{.{
        .p_next = if (info) |*i| i else null,
        .flags = .{ .descriptor_heap_ext = true },
        .stage = flags(stage),
        .next_stage = if (stage == .vertex) .{ .fragment = true } else .{},
        .code_type = .spirv_ext,
        .code_size = spirv.len,
        .p_code = spirv.ptr,
        .p_name = "main",
    }}, null, &out);
    return out[0];
}

pub fn flagsOf(stage: Stage) vk.ShaderStageFlags {
    return flags(stage);
}

pub fn destroy(ctx: *const Context, s: Ref) void {
    ctx.resources.destroy(ctx, .shader, s.id);
}

pub fn bindCompute(cmd: vk.CommandBufferProxy, s: Ref) void {
    cmd.bindShadersEXT(&.{.{ .compute = true }}, &.{s.handle});
}

pub fn bindGraphics(cmd: vk.CommandBufferProxy, g: Graphics) void {
    cmd.bindShadersEXT(&.{ .{ .vertex = true }, .{ .fragment = true } }, &.{ g.vs.handle, g.fs.handle });
}

/// Baseline dynamic state for drawing into `area` of the current render target
/// (viewport = scissor = area): no vertex input (vertex pulling via device
/// addresses), triangle list, no culling/depth/blend… set what differs after.
pub fn defaultGraphicsState(cmd: vk.CommandBufferProxy, area: vk.Rect2D) void {
    const vp: vk.Viewport = .{
        .x = @floatFromInt(area.offset.x),
        .y = @floatFromInt(area.offset.y),
        .width = @floatFromInt(area.extent.width),
        .height = @floatFromInt(area.extent.height),
        .min_depth = 0,
        .max_depth = 1,
    };
    const sc = area;
    cmd.setViewportWithCount(&.{vp});
    cmd.setScissorWithCount(&.{sc});
    cmd.setVertexInputEXT(&.{}, &.{});
    cmd.setPrimitiveTopology(.triangle_list);
    cmd.setPrimitiveRestartEnable(.false);
    cmd.setRasterizerDiscardEnable(.false);
    cmd.setPolygonModeEXT(.fill);
    cmd.setRasterizationSamplesEXT(.{ .@"1" = true });
    const mask: [1]vk.SampleMask = .{0xffffffff};
    cmd.setSampleMaskEXT(.{ .@"1" = true }, &mask);
    cmd.setAlphaToCoverageEnableEXT(.false);
    cmd.setCullMode(.{});
    cmd.setFrontFace(.counter_clockwise);
    cmd.setDepthTestEnable(.false);
    cmd.setDepthWriteEnable(.false);
    cmd.setDepthBiasEnable(.false);
    cmd.setStencilTestEnable(.false);
    cmd.setColorBlendEnableEXT(0, &.{.false});
    cmd.setColorBlendEquationEXT(0, &.{.{
        .src_color_blend_factor = .one,
        .dst_color_blend_factor = .one_minus_src_alpha,
        .color_blend_op = .add,
        .src_alpha_blend_factor = .one,
        .dst_alpha_blend_factor = .one_minus_src_alpha,
        .alpha_blend_op = .add,
    }});
    cmd.setColorWriteMaskEXT(0, &.{.{ .r = true, .g = true, .b = true, .a = true }});
}
