//! nurnami-harness — headless test harness. Dogfoods the runtime layers (no Wayland):
//! each case renders through `gpu`/`scene` into a target image; the golden
//! (tests/golden/<case>.pam) is uploaded with host image copy and compared on the GPU
//! by a compute shader. Pixels come back to the CPU only for --update or on failure.
//!
//!   zig build harness                 run all cases
//!   zig build harness -- <filter>     run cases whose name contains <filter>
//!   zig build harness -- --update     (re)write goldens from current output
//!   nurnami-ctl png tests/golden/<case>.pam out.png   to look at one
const std = @import("std");
const gpu = @import("gpu");
const pix = @import("pix");
const spirv = @import("spirv");
const cases = @import("cases.zig").all;
const vk = gpu.vk;
const media = @import("media");

pub const golden_dir = "tests/golden";
/// Render cases draw what the runtime draws: linear light in half floats
/// (gpu.color). Goldens are 8-bit sRGB; linear results are encoded for comparison.
pub const format: vk.Format = .r16g16b16a16_sfloat;
/// Goldens, and cases whose output is already display-encoded (video conversion
/// against FFmpeg's RGB).
pub const encoded_format: vk.Format = .r8g8b8a8_unorm;

/// What a case gets: the device, a main-queue recorder, the descriptor heap.
pub const H = struct {
    gpa: std.mem.Allocator,
    ctx: *gpu.Context,
    rec: *gpu.Recorder,
    heap: *gpu.Heap,
    /// One per device (YCbCr conversions + their shaders are device-lifetime objects).
    converter: *media.Converter,

    /// Render target for a case: linear RGBA16F, usable as attachment, storage and
    /// transfer dst.
    pub fn target(h: *H, width: u32, height: u32) !gpu.ImageId {
        return h.targetOf(format, width, height);
    }

    /// Target for already-encoded output (compared as-is).
    pub fn encodedTarget(h: *H, width: u32, height: u32) !gpu.ImageId {
        return h.targetOf(encoded_format, width, height);
    }

    fn targetOf(h: *H, f: vk.Format, width: u32, height: u32) !gpu.ImageId {
        return h.ctx.resources.createImage(h.ctx, "harness: target", .{
            .format = f,
            .extent = .{ .width = width, .height = height },
            .usage = .{ .color_attachment = true, .storage = true, .transfer_dst = true },
        });
    }
};

pub const Case = struct {
    name: []const u8,
    /// Compare against this file instead of tests/golden/<name>.pam (e.g. an
    /// independent reference produced by another implementation). Not updated by
    /// --update.
    reference: ?[]const u8 = null,
    /// Per-channel tolerance (0..255) when comparing against the golden.
    tolerance: u8 = 0,
    /// Render into a target from `h.target` and return it; the harness owns it after.
    run: *const fn (*H) anyerror!gpu.ImageId,
};

const Diff = struct { bad: u32, max_delta: u32 };

fn gpuDiff(h: *H, got: *const gpu.Image, want: *const gpu.Image, tolerance: u8, shader: gpu.Shader.Ref, result: *gpu.Buffer) !Diff {
    const a = try h.heap.image(h.ctx, .storage, got.handle, got.format);
    defer h.heap.release(h.gpa, a);
    const b = try h.heap.image(h.ctx, .storage, want.handle, want.format);
    defer h.heap.release(h.gpa, b);
    @memset(result.mapped, 0);
    const cmd = try h.rec.begin(h.ctx);
    h.heap.bind(cmd);
    gpu.Shader.bindCompute(cmd, shader);
    const Push = extern struct { result: u64, a: u32, b: u32, size: [2]u32, tolerance: u32, a_linear: u32 };
    gpu.Heap.push(cmd, &Push{ .result = result.address, .a = @intFromEnum(a), .b = @intFromEnum(b), .size = .{ got.extent.width, got.extent.height }, .tolerance = tolerance, .a_linear = @intFromBool(got.format == format) });
    cmd.dispatch((got.extent.width + 7) / 8, (got.extent.height + 7) / 8, 1);
    try h.rec.wait(h.ctx, try h.rec.submit(h.ctx, &.{}, &.{}));
    return result.slice(Diff)[0];
}

/// The image as 8-bit sRGB (linear targets are encoded: premultiplied, straight
/// encode of each channel — targets are opaque or composited on black).
fn readback(h: *H, img: *const gpu.Image) !pix.Rgba8 {
    try h.rec.wait(h.ctx, h.rec.timeline.value);
    const out = try pix.Rgba8.alloc(h.gpa, img.extent.width, img.extent.height);
    if (img.format == encoded_format) {
        try img.readback(h.ctx, out.data);
        return out;
    }
    const half = try h.gpa.alloc(f16, @as(usize, img.extent.width) * img.extent.height * 4);
    defer h.gpa.free(half);
    try img.readback(h.ctx, std.mem.sliceAsBytes(half));
    for (half, out.data) |v, *o| o.* = @intFromFloat(@round(gpu.color.srgbEncode(@floatCast(v)) * 255));
    for (0..out.data.len / 4) |i| out.data[i * 4 + 3] = @intFromFloat(@round(std.math.clamp(@as(f32, @floatCast(half[i * 4 + 3])), 0, 1) * 255));
    return out;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    const Args = struct {
        pub const about = "nurnami-harness — headless render tests against goldens (tests/golden)";
        pub const positional = .{"filter"};
        pub const help = .{ .filter = "run only cases whose name contains this", .update = "(re)write goldens from the current output" };
        filter: ?[:0]const u8 = null,
        update: bool = false,
    };
    const args = @import("sys").cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return @import("sys").cli.exitCode();
    const update = args.update;
    const filter: []const u8 = args.filter orelse "";

    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var converter = media.Converter.init(gpa, ctx);
    defer converter.deinit();
    var h: H = .{ .gpa = gpa, .ctx = ctx, .rec = &rec, .heap = &heap, .converter = &converter };

    const diff_shader = try gpu.Shader.create(ctx, spirv.@"diff.comp");
    defer gpu.Shader.destroy(ctx, diff_shader);
    const result_id = try ctx.resources.createBuffer(ctx, "harness: result", @sizeOf(Diff));
    defer ctx.resources.destroy(ctx, .buffer, result_id);
    const result = ctx.resources.get(.buffer, result_id);

    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(io, golden_dir);

    var failed: usize = 0;
    var ran: usize = 0;
    for (cases) |case| {
        if (std.mem.indexOf(u8, case.name, filter) == null) continue;
        ran += 1;
        const got_id = try case.run(&h);
        defer ctx.resources.destroy(ctx, .image, got_id);
        const got = ctx.resources.get(.image, got_id);

        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.pam", .{ golden_dir, case.name });

        if (update and case.reference == null) {
            const img = try readback(&h, got);
            defer img.free(gpa);
            const enc = try pix.encodePam(gpa, img);
            defer gpa.free(enc);
            try dir.writeFile(io, .{ .sub_path = path, .data = enc });
            std.debug.print("UPDATE {s}\n", .{case.name});
            continue;
        }
        if (update) continue;
        const want_bytes = dir.readFileAlloc(io, case.reference orelse path, gpa, .limited(1 << 28)) catch |e| {
            std.debug.print("FAIL   {s}: no golden ({t}); run with --update\n", .{ case.name, e });
            failed += 1;
            continue;
        };
        defer gpa.free(want_bytes);
        const want_cpu = try pix.decodePam(gpa, want_bytes);
        defer want_cpu.free(gpa);
        if (want_cpu.width != got.extent.width or want_cpu.height != got.extent.height) {
            std.debug.print("FAIL   {s}: size {d}x{d}, golden {d}x{d}\n", .{ case.name, got.extent.width, got.extent.height, want_cpu.width, want_cpu.height });
            failed += 1;
            continue;
        }
        const want_id = try h.encodedTarget(want_cpu.width, want_cpu.height);
        defer ctx.resources.destroy(ctx, .image, want_id);
        const want = ctx.resources.get(.image, want_id);
        try want.upload(ctx, want_cpu.data);

        const d = try gpuDiff(&h, got, want, case.tolerance, diff_shader, result);
        if (d.bad == 0) {
            std.debug.print("ok     {s} (max delta {d})\n", .{ case.name, d.max_delta });
        } else {
            failed += 1;
            const img = try readback(&h, got);
            defer img.free(gpa);
            const enc = try pix.encodePam(gpa, img);
            defer gpa.free(enc);
            var actual_buf: [256]u8 = undefined;
            const actual = try std.fmt.bufPrint(&actual_buf, "{s}/{s}.actual.pam", .{ golden_dir, case.name });
            try dir.writeFile(io, .{ .sub_path = actual, .data = enc });
            std.debug.print("FAIL   {s}: {d} px off, max delta {d}; wrote {s}\n", .{ case.name, d.bad, d.max_delta, actual });
        }
    }
    std.debug.print("{d}/{d} passed\n", .{ ran - failed, ran });
    return if (failed == 0) 0 else 1;
}

test {
    _ = @import("pix");
}
