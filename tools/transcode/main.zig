//! nurtranscode — GPU transcode: Vulkan Video decode → GPU copy → Vulkan Video
//! encode (NVENC), audio/subtitles copied. Frames never touch the CPU; the CPU only
//! moves compressed packets (container). Built with container + media + gpu + sys.
//!
//!   nurtranscode <in> <out> [--codec h264|hevc] [--qp N]
const std = @import("std");
const container = @import("container");
const media = @import("media");
const gpu = @import("gpu");
const c = container.c;

pub const std_options = @import("sys").log.options;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return usage();
    var codec: media.Encoder.Codec = .hevc;
    var qp: ?u8 = null;
    var i: usize = 3;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return usage();
        if (std.mem.eql(u8, args[i], "--codec")) {
            codec = std.meta.stringToEnum(media.Encoder.Codec, args[i + 1]) orelse return usage();
        } else if (std.mem.eql(u8, args[i], "--qp")) {
            qp = try std.fmt.parseInt(u8, args[i + 1], 10);
        } else return usage();
    }

    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try media.Device.init(&single.ctx);
    defer dev.deinit();

    const now = @import("sys").time.monotonicNs;
    const t0 = now();
    const stats = try media.transcode(gpa, &dev, args[1], args[2], .{ .codec = codec, .qp = qp });
    const secs = @as(f64, @floatFromInt(now() - t0)) / 1e9;
    std.debug.print("{d} frames, {d} copied packets in {d:.2} s ({d:.1} fps) → {s} ({d:.2} MB)\n", .{ stats.frames, stats.copied, secs, @as(f64, @floatFromInt(stats.frames)) / secs, args[2], @as(f64, @floatFromInt(stats.bytes)) / 1e6 });
    return 0;
}

fn usage() u8 {
    std.debug.print("usage: nurtranscode <in> <out> [--codec h264|hevc] [--qp N]\n", .{});
    return 2;
}
