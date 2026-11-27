//! Fast Fourier transforms on the GPU (compute): radix-2, one workgroup per
//! transform in shared memory, power-of-two sizes up to 4096. 1D batches over
//! device-address buffers (strided: rows or columns of a 2D array; real input
//! optionally Hann-windowed; inverse), and 2D image spectra (an image's luma
//! resampled to n×n, rows then columns, log magnitude with the zero frequency
//! centred).
const std = @import("std");
const gpu = @import("gpu");
const spirv = @import("spirv");
const vk = gpu.vk;

pub const max_n = 4096;

/// A spectrum meter over audio (log-spaced bars).
pub const Analyser = @import("Analyser.zig");

test {
    _ = Analyser;
}

pub const Fft = struct {
    fft: gpu.Shader.Ref,
    load: gpu.Shader.Ref,
    spectrum: gpu.Shader.Ref,

    pub fn init(ctx: *const gpu.Context) !Fft {
        const fft = try gpu.Shader.create(ctx, spirv.@"fft.comp");
        errdefer gpu.Shader.destroy(ctx, fft);
        const load = try gpu.Shader.create(ctx, spirv.@"fft_load.comp");
        errdefer gpu.Shader.destroy(ctx, load);
        return .{ .fft = fft, .load = load, .spectrum = try gpu.Shader.create(ctx, spirv.@"fft_spectrum.comp") };
    }

    pub fn deinit(f: *Fft, ctx: *const gpu.Context) void {
        gpu.Shader.destroy(ctx, f.fft);
        gpu.Shader.destroy(ctx, f.load);
        gpu.Shader.destroy(ctx, f.spectrum);
    }

    /// `count` transforms of `n` points. Addresses: `src` complex (vec2 f32) or real
    /// (f32, `real_in`), `dst` complex. Strides in elements.
    pub const Plan = struct {
        src: u64,
        dst: u64,
        n: u32,
        count: u32 = 1,
        in_stride: u32 = 1,
        in_batch: ?u32 = null,
        out_stride: u32 = 1,
        out_batch: ?u32 = null,
        real_in: bool = false,
        window: bool = false,
        inverse: bool = false,
    };

    /// Record the transforms (heap bound; inputs written before, as the caller orders).
    pub fn record1d(f: *const Fft, cmd: vk.CommandBufferProxy, p: Plan) void {
        std.debug.assert(std.math.isPowerOfTwo(p.n) and p.n >= 2 and p.n <= max_n);
        gpu.Shader.bindCompute(cmd, f.fft);
        gpu.Heap.push(cmd, &extern struct { src: u64, dst: u64, n: u32, log2n: u32, in_stride: u32, in_batch: u32, out_stride: u32, out_batch: u32, real_in: u32, window: u32, inverse: u32 }{
            .src = p.src,
            .dst = p.dst,
            .n = p.n,
            .log2n = std.math.log2_int(u32, p.n),
            .in_stride = p.in_stride,
            .in_batch = p.in_batch orelse p.n,
            .out_stride = p.out_stride,
            .out_batch = p.out_batch orelse p.n,
            .real_in = @intFromBool(p.real_in),
            .window = @intFromBool(p.window),
            .inverse = @intFromBool(p.inverse),
        });
        cmd.dispatch(p.count, 1, 1);
    }

    /// The 2D spectrum of the image sampled at `src` (its luma, `luma` weights,
    /// resampled to `n`×`n`) into the storage image `dst` (`out_size`, the bins
    /// stretched over it): log magnitude, zero frequency centred. `work` (bytes ≥
    /// `workBytes(n)`) holds the complex array; `sampler` resamples. Heap bound.
    pub fn recordImage(f: *const Fft, cmd: vk.CommandBufferProxy, src: gpu.Heap.Index, sampler: u32, luma: [3]f32, n: u32, work: u64, dst: gpu.Heap.Index, out_size: [2]u32) void {
        const rw: gpu.Scope = .{ .stage = .{ .compute_shader = true }, .access = .{ .shader_storage_read = true, .shader_storage_write = true } };
        gpu.barrier(cmd, rw, rw); // the work array's previous readers
        gpu.Shader.bindCompute(cmd, f.load);
        gpu.Heap.push(cmd, &extern struct { dst: u64, n: u32, src: u32, smp: u32, luma: [3]f32 }{ .dst = work, .n = n, .src = src.slot(), .smp = sampler, .luma = luma });
        cmd.dispatch((n + 15) / 16, (n + 15) / 16, 1);
        gpu.barrier(cmd, rw, rw);
        // Rows, then columns (in place: each transform reads its whole line into
        // shared memory before writing it back).
        f.record1d(cmd, .{ .src = work, .dst = work, .n = n, .count = n });
        gpu.barrier(cmd, rw, rw);
        f.record1d(cmd, .{ .src = work, .dst = work, .n = n, .count = n, .in_stride = n, .in_batch = 1, .out_stride = n, .out_batch = 1 });
        gpu.barrier(cmd, rw, rw);
        gpu.Shader.bindCompute(cmd, f.spectrum);
        const Push = extern struct { src: u64, n: u32, dst: u32, out_size: [2]u32, mode: u32, range_db: f32 };
        // The frame's peak, then the picture relative to it.
        gpu.Heap.push(cmd, &Push{ .src = work, .n = n, .dst = dst.slot(), .out_size = out_size, .mode = 0, .range_db = spectrum_range_db });
        cmd.dispatch((n + 15) / 16, (n + 15) / 16, 1);
        gpu.barrier(cmd, rw, rw);
        gpu.Heap.push(cmd, &Push{ .src = work, .n = n, .dst = dst.slot(), .out_size = out_size, .mode = 1, .range_db = spectrum_range_db });
        cmd.dispatch((out_size[0] + 15) / 16, (out_size[1] + 15) / 16, 1);
    }

    /// The complex n×n array and the spectrum's peak after it.
    pub fn workBytes(n: u32) u64 {
        return @as(u64, n) * n * 8 + 8;
    }

    /// The spectrum shows this many dB below the frame's peak.
    pub const spectrum_range_db: f32 = 80;
};

// ── tests ──

const Cx = [2]f64;

fn dft(x: []const Cx, out: []Cx, inverse: bool) void {
    const n = x.len;
    const sign: f64 = if (inverse) 1 else -1;
    for (out, 0..) |*o, k| {
        var acc: Cx = .{ 0, 0 };
        for (x, 0..) |v, j| {
            const a = sign * 2 * std.math.pi * @as(f64, @floatFromInt((k * j) % n)) / @as(f64, @floatFromInt(n));
            acc[0] += v[0] * @cos(a) - v[1] * @sin(a);
            acc[1] += v[0] * @sin(a) + v[1] * @cos(a);
        }
        if (inverse) {
            acc[0] /= @floatFromInt(n);
            acc[1] /= @floatFromInt(n);
        }
        o.* = acc;
    }
}

const Rig = struct {
    single: gpu.Single,
    heap: gpu.Heap,
    rec: gpu.Recorder,
    fft: Fft,

    fn init(r: *Rig, gpa: std.mem.Allocator) !void {
        try r.single.init(gpa, .{});
        r.heap = try gpu.Heap.init(&r.single.ctx, gpa);
        r.rec = try gpu.Recorder.init(&r.single.ctx, gpa, r.single.ctx.main);
        r.fft = try Fft.init(&r.single.ctx);
    }
    fn deinit(r: *Rig, gpa: std.mem.Allocator) void {
        const ctx = &r.single.ctx;
        r.fft.deinit(ctx);
        r.rec.deinit(ctx);
        r.heap.deinit(ctx, gpa);
        r.single.deinit(gpa);
    }
};

test "1D: matches a CPU DFT (sizes 8…4096), and the inverse round-trips" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit(gpa);
    const ctx = &rig.single.ctx;
    const buf_id = try ctx.resources.createBuffer(ctx, "test: fft", 3 * max_n * 8);
    defer ctx.resources.destroy(ctx, .buffer, buf_id);
    const buf = ctx.resources.get(.buffer, buf_id);
    const as_f32: []f32 = @alignCast(std.mem.bytesAsSlice(f32, buf.mapped[0 .. 3 * max_n * 8]));
    var rng = std.Random.DefaultPrng.init(1);
    for ([_]u32{ 8, 64, 1024, 4096 }) |n| {
        const x = try gpa.alloc(Cx, n);
        defer gpa.free(x);
        const want = try gpa.alloc(Cx, n);
        defer gpa.free(want);
        for (x, 0..) |*v, i| {
            v.* = .{ rng.random().float(f64) * 2 - 1, rng.random().float(f64) * 2 - 1 };
            as_f32[2 * i] = @floatCast(v[0]);
            as_f32[2 * i + 1] = @floatCast(v[1]);
        }
        dft(x, want, false);
        // forward into [n…2n), inverse of that into [2n…3n)
        const cmd = try rig.rec.begin(ctx);
        rig.fft.record1d(cmd, .{ .src = buf.address, .dst = buf.address + n * 8, .n = n });
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_read);
        rig.fft.record1d(cmd, .{ .src = buf.address + n * 8, .dst = buf.address + 2 * n * 8, .n = n, .inverse = true });
        try rig.rec.wait(ctx, try rig.rec.submit(ctx, &.{}, &.{}));
        var worst: f64 = 0;
        var back: f64 = 0;
        for (0..n) |k| {
            worst = @max(worst, @abs(@as(f64, as_f32[2 * (n + k)]) - want[k][0]), @abs(@as(f64, as_f32[2 * (n + k) + 1]) - want[k][1]));
            back = @max(back, @abs(@as(f64, as_f32[2 * (2 * n + k)]) - x[k][0]), @abs(@as(f64, as_f32[2 * (2 * n + k) + 1]) - x[k][1]));
        }
        // f32 rounding grows ~ log n · √n with the values' scale (|X| ~ √n).
        try std.testing.expect(worst < 1e-3 * @sqrt(@as(f64, @floatFromInt(n))));
        try std.testing.expect(back < 1e-4);
    }
}

test "1D: a windowed real sine peaks at its bin" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit(gpa);
    const ctx = &rig.single.ctx;
    const n = 1024;
    const buf_id = try ctx.resources.createBuffer(ctx, "test: fft", n * 4 + n * 8);
    defer ctx.resources.destroy(ctx, .buffer, buf_id);
    const buf = ctx.resources.get(.buffer, buf_id);
    const real: []f32 = @alignCast(std.mem.bytesAsSlice(f32, buf.mapped[0 .. n * 4]));
    for (real, 0..) |*v, i| v.* = @floatCast(@sin(2 * std.math.pi * 37.0 * @as(f64, @floatFromInt(i)) / n));
    const cmd = try rig.rec.begin(ctx);
    rig.fft.record1d(cmd, .{ .src = buf.address, .dst = buf.address + n * 4, .n = n, .real_in = true, .window = true });
    try rig.rec.wait(ctx, try rig.rec.submit(ctx, &.{}, &.{}));
    const out: []const [2]f32 = @alignCast(std.mem.bytesAsSlice([2]f32, buf.mapped[n * 4 ..][0 .. n * 8]));
    var best: usize = 0;
    var best_m: f32 = 0;
    for (out[0 .. n / 2], 0..) |v, k| {
        const m = @sqrt(v[0] * v[0] + v[1] * v[1]);
        if (m > best_m) {
            best_m = m;
            best = k;
        }
    }
    try std.testing.expectEqual(@as(usize, 37), best);
    // Hann window: the peak is n/4 for a unit sine.
    try std.testing.expectApproxEqRel(@as(f32, n / 4), best_m, 0.02);
}

test "2D: an image's spectrum has its frequencies where they belong" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit(gpa);
    const ctx = &rig.single.ctx;
    const n = 256;
    // Vertical stripes: 16 periods across → peaks at (centre ± 16, centre).
    const src_id = try ctx.resources.createImage(ctx, "test: stripes", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = n, .height = n }, .usage = .{ .sampled = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, src_id);
    const src = ctx.resources.get(.image, src_id);
    var px: [n * n * 4]u8 = undefined;
    for (0..n) |y| for (0..n) |x| {
        const v: u8 = @intFromFloat(127.5 + 127.5 * @cos(2 * std.math.pi * 16.0 * (@as(f64, @floatFromInt(x)) + 0.5) / n));
        @memcpy(px[(y * n + x) * 4 ..][0..4], &[4]u8{ v, v, v, 255 });
    };
    try src.upload(ctx, &px);
    const dst_id = try ctx.resources.createImage(ctx, "test: spectrum", .{ .format = .r32g32b32a32_sfloat, .extent = .{ .width = n, .height = n }, .usage = .{ .storage = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, dst_id);
    const dst = ctx.resources.get(.image, dst_id);
    const work_id = try ctx.resources.createDeviceBuffer(ctx, "test: fft work", Fft.workBytes(n));
    defer ctx.resources.destroy(ctx, .buffer, work_id);
    const s_src = try rig.heap.image(ctx, .sampled, src.handle, src.format);
    defer rig.heap.release(s_src);
    const s_dst = try rig.heap.image(ctx, .storage, dst.handle, dst.format);
    defer rig.heap.release(s_dst);
    const cmd = try rig.rec.begin(ctx);
    dst.initBarrier(cmd, gpu.Scope.compute_write);
    rig.heap.bind(cmd);
    rig.fft.recordImage(cmd, s_src, rig.heap.nearest, .{ 0.2126, 0.7152, 0.0722 }, n, ctx.resources.get(.buffer, work_id).address, s_dst, .{ n, n });
    try rig.rec.wait(ctx, try rig.rec.submit(ctx, &.{}, &.{}));
    const out = try gpa.alloc([4]f32, n * n);
    defer gpa.free(out);
    try dst.readback(ctx, std.mem.sliceAsBytes(out));
    const at = struct {
        fn v(o: []const [4]f32, x: usize, y: usize) f32 {
            return o[y * n + x][0];
        }
    }.v;
    const c = n / 2;
    // The stripes' frequency is the frame's peak (zero frequency excluded): white.
    const peak = at(out, c + 16, c);
    try std.testing.expectApproxEqAbs(@as(f32, 1), peak, 0.02);
    try std.testing.expectApproxEqAbs(peak, at(out, c - 16, c), 1e-3); // symmetric
    try std.testing.expect(at(out, c + 16, c + 9) < 0.3); // off the axis: far below
    try std.testing.expect(at(out, c + 40, c) < 0.3);
    try std.testing.expect(at(out, c, c + 40) < 0.3); // no seam cross (the window)
}
