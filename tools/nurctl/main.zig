//! nurctl — dev tooling built on the runtime libraries.
//!
//!   nurctl png <in.pam> <out.png>   convert a harness golden/actual to PNG
//!   nurctl diff <a.pam> <b.pam> <out.png> [tolerance]
//!                                   heat map of per-pixel max-channel deltas + stats
//!   nurctl device                   print what the gpu layer sees on this machine
//!   nurctl decode <file> <frame> <out.png>
//!                                   hardware-decode one frame (Vulkan Video on our
//!                                   device) and convert it with the YCbCr sampler
const std = @import("std");
const pix = @import("pix");
const gpu = @import("gpu");
const media = @import("media");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return usage();
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "png") and args.len == 4) {
        const dir = std.Io.Dir.cwd();
        const bytes = try dir.readFileAlloc(io, args[2], gpa, .limited(1 << 28));
        defer gpa.free(bytes);
        const img = try pix.decodePam(gpa, bytes);
        defer img.free(gpa);
        const png = try pix.encodePng(gpa, img);
        defer gpa.free(png);
        try dir.writeFile(io, .{ .sub_path = args[3], .data = png });
        return 0;
    }
    if (std.mem.eql(u8, cmd, "diff") and (args.len == 5 or args.len == 6)) {
        const tol: u8 = if (args.len == 6) try std.fmt.parseInt(u8, args[5], 10) else 0;
        const dir = std.Io.Dir.cwd();
        const ab = try dir.readFileAlloc(io, args[2], gpa, .limited(1 << 28));
        defer gpa.free(ab);
        const bb = try dir.readFileAlloc(io, args[3], gpa, .limited(1 << 28));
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
            var d: u8 = 0;
            for (0..4) |ch| d = @max(d, @max(pa[ch], pb[ch]) - @min(pa[ch], pb[ch]));
            const g: u8 = pa[1] / 4; // dim context
            heat.at(@intCast(x), @intCast(y)).* = if (d > tol) .{ 255, 255 - d, 0, 255 } else .{ g, g, g, 255 };
            if (d > tol) {
                bad += 1;
                box = .{ @min(box[0], @as(u32, @intCast(x))), @min(box[1], @as(u32, @intCast(y))), @max(box[2], @as(u32, @intCast(x))), @max(box[3], @as(u32, @intCast(y))) };
            }
        };
        std.debug.print("{d} px over tolerance {d}; bbox ({d},{d})-({d},{d})\n", .{ bad, tol, box[0], box[1], box[2], box[3] });
        const png = try pix.encodePng(gpa, heat);
        defer gpa.free(png);
        try dir.writeFile(io, .{ .sub_path = args[4], .data = png });
        return 0;
    }
    if (std.mem.eql(u8, cmd, "decode") and args.len == 5) {
        const want = try std.fmt.parseInt(u32, args[3], 10);
        try decode(gpa, io, args[2], want, args[4]);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "device")) {
        var inst = try gpu.Instance.init(gpa, .{ .validation = false });
        defer inst.deinit(gpa);
        for (inst.usable, 0..) |p, i| {
            var ctx = try gpu.Context.init(gpa, &inst, p);
            defer ctx.deinit(gpa);
            std.debug.print("[{d}] ", .{i});
            report(&ctx);
        }
        return 0;
    }
    return usage();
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
            name,                               ctx.drm_render,                       ctx.drm_primary,
            ctx.main.family,                    ctx.compute.family,                   ctx.video_decode.family,
            ctx.optical_flow.family,            ctx.heap_props.image_descriptor_size, ctx.heap_props.sampler_descriptor_size,
            ctx.heap_props.max_push_data_size,
        });
}

fn decode(gpa: std.mem.Allocator, io: std.Io, path: []const u8, want: u32, out_path: []const u8) !void {
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try gpu.Recorder.init(ctx, ctx.main);
    defer rec.deinit(ctx);
    var heap = try gpu.Heap.init(ctx);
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
        var target = try gpu.Image.init(ctx, .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = f.width, .height = f.height }, .usage = .{ .storage = true } });
        defer target.deinit(ctx);
        const dst = try heap.image(ctx, .storage, target.handle, target.format);
        defer heap.release(gpa, dst);
        const cmd = try rec.begin(ctx);
        heap.bind(cmd);
        const sync = try conv.record(cmd, &heap, f, dst);
        const v = try rec.submit(ctx, &.{sync.wait}, &.{sync.signal});
        conv.submitted(f);
        try rec.wait(ctx, v);
        const img = try pix.Rgba8.alloc(gpa, f.width, f.height);
        defer img.free(gpa);
        try target.readback(ctx, img.data);
        const png = try pix.encodePng(gpa, img);
        defer gpa.free(png);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = png });
        return;
    }
    return error.FrameMissing;
}

fn usage() u8 {
    std.debug.print("usage: nurctl png <in.pam> <out.png> | nurctl device | nurctl decode <file> <frame> <out.png>\n", .{});
    return 2;
}
