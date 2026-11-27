//! nurnami-eval — frame interpolation quality on real video (media.Eval, after
//! codotaka2's codotaka-eval): keep one frame in `step` of a high-rate source,
//! synthesize the rest, measure PSNR against the truth (ours / crossfade /
//! nearest), cuts excluded. Optional per-frame CSV.
//!
//!   nurnami-eval <file> [--step 6] [--start 60] [--duration 30] [--csv out.csv]
const std = @import("std");
const media = @import("media");
const gpu = @import("gpu");

pub const std_options = @import("sys").log.options;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const Args = struct {
        pub const about = "nurnami-eval — frame interpolation quality (PSNR vs the dropped frames)";
        pub const positional = .{"file"};
        pub const help = .{ .file = "high-rate source (e.g. 60 fps)", .step = "keep one frame in N (6: 60 → 10 fps)", .start = "start (s)", .duration = "seconds to evaluate (0: to the end)", .csv = "per-frame CSV" };
        file: [:0]const u8,
        step: u32 = 6,
        start: f64 = 0,
        duration: f64 = 0,
        csv: ?[:0]const u8 = null,
    };
    const args = @import("sys").cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return @import("sys").cli.exitCode();

    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try media.Device.init(&single.ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);

    const Csv = struct {
        f: ?*std.c.FILE,
        fn row(ctx: *anyopaque, r: media.Eval.Frame) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var buf: [128]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "{d},{d:.4},{d:.3},{d:.3},{d:.3}\n", .{ r.index, r.t, r.psnr[0], r.psnr[1], r.psnr[2] }) catch return;
            _ = std.c.fwrite(line.ptr, 1, line.len, self.f.?);
        }
    };
    var csv: Csv = .{ .f = if (args.csv) |p| std.c.fopen(p.ptr, "wb") else null };
    defer if (csv.f) |f| {
        _ = std.c.fclose(f);
    };
    if (csv.f) |f| {
        const h = "frame,t,ours_db,crossfade_db,nearest_db\n";
        _ = std.c.fwrite(h.ptr, 1, h.len, f);
    }
    const now = @import("sys").time.monotonicNs;
    const t0 = now();
    const st = try media.Eval.run(gpa, &dev, &heap, args.file, .{
        .step = args.step,
        .start_ns = @intFromFloat(args.start * 1e9),
        .duration_ns = @intFromFloat(args.duration * 1e9),
        .on_frame = if (csv.f != null) .{ .ctx = &csv, .f = Csv.row } else null,
    });
    std.debug.print("{d} frames in {d} intervals ({d} cuts excluded), {d:.1} s\n", .{ st.frames, st.intervals, st.cuts, @as(f64, @floatFromInt(now() - t0)) / 1e9 });
    std.debug.print("PSNR  ours {d:.2} dB   crossfade {d:.2} dB   nearest {d:.2} dB\n", .{ st.mean[0], st.mean[1], st.mean[2] });
    std.debug.print("worst ours {d:.2} dB   crossfade {d:.2} dB   ours below crossfade: {d} frames\n", .{ st.worst[0], st.worst[1], st.worse_than_crossfade });
    return 0;
}
