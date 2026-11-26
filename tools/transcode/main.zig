//! nurnami-transcode — GPU transcode: Vulkan Video decode → GPU copy → Vulkan Video
//! encode (NVENC), audio/subtitles copied. Frames never touch the CPU; the CPU only
//! moves compressed packets (container). Built with container + media + gpu + sys.
//!
//!   nurnami-transcode <in> <out> [--codec h264|hevc] [--qp N]
const std = @import("std");
const container = @import("container");
const media = @import("media");
const gpu = @import("gpu");
const c = container.c;

pub const std_options = @import("sys").log.options;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const Args = struct {
        pub const about = "nurnami-transcode — GPU transcode (Vulkan decode → encode); audio/subtitles copied";
        pub const positional = .{ "in", "out" };
        pub const help = .{ .in = "input file", .out = "output file", .codec = "video codec", .qp = "constant QP (lower = better)", .gop = "frames between keyframes (default 2 s)" };
        in: [:0]const u8,
        out: [:0]const u8,
        codec: media.Encoder.Codec = .hevc,
        qp: ?u8 = null,
        gop: ?u32 = null,
    };
    const args = @import("sys").cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return @import("sys").cli.exitCode();

    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try media.Device.init(&single.ctx);
    defer dev.deinit();

    const now = @import("sys").time.monotonicNs;
    const t0 = now();
    const stats = try media.transcode(gpa, &dev, args.in, args.out, .{ .codec = args.codec, .qp = args.qp, .gop = args.gop });
    const secs = @as(f64, @floatFromInt(now() - t0)) / 1e9;
    std.debug.print("{d} frames, {d} copied packets in {d:.2} s ({d:.1} fps) → {s} ({d:.2} MB)\n", .{ stats.frames, stats.copied, secs, @as(f64, @floatFromInt(stats.frames)) / secs, args.out, @as(f64, @floatFromInt(stats.bytes)) / 1e6 });
    return 0;
}

