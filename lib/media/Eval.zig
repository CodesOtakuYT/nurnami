//! Frame interpolation quality on real video (after codotaka2's codotaka-eval):
//! decode a high-rate source, keep every `step`-th frame (60 fps, step 6 → 10
//! fps), synthesize the frames between them with the Interpolator, and measure
//! each against the true decoded frame — PSNR in the display encoding, next to
//! the crossfade and the nearest frame. Intervals whose endpoints differ by more
//! than a cut (endpoint PSNR under `cut_db`) are left out. Everything stays on the
//! GPU; the CPU reads four sums per frame.
const Eval = @This();
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const Device = @import("Device.zig");
const Decoder = @import("Decoder.zig");
const Converter = @import("Converter.zig");
const Interpolator = @import("Interpolator.zig");
const vk = gpu.vk;

pub const Options = struct {
    /// Keep one frame in `step` (the others are synthesized and measured).
    step: u32 = 6,
    start_ns: i64 = 0,
    /// Source time to evaluate (0 = to the end).
    duration_ns: i64 = 0,
    /// Endpoint PSNR below this: a cut, not measured.
    cut_db: f64 = 12,
    /// Per synthesized frame, called with its result (optional: CSV, progress).
    on_frame: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, r: Frame) void } = null,
};

pub const Frame = struct {
    /// Source frame index (from the start) and fraction between its endpoints.
    index: u64,
    t: f32,
    /// PSNR (dB): ours, crossfade, nearest.
    psnr: [3]f64,
};

pub const Stats = struct {
    frames: u64 = 0,
    intervals: u64 = 0,
    cuts: u64 = 0,
    /// Mean PSNR (dB) over measured frames: ours, crossfade, nearest.
    mean: [3]f64 = .{ 0, 0, 0 },
    /// Worst frame (dB): ours, crossfade.
    worst: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) },
    /// Frames where ours is below the crossfade.
    worse_than_crossfade: u64 = 0,
};

const ring = 7;

pub fn run(gpa: std.mem.Allocator, dev: *Device, heap: *gpu.Heap, path: []const u8, o: Options) !Stats {
    std.debug.assert(o.step >= 2 and o.step + 1 <= ring);
    const ctx = dev.ctx;
    const dec = try Decoder.open(gpa, dev, path);
    defer dec.close();
    if (o.start_ns > 0) try dec.seek(o.start_ns);
    var conv = Converter.init(gpa, ctx);
    defer conv.deinit();
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    const metric = try gpu.Shader.create(ctx, spirv.@"metric.comp");
    defer gpu.Shader.destroy(ctx, metric);
    const sums_id = try ctx.resources.createBuffer(ctx, "media: eval sums", 16);
    defer ctx.resources.destroy(ctx, .buffer, sums_id);
    const sums = ctx.resources.get(.buffer, sums_id);

    const Slot = struct { id: gpu.ImageId, sampled: gpu.Heap.Index, storage: gpu.Heap.Index, pts: i64 };
    var slots: [ring]?Slot = @splat(null);
    defer for (slots) |sl| if (sl) |x| {
        heap.release(x.sampled);
        heap.release(x.storage);
        ctx.resources.destroy(ctx, .image, x.id);
    };
    var out: ?struct { id: gpu.ImageId, sampled: gpu.Heap.Index, storage: gpu.Heap.Index } = null;
    defer if (out) |x| {
        heap.release(x.sampled);
        heap.release(x.storage);
        ctx.resources.destroy(ctx, .image, x.id);
    };
    var interp: ?Interpolator = null;
    defer if (interp) |*it| it.deinit();

    var st: Stats = .{};
    var sum: [3]f64 = .{ 0, 0, 0 };
    var first_pts: ?i64 = null;
    var space: gpu.color.Space = .{};
    var size: vk.Extent2D = .{ .width = 0, .height = 0 };
    var i: u64 = 0;
    while (try dec.next()) |f| {
        defer dec.release(f);
        if (f.pts_ns < o.start_ns) continue; // before the seek target
        if (first_pts == null) first_pts = f.pts_ns;
        if (o.duration_ns > 0 and f.pts_ns - first_pts.? > o.duration_ns) break;
        defer i += 1;
        if (size.width == 0) {
            size = .{ .width = f.width, .height = f.height };
            const fmt: vk.Format = if (f.color.bit_depth > 8) .r16g16b16a16_unorm else .r8g8b8a8_unorm;
            for (&slots) |*sl| {
                const id = try ctx.resources.createImage(ctx, "media: eval frame", .{ .format = fmt, .extent = size, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
                const img = ctx.resources.get(.image, id);
                sl.* = .{ .id = id, .sampled = try heap.image(ctx, .sampled, img.handle, fmt), .storage = try heap.image(ctx, .storage, img.handle, fmt), .pts = 0 };
            }
            const id = try ctx.resources.createImage(ctx, "media: eval interpolated", .{ .format = .r16g16b16a16_sfloat, .extent = size, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
            const img = ctx.resources.get(.image, id);
            out = .{ .id = id, .sampled = try heap.image(ctx, .sampled, img.handle, img.format), .storage = try heap.image(ctx, .storage, img.handle, img.format) };
            interp = try Interpolator.init(gpa, ctx, heap, .{ .width = size.width, .height = size.height, .slots = ring });
            const cmd = try rec.begin(ctx);
            for (slots) |sl| ctx.resources.get(.image, sl.?.id).initBarrier(cmd, gpu.Scope.compute_write);
            img.initBarrier(cmd, gpu.Scope.compute_write);
            try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
        }
        space = f.color.space;
        const k: u32 = @intCast(i % ring);
        const slot = &slots[k].?;
        slot.pts = f.pts_ns;
        // Convert into its slot (the slot's last reader finished: we wait below).
        var cmd = try rec.begin(ctx);
        heap.bind(cmd);
        const sync = try conv.record(cmd, heap, f, slot.storage);
        const done = rec.submit(ctx, &.{sync.wait}, &.{sync.signal}) catch |e| {
            conv.abandon(f);
            return e;
        };
        conv.submitted(f);
        try rec.wait(ctx, done);
        if (i % o.step != 0) continue;

        // A kept frame: motion against the previous kept one, then the interval.
        const it = &interp.?;
        try rec.wait(ctx, try it.flow(&rec, k, slot.sampled, f.pts_ns, i == 0, space));
        if (i == 0) continue;
        const a: u32 = @intCast((i - o.step) % ring);
        const b = k;
        st.intervals += 1;
        // Endpoint difference: a cut isn't interpolation's job.
        const end_db = try measure(ctx, &rec, heap, metric, sums, .{ .a = slots[a].?.sampled, .b = slots[b].?.sampled, .size = size, .space = space, .mode = 1 }, 3);
        if (end_db < o.cut_db) {
            st.cuts += 1;
            continue;
        }
        if (!it.pairOf(slots[a].?.pts, b)) return error.NoFlowForPair;
        for (1..o.step) |j| {
            const t = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(o.step));
            const truth: u32 = @intCast((i - o.step + j) % ring);
            cmd = try rec.begin(ctx);
            heap.bind(cmd);
            it.record(cmd, slots[a].?.sampled, slots[b].?.sampled, b, t, out.?.storage, size, space);
            try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
            var psnr: [3]f64 = undefined;
            for (0..3) |m| psnr[m] = try measure(ctx, &rec, heap, metric, sums, .{ .truth = slots[truth].?.sampled, .a = slots[a].?.sampled, .b = slots[b].?.sampled, .ours = out.?.sampled, .t = t, .size = size, .space = space, .mode = 0 }, @intCast(m));
            for (&sum, psnr) |*s, v| s.* += v;
            st.frames += 1;
            st.worst[0] = @min(st.worst[0], psnr[0]);
            st.worst[1] = @min(st.worst[1], psnr[1]);
            if (psnr[0] < psnr[1]) st.worse_than_crossfade += 1;
            if (o.on_frame) |cb| cb.f(cb.ctx, .{ .index = i - o.step + j, .t = t, .psnr = psnr });
        }
    }
    if (st.frames > 0) for (&st.mean, sum) |*m, s| {
        m.* = s / @as(f64, @floatFromInt(st.frames));
    };
    return st;
}

const Measure = struct {
    truth: gpu.Heap.Index = undefined,
    a: gpu.Heap.Index,
    b: gpu.Heap.Index,
    ours: gpu.Heap.Index = undefined,
    t: f32 = 0,
    size: vk.Extent2D,
    space: gpu.color.Space,
    mode: u32,
};

/// One metric pass; the PSNR (dB) of sum `which` (0 ours, 1 crossfade, 2
/// nearest, 3 endpoints). Each call recomputes all of its mode's sums: cheap,
/// and keeps the call simple.
fn measure(ctx: *const gpu.Context, rec: *gpu.Recorder, heap: *gpu.Heap, metric: gpu.Shader.Ref, sums: *const gpu.Buffer, m: Measure, which: u2) !f64 {
    @memset(sums.mapped[0..16], 0);
    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    gpu.Shader.bindCompute(cmd, metric);
    const lum = m.space.luminance();
    gpu.Heap.push(cmd, &extern struct { sums: u64, size: [2]u32, truth: u32, a: u32, b: u32, ours: u32, t: f32, mode: u32, tf: u32, lmin: f32, lmax: f32 }{
        .sums = sums.address,
        .size = .{ m.size.width, m.size.height },
        .truth = if (m.mode == 0) m.truth.slot() else 0,
        .a = m.a.slot(),
        .b = m.b.slot(),
        .ours = if (m.mode == 0) m.ours.slot() else 0,
        .t = m.t,
        .mode = m.mode,
        .tf = @intFromEnum(m.space.transfer),
        .lmin = lum.min,
        .lmax = lum.max,
    });
    cmd.dispatch((m.size.width + 15) / 16, (m.size.height + 15) / 16, 1);
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    const s: *const [4]f32 = @ptrCast(@alignCast(sums.mapped.ptr));
    const mse = @as(f64, s[which]) / (@as(f64, @floatFromInt(m.size.width)) * @as(f64, @floatFromInt(m.size.height)) * 3);
    return if (mse <= 1e-12) 99 else -10 * std.math.log10(mse);
}

test "eval: interpolation beats the crossfade on a scrolling texture (step 2)" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    const st = try run(gpa, &dev, &heap, @import("test_media").motion60, .{ .step = 2 });
    std.debug.print("eval (step 2): {d} frames, ours {d:.2} dB, crossfade {d:.2} dB, nearest {d:.2} dB, worst {d:.2}\n", .{ st.frames, st.mean[0], st.mean[1], st.mean[2], st.worst[0] });
    try std.testing.expect(st.frames >= 10);
    try std.testing.expect(st.mean[0] > st.mean[1] + 3);
}
