//! nurnami-ctl — dev tooling built on the runtime libraries.
//!
//!   nurnami-ctl png <in.pam> <out.png>   convert a harness golden/actual to PNG
//!   nurnami-ctl diff <a.pam> <b.pam> <out.png> [tolerance]
//!                                   heat map of per-pixel max-channel deltas + stats
//!   nurnami-ctl device                   print what the gpu layer sees on this machine
//!   nurnami-ctl colors                   compositor color management + fp16/10-bit dmabuf
//!                                   formats it accepts (what the color pipeline needs)
//!   nurnami-ctl decode <file> <frame> <out.png>
//!                                   hardware-decode one frame (Vulkan Video on our
//!                                   device) and convert it with the YCbCr sampler
const std = @import("std");
const pix = @import("pix");
const gpu = @import("gpu");
const media = @import("media");
const vk = gpu.vk;
const wl = @import("wl");
const sys = @import("sys");

const Command = union(enum) {
    pub const about = "nurnami-ctl — dev tooling built on the runtime libraries";
    png: struct {
        pub const about = "convert a harness golden/actual (.pam) to PNG";
        pub const positional = .{ "in", "out" };
        in: [:0]const u8,
        out: [:0]const u8,
    },
    diff: struct {
        pub const about = "heat map of per-pixel max-channel deltas between two .pam + stats";
        pub const positional = .{ "a", "b", "out" };
        pub const help = .{ .tolerance = "per-channel tolerance (0..255)" };
        a: [:0]const u8,
        b: [:0]const u8,
        out: [:0]const u8,
        tolerance: u8 = 0,
    },
    device: struct {
        pub const about = "print what the gpu layer sees on this machine";
    },
    colors: struct {
        pub const about = "compositor color management + dmabuf formats it accepts";
    },
    shaders: struct {
        pub const about = "driver statistics (registers, memory, occupancy) of every runtime shader";
    },
    decode: struct {
        pub const about = "hardware-decode one frame and convert it with the YCbCr sampler";
        pub const positional = .{ "file", "frame", "out" };
        file: [:0]const u8,
        frame: u32,
        out: [:0]const u8,
    },
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const cmd = sys.cli.parseCommand(Command, try init.minimal.args.toSlice(init.arena.allocator())) orelse return sys.cli.exitCode();
    switch (cmd) {
        .png => |a| {
            const dir = std.Io.Dir.cwd();
            const bytes = try dir.readFileAlloc(io, a.in, gpa, .limited(1 << 28));
            defer gpa.free(bytes);
            const img = try pix.decodePam(gpa, bytes);
            defer img.free(gpa);
            const png = try media.still.encode(gpa, .{ .width = img.width, .height = img.height, .depth = 8, .data = img.data }, .png);
            defer gpa.free(png);
            try dir.writeFile(io, .{ .sub_path = a.out, .data = png });
        },
        .diff => |args| {
            const tol: u8 = args.tolerance;
            const dir = std.Io.Dir.cwd();
            const ab = try dir.readFileAlloc(io, args.a, gpa, .limited(1 << 28));
            defer gpa.free(ab);
            const bb = try dir.readFileAlloc(io, args.b, gpa, .limited(1 << 28));
            defer gpa.free(bb);
            const a = try pix.decodePam(gpa, ab);
            defer a.free(gpa);
            const b = try pix.decodePam(gpa, bb);
            defer b.free(gpa);
            if (a.width != b.width or a.height != b.height) return error.SizeMismatch;
            const heat = try pix.Rgba8.alloc(gpa, a.width, a.height);
            defer heat.free(gpa);
            var bad: usize = 0;
            var box = [4]u32{ a.width, a.height, 0, 0 };
            for (0..a.height) |y| for (0..a.width) |x| {
                const pa = a.at(@intCast(x), @intCast(y));
                const pb = b.at(@intCast(x), @intCast(y));
                const d = pix.delta(pa.*, pb.*);
                const g: u8 = pa[1] / 4; // dim context
                heat.at(@intCast(x), @intCast(y)).* = if (d > tol) .{ 255, 255 - d, 0, 255 } else .{ g, g, g, 255 };
                if (d > tol) {
                    bad += 1;
                    box = .{ @min(box[0], @as(u32, @intCast(x))), @min(box[1], @as(u32, @intCast(y))), @max(box[2], @as(u32, @intCast(x))), @max(box[3], @as(u32, @intCast(y))) };
                }
            };
            std.debug.print("{d} px over tolerance {d}; bbox ({d},{d})-({d},{d})\n", .{ bad, tol, box[0], box[1], box[2], box[3] });
            const png = try media.still.encode(gpa, .{ .width = heat.width, .height = heat.height, .depth = 8, .data = heat.data }, .png);
            defer gpa.free(png);
            try dir.writeFile(io, .{ .sub_path = args.out, .data = png });
        },
        .device => {
            var inst = try gpu.Instance.init(gpa, .{ .validation = false });
            defer inst.deinit(gpa);
            for (inst.usable, 0..) |p, i| {
                var ctx = try gpu.Context.init(gpa, &inst, p);
                defer ctx.deinit(gpa);
                std.debug.print("[{d}] ", .{i});
                report(&ctx);
            }
        },
        .colors => return colors(gpa),
        .decode => |a| try decode(gpa, io, a.file, a.frame, a.out),
        .shaders => try shaders(gpa),
    }
    return 0;
}

/// Create every embedded shader of `M` (pairs .vert with its .frag) on `ctx`; the
/// registry captures their statistics. Returns the handles to destroy.
fn createAll(comptime M: type, ctx: *const gpu.Context, heap: *const gpu.Heap, ycbcr: *const gpu.Ycbcr, out: *std.ArrayList(gpu.Shader.Ref), gpa: std.mem.Allocator) !void {
    inline for (M.all) |S| switch (@as(gpu.Shader.Stage, S.stage)) {
        .compute => try out.append(gpa, if (comptime std.mem.eql(u8, S.name, "yuv_to_rgba.comp"))
            try gpu.Shader.createWith(ctx, S, .{ .ycbcr = ycbcr, .heap_stride = @intCast(heap.stride) })
        else
            try gpu.Shader.create(ctx, S)),
        .vertex => {
            const stem = S.name[0 .. S.name.len - ".vert".len];
            const g = try gpu.Shader.createGraphics(ctx, S, @field(M, stem ++ ".frag"));
            try out.appendSlice(gpa, &.{ g.vs, g.fs });
        },
        .fragment => {},
    };
}

fn shaders(gpa: std.mem.Allocator) !void {
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var ycbcr: gpu.Ycbcr = undefined;
    try ycbcr.init(ctx, .{ .format = .g8_b8r8_2plane_420_unorm, .model = .bt709, .full_range = false, .x_chroma = .midpoint, .y_chroma = .midpoint });
    defer ycbcr.deinit(ctx);
    var handles: std.ArrayList(gpu.Shader.Ref) = .empty;
    defer handles.deinit(gpa);
    defer for (handles.items) |h| gpu.Shader.destroy(ctx, h);
    try createAll(gpu.spirv, ctx, &heap, &ycbcr, &handles, gpa);
    try createAll(media.spirv, ctx, &heap, &ycbcr, &handles, gpa);

    const all = try ctx.resources.shaders(gpa);
    defer gpa.free(all);
    std.debug.print("{s}\n", .{ctx.name()});
    for (all) |e| {
        std.debug.print("\n{s}  ({t}, subgroup {d}", .{ e.info.name, e.info.stage, e.subgroup_size });
        if (e.warpsByRegisters()) |w| std.debug.print(", {d}/48 warps by registers = {d:.0}% occupancy", .{ w, @as(f32, @floatFromInt(w)) * 100 / 48 });
        std.debug.print(")\n", .{});
        for (e.stats[0..e.n_stats]) |*s| std.debug.print("  {s:<32} {d}\n", .{ s.label(), s.value });
    }
}

fn report(ctx: *const gpu.Context) void {
    const name = ctx.name();
    std.debug.print(
        \\device        {s}
        \\drm render    {x}  primary {x}
        \\queues        main {d}  compute {d}  video decode {d}  optical flow {d}
        \\heap          image desc {d} B  sampler desc {d} B  push data {d} B
        \\
    , .{
        name,                              ctx.drm_render,                       ctx.drm_primary,
        ctx.main.family,                   ctx.compute.family,                   ctx.video_decode.family,
        ctx.optical_flow.family,           ctx.heap_props.image_descriptor_size, ctx.heap_props.sampler_descriptor_size,
        ctx.heap_props.max_push_data_size,
    });
}

fn decode(gpa: std.mem.Allocator, io: std.Io, path: []const u8, want: u32, out_path: []const u8) !void {
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var dev = try media.Device.init(ctx);
    defer dev.deinit();
    const d = try media.Decoder.open(gpa, &dev, path);
    defer d.close();
    var conv = media.Converter.init(gpa, ctx);
    defer conv.deinit();

    var n: u32 = 0;
    while (try d.next()) |f| : (n += 1) {
        defer d.release(f);
        if (n != want) continue;
        std.debug.print("frame {d}: {d}x{d} pts {d} ns, {t} {s} range, {d}-bit, image {t}\n", .{ n, f.width, f.height, f.pts_ns, f.color.matrix, if (f.color.full_range) "full" else "limited", f.color.bit_depth, f.surface.image.format });
        const target_id = try ctx.resources.createImage(ctx, "ctl: target", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = f.width, .height = f.height }, .usage = .{ .storage = true } });
        defer ctx.resources.destroy(ctx, .image, target_id);
        const target = ctx.resources.get(.image, target_id);
        const dst = try heap.image(ctx, .storage, target.handle, target.format);
        defer heap.release(dst);
        const cmd = try rec.begin(ctx);
        heap.bind(cmd);
        const sync = try conv.record(cmd, &heap, f, dst);
        const v = try rec.submit(ctx, &.{sync.wait}, &.{sync.signal});
        // Submitted: on any failure from here the GPU may still read the
        // frame and the images; wait for it before the defers release them.
        errdefer ctx.device.deviceWaitIdle() catch {};
        conv.submitted(f);
        try rec.wait(ctx, v);
        const img = try pix.Rgba8.alloc(gpa, f.width, f.height);
        defer img.free(gpa);
        try target.readback(ctx, img.data);
        const png = try media.still.encode(gpa, .{ .width = img.width, .height = img.height, .depth = 8, .data = img.data }, .png);
        defer gpa.free(png);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = png });
        return;
    }
    return error.FrameMissing;
}

fn colors(gpa: std.mem.Allocator) !u8 {
    const c = wl.c;
    var d: wl.Display = undefined;
    try d.init(gpa);
    defer d.deinit(gpa);
    const caps = d.color;
    const Named = struct { v: u32, n: []const u8 };
    const groups = [_]struct { title: []const u8, set: u32, items: []const Named }{
        .{ .title = "features", .set = caps.features, .items = &.{
            .{ .v = c.WP_COLOR_MANAGER_V1_FEATURE_ICC_V2_V4, .n = "icc" },
            .{ .v = c.WP_COLOR_MANAGER_V1_FEATURE_PARAMETRIC, .n = "parametric" },
            .{ .v = c.WP_COLOR_MANAGER_V1_FEATURE_SET_PRIMARIES, .n = "set_primaries" },
            .{ .v = c.WP_COLOR_MANAGER_V1_FEATURE_SET_TF_POWER, .n = "set_tf_power" },
            .{ .v = c.WP_COLOR_MANAGER_V1_FEATURE_SET_LUMINANCES, .n = "set_luminances" },
            .{ .v = c.WP_COLOR_MANAGER_V1_FEATURE_SET_MASTERING_DISPLAY_PRIMARIES, .n = "set_mastering_display_primaries" },
            .{ .v = c.WP_COLOR_MANAGER_V1_FEATURE_EXTENDED_TARGET_VOLUME, .n = "extended_target_volume" },
            .{ .v = c.WP_COLOR_MANAGER_V1_FEATURE_WINDOWS_SCRGB, .n = "windows_scrgb" },
        } },
        .{ .title = "transfer functions", .set = caps.tfs, .items = &.{
            .{ .v = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_BT1886, .n = "bt1886" },
            .{ .v = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22, .n = "gamma22" },
            .{ .v = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA28, .n = "gamma28" },
            .{ .v = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR, .n = "ext_linear" },
            .{ .v = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_SRGB, .n = "srgb" },
            .{ .v = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ, .n = "st2084_pq" },
            .{ .v = c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_HLG, .n = "hlg" },
        } },
        .{ .title = "primaries", .set = caps.primaries, .items = &.{
            .{ .v = c.WP_COLOR_MANAGER_V1_PRIMARIES_SRGB, .n = "srgb" },
            .{ .v = c.WP_COLOR_MANAGER_V1_PRIMARIES_BT2020, .n = "bt2020" },
            .{ .v = c.WP_COLOR_MANAGER_V1_PRIMARIES_DISPLAY_P3, .n = "display_p3" },
            .{ .v = c.WP_COLOR_MANAGER_V1_PRIMARIES_ADOBE_RGB, .n = "adobe_rgb" },
        } },
        .{ .title = "intents", .set = caps.intents, .items = &.{
            .{ .v = c.WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL, .n = "perceptual" },
            .{ .v = c.WP_COLOR_MANAGER_V1_RENDER_INTENT_RELATIVE, .n = "relative" },
            .{ .v = c.WP_COLOR_MANAGER_V1_RENDER_INTENT_ABSOLUTE, .n = "absolute" },
        } },
    };
    for (groups) |g| {
        std.debug.print("{s}:", .{g.title});
        for (g.items) |it| if (wl.Display.ColorCaps.has(g.set, it.v)) std.debug.print(" {s}", .{it.n});
        std.debug.print("\n", .{});
    }
    for (@import("formats").pixels) |f| {
        var n: usize = 0;
        for (d.dmabuf.formats.items) |fm| {
            if (fm.format == f.drm and fm.device == d.dmabuf.main_device) n += 1;
        }
        std.debug.print("dmabuf {s} ({t}): {d} modifiers on the main device\n", .{ f.name, f.vk, n });
    }
    return 0;
}
