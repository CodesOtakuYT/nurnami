//! Y'CbCr ↔ RGB on the GPU — the one place for both directions.
//!
//!   to RGB:   any Y'CbCr image through a hardware YCbCr sampler (chroma
//!             reconstruction, range expansion and the matrix in the texture unit),
//!             one conversion + shader per configuration, created on first use and
//!             cached (`toRgbConfig`, `recordToRgb`). Decoded video, camera frames…
//!   from RGB: one parametric shader (`recordFromRgb`): input/output transfer,
//!             matrix, range and bit depth from `gpu.color` — NV12 or P010 planes for
//!             the video encoder, from screen captures or our own linear renders.
//!
//! Per device; thread-safe (decode threads convert too). Callers own the frame
//! protocols around these (e.g. FFmpeg's AVVkFrame locking in media.Converter).
const ColorConvert = @This();
const std = @import("std");
const vk = @import("vulkan");
const spirv = @import("spirv");
const sys = @import("sys");
const Context = @import("Context.zig");
const Heap = @import("Heap.zig");
const Shader = @import("Shader.zig");
const Ycbcr = @import("Ycbcr.zig");
const color = @import("color.zig");

pub const max_configs = 8;

pub const Config = struct {
    ycbcr: Ycbcr,
    shader: Shader.Ref,
    /// Heap slots a descriptor of this conversion takes.
    slots: u32,
};

ctx: *const Context,
gpa: std.mem.Allocator,
configs: [max_configs]*Config = undefined,
count: usize = 0,
from_rgb: ?Shader.Ref = null,
lock: sys.SpinLock = .{},

pub fn init(gpa: std.mem.Allocator, ctx: *const Context) ColorConvert {
    return .{ .ctx = ctx, .gpa = gpa };
}

pub fn deinit(self: *ColorConvert) void {
    for (self.configs[0..self.count]) |cfg| {
        Shader.destroy(self.ctx, cfg.shader);
        cfg.ycbcr.deinit(self.ctx);
        self.gpa.destroy(cfg);
    }
    if (self.from_rgb) |sh| Shader.destroy(self.ctx, sh);
}

/// The conversion for `desc` on images with `usage`/`flags` (cached).
pub fn toRgbConfig(self: *ColorConvert, heap: *const Heap, desc: Ycbcr.Desc, usage: vk.ImageUsageFlags, flags: vk.ImageCreateFlags) !*Config {
    self.lock.lock();
    defer self.lock.unlock();
    for (self.configs[0..self.count]) |cfg| if (std.meta.eql(cfg.ycbcr.desc, desc)) return cfg;
    std.debug.assert(self.count < max_configs);
    const cfg = try self.gpa.create(Config);
    errdefer self.gpa.destroy(cfg);
    try cfg.ycbcr.init(self.ctx, desc);
    cfg.slots = try Ycbcr.descriptorCount(self.ctx, desc.format, usage, flags);
    cfg.shader = try Shader.createWith(self.ctx, spirv.@"yuv_to_rgba.comp", .{ .ycbcr = &cfg.ycbcr, .heap_stride = @intCast(heap.stride) });
    self.configs[self.count] = cfg;
    self.count += 1;
    return cfg;
}

/// Record Y'CbCr (the YCbCr descriptor at `yuv_slot`, made with `cfg`) → RGBA
/// storage image at `dst`, `size` visible texels. Heap bound; the caller orders it
/// after the source's writes.
pub fn recordToRgb(cmd: vk.CommandBufferProxy, cfg: *const Config, yuv_slot: Heap.Index, size: [2]u32, dst: Heap.Index) void {
    Shader.bindCompute(cmd, cfg.shader);
    const Push = extern struct { yuv_slot: u32, size: [2]u32, dst: u32 };
    Heap.push(cmd, &Push{ .yuv_slot = @intFromEnum(yuv_slot), .size = size, .dst = @intFromEnum(dst) });
    cmd.dispatch((size[0] + 15) / 16, (size[1] + 7) / 8, 1);
}

pub const FromRgb = struct {
    /// What the RGB source holds (its transfer; linear sources are normalized to
    /// `luminance`).
    in: color.Transfer,
    /// The Y'CbCr signal: transfer, matrix, range, depth.
    out: color.Transfer,
    yuv: color.Yuv,
    luminance: color.Luminance = color.Luminance.sdr,
};

/// The UNORM view formats of the two planes for `depth` (8: NV12 R8/RG8; 10: P010 in
/// the high bits of R16/RG16).
pub fn planeFormats(depth: u8) [2]vk.Format {
    return if (depth == 8) .{ .r8_unorm, .r8g8_unorm } else .{ .r16_unorm, .r16g16_unorm };
}

/// Record RGB (sampled `src`) → Y'CbCr planes (storage views `y_plane`, `uv_plane`
/// in `planeFormats(p.yuv.depth)`), `size` texels. Heap bound.
pub fn recordFromRgb(self: *ColorConvert, cmd: vk.CommandBufferProxy, src: Heap.Index, y_plane: Heap.Index, uv_plane: Heap.Index, size: [2]u32, p: FromRgb) !void {
    std.debug.assert(p.yuv.depth == 8 or p.yuv.depth == 10);
    const sh = blk: {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.from_rgb == null) self.from_rgb = try Shader.create(self.ctx, spirv.@"rgb_to_yuv.comp");
        break :blk self.from_rgb.?;
    };
    Shader.bindCompute(cmd, sh);
    const k = p.yuv.matrix.coefficients();
    const Push = extern struct { size: [2]u32, src: u32, y: u32, uv: u32, kr: f32, kb: f32, full: u32, depth: u32, out_scale: f32, in_tf: u32, out_tf: u32, lmin: f32, lmax: f32 };
    Heap.push(cmd, &Push{
        .size = size,
        .src = @intFromEnum(src),
        .y = @intFromEnum(y_plane),
        .uv = @intFromEnum(uv_plane),
        .kr = k.kr,
        .kb = k.kb,
        .full = @intFromBool(p.yuv.range == .full),
        .depth = p.yuv.depth,
        // 8-bit codes in R8: /255; 10-bit P010 codes sit in the top bits of R16.
        .out_scale = if (p.yuv.depth == 8) 1.0 / 255.0 else 64.0 / 65535.0,
        .in_tf = @intFromEnum(p.in),
        .out_tf = @intFromEnum(p.out),
        .lmin = p.luminance.min,
        .lmax = p.luminance.max,
    });
    cmd.dispatch((size[0] / 2 + 15) / 16, (size[1] / 2 + 7) / 8, 1);
}

test "RGB → Y'CbCr codes: BT.709 limited 8-bit (NV12) and BT.2020 limited 10-bit (P010)" {
    const gpa = std.testing.allocator;
    const root = @import("root.zig");
    var single: root.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try root.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var cc = ColorConvert.init(gpa, ctx);
    defer cc.deinit();

    const Case = struct { rgb: [3]u8, m: color.Matrix, depth: u8 };
    const cases = [_]Case{
        .{ .rgb = .{ 255, 255, 255 }, .m = .bt709, .depth = 8 },
        .{ .rgb = .{ 0, 0, 0 }, .m = .bt709, .depth = 8 },
        .{ .rgb = .{ 255, 0, 0 }, .m = .bt709, .depth = 8 },
        .{ .rgb = .{ 0, 255, 0 }, .m = .bt709, .depth = 8 },
        .{ .rgb = .{ 0, 0, 255 }, .m = .bt2020, .depth = 10 },
        .{ .rgb = .{ 128, 64, 200 }, .m = .bt2020, .depth = 10 },
    };
    for (cases) |cs| {
        // 4×4 source of one color (sRGB-encoded values, kept encoded: gamma22 → gamma22).
        const src_id = try ctx.resources.createImage(ctx, "gpu: src", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = 4, .height = 4 }, .usage = .{ .sampled = true } });
        defer ctx.resources.destroy(ctx, .image, src_id);
        const src = ctx.resources.get(.image, src_id);
        var px: [16 * 4]u8 = undefined;
        for (0..16) |i| px[i * 4 ..][0..4].* = .{ cs.rgb[0], cs.rgb[1], cs.rgb[2], 255 };
        try src.upload(ctx, &px);
        const fmt: vk.Format = if (cs.depth == 8) .g8_b8r8_2plane_420_unorm else .g10x6_b10x6r10x6_2plane_420_unorm_3pack16;
        const dst_id = try ctx.resources.createImage(ctx, "gpu: dst", .{ .format = fmt, .extent = .{ .width = 4, .height = 4 }, .usage = .{ .storage = true, .transfer_src = true }, .flags = .{ .mutable_format = true, .extended_usage = true }, .tiling = .device });
        defer ctx.resources.destroy(ctx, .image, dst_id);
        const dst = ctx.resources.get(.image, dst_id);
        const pf = planeFormats(cs.depth);
        const s_i = try heap.image(ctx, .sampled, src.handle, src.format);
        defer heap.release(gpa, s_i);
        const y_i = try heap.plane(ctx, .storage, dst.handle, pf[0], 0);
        defer heap.release(gpa, y_i);
        const uv_i = try heap.plane(ctx, .storage, dst.handle, pf[1], 1);
        defer heap.release(gpa, uv_i);
        const bpp: u64 = if (cs.depth == 8) 1 else 2;
        const out_id = try ctx.resources.createBuffer(ctx, "gpu: out", 16 * bpp + 4 * 2 * bpp);
        defer ctx.resources.destroy(ctx, .buffer, out_id);
        const out = ctx.resources.get(.buffer, out_id);

        const cmd = try rec.begin(ctx);
        dst.initBarrier(cmd, root.Scope.compute_write);
        heap.bind(cmd);
        try cc.recordFromRgb(cmd, s_i, y_i, uv_i, .{ 4, 4 }, .{ .in = .gamma22, .out = .gamma22, .yuv = .{ .matrix = cs.m, .range = .limited, .depth = cs.depth } });
        root.barrier(cmd, root.Scope.compute_write, .{ .stage = .{ .copy = true }, .access = .{ .transfer_read = true } });
        const ob, const oo = root.Arena.bufferOf(out.range_);
        const sub = struct {
            fn f(aspect: vk.ImageAspectFlags) vk.ImageSubresourceLayers {
                return .{ .aspect_mask = aspect, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 };
            }
        }.f;
        cmd.copyImageToBuffer(dst.handle, root.Image.layout, ob, &.{
            .{ .buffer_offset = oo, .buffer_row_length = 0, .buffer_image_height = 0, .image_subresource = sub(.{ .plane_0 = true }), .image_offset = .{ .x = 0, .y = 0, .z = 0 }, .image_extent = .{ .width = 4, .height = 4, .depth = 1 } },
            .{ .buffer_offset = oo + 16 * bpp, .buffer_row_length = 0, .buffer_image_height = 0, .image_subresource = sub(.{ .plane_1 = true }), .image_offset = .{ .x = 0, .y = 0, .z = 0 }, .image_extent = .{ .width = 2, .height = 2, .depth = 1 } },
        });
        try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));

        // Reference: Y' = Kr R + Kg G + Kb B on the encoded values; limited range.
        const k = cs.m.coefficients();
        const r: f64 = @as(f64, @floatFromInt(cs.rgb[0])) / 255;
        const g: f64 = @as(f64, @floatFromInt(cs.rgb[1])) / 255;
        const b: f64 = @as(f64, @floatFromInt(cs.rgb[2])) / 255;
        const yv = k.kr * r + (1 - k.kr - k.kb) * g + k.kb * b;
        const scale: f64 = @floatFromInt(@as(u32, 1) << @intCast(cs.depth - 8));
        const want_y = @round((16 + 219 * yv) * scale);
        const want_cb = @round((128 + 224 * (b - yv) / (2 * (1 - k.kb))) * scale);
        const want_cr = @round((128 + 224 * (r - yv) / (2 * (1 - k.kr))) * scale);
        const code = struct {
            fn at(bytes: []const u8, i: usize, depth: u8) f64 {
                if (depth == 8) return @floatFromInt(bytes[i]);
                return @floatFromInt(std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little) >> 6); // P010: top 10 bits
            }
        }.at;
        const m = out.mapped;
        for (0..16) |i| try std.testing.expectApproxEqAbs(want_y, code(m, i, cs.depth), 1);
        const uv = m[16 * bpp ..];
        for (0..4) |i| {
            try std.testing.expectApproxEqAbs(want_cb, code(uv, i * 2, cs.depth), 1);
            try std.testing.expectApproxEqAbs(want_cr, code(uv, i * 2 + 1, cs.depth), 1);
        }
    }
}
