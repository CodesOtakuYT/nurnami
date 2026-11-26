//! nur-harness — headless test harness. Dogfoods the runtime layers (no Wayland):
//! each case renders through `gpu`/`scene` into a target image; the golden
//! (tests/golden/<case>.pam) is uploaded with host image copy and compared on the GPU
//! by a compute shader. Pixels come back to the CPU only for --update or on failure.
//!
//!   zig build harness                 run all cases
//!   zig build harness -- <filter>     run cases whose name contains <filter>
//!   zig build harness -- --update     (re)write goldens from current output
//!   nurctl png tests/golden/<case>.pam out.png   to look at one
const std = @import("std");
const gpu = @import("gpu");
const pix = @import("pix");
const spirv = @import("spirv");
const cases = @import("cases.zig").all;
const vk = gpu.vk;
const media = @import("media");

pub const golden_dir = "tests/golden";
pub const format: vk.Format = .r8g8b8a8_unorm;

/// What a case gets: the device, a main-queue recorder, the descriptor heap.
pub const H = struct {
    gpa: std.mem.Allocator,
    ctx: *gpu.Context,
    rec: *gpu.Recorder,
    heap: *gpu.Heap,
    /// One per device (YCbCr conversions + their shaders are device-lifetime objects).
    converter: *media.Converter,

    /// Render target for a case: RGBA8, usable as attachment, storage and transfer dst.
    pub fn target(h: *H, width: u32, height: u32) !gpu.Image {
        return gpu.Image.init(h.ctx, .{
            .format = format,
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
    run: *const fn (*H) anyerror!gpu.Image,
};

const Diff = struct { bad: u32, max_delta: u32 };

fn gpuDiff(h: *H, got: *const gpu.Image, want: *const gpu.Image, tolerance: u8, shader: vk.ShaderEXT, result: *gpu.Buffer) !Diff {
    const a = try h.heap.image(h.ctx, .storage, got.handle, format);
    defer h.heap.release(h.gpa, a);
    const b = try h.heap.image(h.ctx, .storage, want.handle, format);
    defer h.heap.release(h.gpa, b);
    @memset(result.mapped, 0);
    const cmd = try h.rec.begin(h.ctx);
    h.heap.bind(cmd);
    gpu.Shader.bindCompute(cmd, shader);
    const Push = extern struct { result: u64, a: u32, b: u32, size: [2]u32, tolerance: u32 };
    gpu.Heap.push(cmd, &Push{ .result = result.address, .a = @intFromEnum(a), .b = @intFromEnum(b), .size = .{ got.extent.width, got.extent.height }, .tolerance = tolerance });
    cmd.dispatch((got.extent.width + 7) / 8, (got.extent.height + 7) / 8, 1);
    try h.rec.wait(h.ctx, try h.rec.submit(h.ctx, &.{}, &.{}));
    return result.slice(Diff)[0];
}

fn readback(h: *H, img: *const gpu.Image) !pix.Rgba8 {
    try h.rec.wait(h.ctx, h.rec.timeline.value);
    const out = try pix.Rgba8.alloc(h.gpa, img.extent.width, img.extent.height);
    try img.readback(h.ctx, out.data);
    return out;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var update = false;
    var filter: []const u8 = "";
    var args = init.minimal.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--update")) update = true else filter = arg;
    }

    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try gpu.Recorder.init(ctx, ctx.main);
    defer rec.deinit(ctx);
    var heap = try gpu.Heap.init(ctx);
    defer heap.deinit(ctx, gpa);
    var converter = media.Converter.init(gpa, ctx);
    defer converter.deinit();
    var h: H = .{ .gpa = gpa, .ctx = ctx, .rec = &rec, .heap = &heap, .converter = &converter };

    const diff_shader = try gpu.Shader.create(ctx, .compute, spirv.@"diff.comp");
    defer gpu.Shader.destroy(ctx, diff_shader);
    var result = try gpu.Buffer.init(ctx, @sizeOf(Diff), .{ .storage_buffer = true });
    defer result.deinit(ctx);

    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(io, golden_dir);

    var failed: usize = 0;
    var ran: usize = 0;
    for (cases) |case| {
        if (std.mem.indexOf(u8, case.name, filter) == null) continue;
        ran += 1;
        var got = try case.run(&h);
        defer got.deinit(ctx);

        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.pam", .{ golden_dir, case.name });

        if (update and case.reference == null) {
            const img = try readback(&h, &got);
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
        var want = try h.target(want_cpu.width, want_cpu.height);
        defer want.deinit(ctx);
        try want.upload(ctx, want_cpu.data);

        const d = try gpuDiff(&h, &got, &want, case.tolerance, diff_shader, &result);
        if (d.bad == 0) {
            std.debug.print("ok     {s} (max delta {d})\n", .{ case.name, d.max_delta });
        } else {
            failed += 1;
            const img = try readback(&h, &got);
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
