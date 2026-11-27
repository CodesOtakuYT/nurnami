//! L1 — GPU layer: Vulkan 1.4 device for the one target (RTX 3050).
//! Knows nothing about Wayland; runs headless.
const std = @import("std");
pub const vk = @import("vulkan");
pub const Instance = @import("Instance.zig");
pub const Context = @import("Context.zig");
pub const features = @import("features.zig");
pub const Features = features.Features;
pub const Image = @import("Image.zig");
pub const Timeline = @import("Timeline.zig");
pub const Recorder = @import("Recorder.zig");
pub const Memory = @import("Memory.zig");
pub const SyncFileSemaphore = @import("SyncFileSemaphore.zig");
pub const Buffer = @import("Buffer.zig");
pub const Resources = @import("Resources.zig");
pub const Shaders = @import("Shaders.zig");
pub const Trace = @import("Trace.zig");
/// This library's embedded shaders (tools enumerate them).
pub const spirv = @import("spirv");
pub const ImageId = Resources.ImageId;
pub const ShaderId = Resources.ShaderId;
pub const BufferId = Resources.BufferId;
pub const Heap = @import("Heap.zig");
pub const Shader = @import("Shader.zig");
pub const Ycbcr = @import("Ycbcr.zig");

/// An instance plus one Context on its first usable GPU — for tests and tools that
/// need exactly one device. The runtime itself takes any number of devices.
pub const Single = struct {
    instance: Instance,
    ctx: Context,

    /// In place: `ctx` borrows `instance`.
    pub fn init(self: *Single, gpa: std.mem.Allocator, opts: Instance.Options) !void {
        self.instance = try Instance.init(gpa, opts);
        self.ctx = try Context.init(gpa, &self.instance, self.instance.usable[0]);
    }

    pub fn deinit(self: *Single, gpa: std.mem.Allocator) void {
        self.ctx.deinit(gpa);
        self.instance.deinit(gpa);
    }
};

/// One side of a dependency: which stages, doing which accesses. Barriers and
/// semaphore waits name exactly the work they order — no ALL_COMMANDS/MEMORY_* blanket.
pub const Scope = struct {
    stage: vk.PipelineStageFlags2,
    access: vk.AccessFlags2,

    pub const compute_write: Scope = .{ .stage = .{ .compute_shader = true }, .access = .{ .shader_storage_write = true } };
    pub const compute_sample: Scope = .{ .stage = .{ .compute_shader = true }, .access = .{ .shader_sampled_read = true } };
    /// Storage reads in compute (buffers by device address, storage images).
    pub const compute_read: Scope = .{ .stage = .{ .compute_shader = true }, .access = .{ .shader_storage_read = true } };
    pub const fragment_sample: Scope = .{ .stage = .{ .fragment_shader = true }, .access = .{ .shader_sampled_read = true } };
    pub const attachment_write: Scope = .{ .stage = .{ .color_attachment_output = true }, .access = .{ .color_attachment_write = true } };
    pub const transfer_write: Scope = .{ .stage = .{ .clear = true, .copy = true }, .access = .{ .transfer_write = true } };
    /// A presentable image: drawn either by rendering (views) or by compute (custom).
    pub const render_target: Scope = .{
        .stage = .{ .color_attachment_output = true, .compute_shader = true, .clear = true },
        .access = .{ .color_attachment_write = true, .shader_storage_write = true, .transfer_write = true },
    };
};

/// With unified image layouts, a barrier is only ever an execution+memory dependency.
pub const color = @import("color.zig");
pub const Retire = @import("Retire.zig");
pub const OpticalFlow = @import("OpticalFlow.zig");
pub const Quads = @import("Quads.zig");
pub const Arena = @import("Arena.zig");
pub const ColorConvert = @import("ColorConvert.zig");

pub fn barrier(cmd: vk.CommandBufferProxy, src: Scope, dst: Scope) void {
    const mb: vk.MemoryBarrier2 = .{ .src_stage_mask = src.stage, .src_access_mask = src.access, .dst_stage_mask = dst.stage, .dst_access_mask = dst.access };
    cmd.pipelineBarrier2(&.{ .memory_barrier_count = 1, .p_memory_barriers = @ptrCast(&mb) });
}

test {
    std.testing.refAllDecls(@This());
}

test "device init with every required feature" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    try std.testing.expect(single.instance.usable.len >= 1);
}

test "clear on gpu, read back via host image copy" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    const img_id = try ctx.resources.createImage(ctx, "gpu: img", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = 16, .height = 16 }, .usage = .{ .transfer_dst = true, .storage = true, .color_attachment = true } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);

    const cmd = try rec.begin(ctx);
    cmd.clearColorImage(img.handle, Image.layout, &.{ .float_32 = .{ 1, 0, 128.0 / 255.0, 1 } }, &.{Image.range()});
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));

    var px: [16 * 16 * 4]u8 = undefined;
    try img.readback(ctx, &px);
    for (0..16 * 16) |i| try std.testing.expectEqualSlices(u8, &.{ 255, 0, 128, 255 }, px[i * 4 ..][0..4]);
}

test "export a dmabuf image and a sync_file" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    const mods = try Image.supportedModifiers(ctx, gpa, .b8g8r8a8_unorm, .{ .color_attachment = true, .storage_image = true });
    defer gpa.free(mods);
    try std.testing.expect(mods.len > 0);
    const img_id = try ctx.resources.createImage(ctx, "gpu: img", .{ .format = .b8g8r8a8_unorm, .extent = .{ .width = 256, .height = 256 }, .usage = .{ .color_attachment = true, .storage = true, .transfer_dst = true }, .tiling = .{ .dmabuf = mods } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);
    try std.testing.expect(img.dmabuf.?.fd >= 0 and img.dmabuf.?.stride >= 256 * 4);
    try std.testing.expectEqual(@as(u32, 1), ctx.memory.stats.get(.dmabuf).count);
    var rec = try Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var sem = try SyncFileSemaphore.init(ctx, "test: sync_file");
    defer sem.deinit(ctx);
    const cmd = try rec.begin(ctx);
    img.initBarrier(cmd, Scope.transfer_write);
    const v = try rec.submit(ctx, &.{}, &.{sem.signal()});
    const fd = try sem.exportSyncFile(ctx);
    try rec.wait(ctx, v);
    try std.testing.expect(fd >= -1); // -1 = already signaled, also valid
    if (fd >= 0) _ = std.os.linux.close(fd);
}

test "compute shader writes a heap-indexed storage image" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var heap = try Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    const img_id = try ctx.resources.createImage(ctx, "gpu: img", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = 16, .height = 16 }, .usage = .{ .storage = true } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);
    const idx = try heap.image(ctx, .storage, img.handle, img.format);
    const sh = try Shader.create(ctx, spirv.@"test_gradient.comp");
    defer Shader.destroy(ctx, sh);

    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    Shader.bindCompute(cmd, sh);
    const P = extern struct { target: u32, _pad: u32 = 0, size: [2]u32 };
    Heap.push(cmd, &P{ .target = idx.slot(), .size = .{ 16, 16 } });
    cmd.dispatch(2, 2, 1);
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));

    var px: [16 * 16 * 4]u8 = undefined;
    try img.readback(ctx, &px);
    // texel (15, 0): uv = (15.5/16, 0.5/16)
    try std.testing.expectEqualSlices(u8, &.{ 247, 8, 64, 255 }, px[15 * 4 ..][0..4]);
}

pub fn fullRect(extent: vk.Extent2D) vk.Rect2D {
    return .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent };
}

/// Dynamic rendering into one GENERAL-layout color target.
pub fn beginRendering(cmd: vk.CommandBufferProxy, view: vk.ImageView, extent: vk.Extent2D, clear: ?[4]f32) void {
    const att: vk.RenderingAttachmentInfo = .{
        .image_view = view,
        .image_layout = Image.layout,
        .resolve_mode = .{},
        .resolve_image_layout = Image.layout,
        .load_op = if (clear != null) .clear else .load,
        .store_op = .store,
        .clear_value = .{ .color = .{ .float_32 = clear orelse .{ 0, 0, 0, 0 } } },
    };
    cmd.beginRendering(&.{
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = 1,
        .p_color_attachments = @ptrCast(&att),
    });
}

test "device-only buffers: filled through the upload ring, read back exactly" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    const dev_id = try ctx.resources.createDeviceBuffer(ctx, "test: device", 4096);
    defer ctx.resources.destroy(ctx, .buffer, dev_id);
    const dev_buf = ctx.resources.get(.buffer, dev_id);
    try std.testing.expectEqual(@as(usize, 0), dev_buf.mapped.len); // not CPU-visible
    const back_id = try ctx.resources.createBuffer(ctx, "test: readback", 4096);
    defer ctx.resources.destroy(ctx, .buffer, back_id);
    const back = ctx.resources.get(.buffer, back_id);
    var data: [4096]u8 = undefined;
    for (&data, 0..) |*x, i| x.* = @truncate(i * 7);

    const cmd = try rec.begin(ctx);
    try rec.copyToBuffer(ctx, cmd, dev_buf, 0, &data, .{ .stage = .{ .copy = true }, .access = .{ .transfer_read = true } });
    const src_b, const src_o = Arena.bufferOf(dev_buf.range_);
    const dst_b, const dst_o = Arena.bufferOf(back.range_);
    const region: vk.BufferCopy = .{ .src_offset = src_o, .dst_offset = dst_o, .size = data.len };
    cmd.copyBuffer(src_b, dst_b, &.{region});
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    try std.testing.expectEqualSlices(u8, &data, back.mapped);
}

test "resources: ids go stale on destroy; live counts" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    const before = ctx.resources.counts();
    const a = try ctx.resources.createBuffer(ctx, "test: a", 64);
    const img = try ctx.resources.createImage(ctx, "test: img", .{ .format = .r8_unorm, .extent = .{ .width = 4, .height = 4 }, .usage = .{ .sampled = true } });
    try std.testing.expectEqual(before.live.get(.buffer) + 1, ctx.resources.counts().live.get(.buffer));
    ctx.resources.destroy(ctx, .buffer, a);
    try std.testing.expect(ctx.resources.tryGet(.buffer, a) == null);
    const b = try ctx.resources.createBuffer(ctx, "test: b", 64); // reuses the slot
    try std.testing.expect(a != b);
    ctx.resources.destroy(ctx, .buffer, b);
    ctx.resources.destroy(ctx, .image, img);
    try std.testing.expectEqual(before.live.get(.image), ctx.resources.counts().live.get(.image));
}

test "shader statistics: every registered shader has driver numbers" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var q = try Quads.init(ctx, &heap); // a graphics pair
    defer q.deinit();
    const cs = try Shader.create(ctx, spirv.@"rgb_to_yuv.comp");
    defer Shader.destroy(ctx, cs);
    const all = try ctx.resources.shaders(gpa);
    defer gpa.free(all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    for (all) |e| {
        try std.testing.expect(e.n_stats > 0);
        std.log.info("{s}: subgroup {d}", .{ e.info.name, e.subgroup_size });
        for (e.stats[0..e.n_stats]) |*s| std.log.info("  {s} = {d}", .{ s.label(), s.value });
    }
}

test "heap descriptors: a reused slot gets a new generation" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    const img_id = try ctx.resources.createImage(ctx, "test: heap img", .{ .format = .r8_unorm, .extent = .{ .width = 4, .height = 4 }, .usage = .{ .sampled = true } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);
    const a = try heap.image(ctx, .sampled, img.handle, img.format);
    heap.release(a);
    const b = try heap.image(ctx, .sampled, img.handle, img.format);
    defer heap.release(b);
    try std.testing.expectEqual(a.slot(), b.slot()); // same slot reused
    try std.testing.expect(a != b); // a is stale: releasing it would panic
}

test "small images share a memory block" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    const desc: Image.Desc = .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = 64, .height = 64 }, .usage = .{ .sampled = true } };
    const a = try ctx.resources.createImage(ctx, "test: a", desc);
    defer ctx.resources.destroy(ctx, .image, a);
    const b = try ctx.resources.createImage(ctx, "test: b", desc);
    defer ctx.resources.destroy(ctx, .image, b);
    const ma = ctx.resources.get(.image, a).allocation;
    const mb = ctx.resources.get(.image, b).allocation;
    try std.testing.expect(ma.block != null and ma.memory == mb.memory and ma.offset != mb.offset);
    var px: [64 * 64 * 4]u8 = undefined;
    for (&px, 0..) |*x, i| x.* = @truncate(i);
    try ctx.resources.get(.image, b).upload(ctx, &px); // bound at an offset, still correct
    var back: [64 * 64 * 4]u8 = undefined;
    try ctx.resources.get(.image, b).readback(ctx, &back);
    try std.testing.expectEqualSlices(u8, &px, &back);
}

test "counters: recorded commands are counted through the dispatch table" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    const before = Trace.snapshot();
    const cmd = try rec.begin(ctx);
    barrier(cmd, Scope.compute_write, Scope.compute_write);
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    const after = Trace.snapshot();
    try std.testing.expectEqual(@as(u64, 1), after.get(.submits) - before.get(.submits));
    try std.testing.expectEqual(@as(u64, 1), after.get(.barrier_calls) - before.get(.barrier_calls));
}

test "trace capture: commands with arguments, nesting, submissions, GPU times" {
    const gpa = std.testing.allocator;
    var single: Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    const img_id = try ctx.resources.createImage(ctx, "test: trace target", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = 64, .height = 64 }, .usage = .{ .color_attachment = true, .transfer_dst = true } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);

    Trace.beginCapture();
    const cmd = try rec.begin(ctx);
    barrier(cmd, Scope.compute_write, Scope.render_target);
    beginRendering(cmd, img.view, .{ .width = 64, .height = 64 }, .{ 0, 0, 0, 1 });
    cmd.endRendering();
    try std.testing.expect(!Trace.capturedFrame()); // recorded, not submitted yet
    _ = try rec.submit(ctx, &.{}, &.{});
    try std.testing.expect(Trace.capturedFrame());
    const f = try Trace.endCapture(gpa);
    defer Trace.freeFrame(gpa, f);

    var saw: struct { barrier: bool = false, begin: bool = false, end: bool = false } = .{};
    for (f.commands) |c| switch (c.what) {
        .barrier => |b| {
            saw.barrier = true;
            try std.testing.expectEqual(@as(u32, 1), b.memory);
            try std.testing.expect(b.src_stages != 0 and b.dst_stages != 0);
        },
        .begin_rendering => |r| {
            saw.begin = true;
            try std.testing.expectEqual(@as(u32, 64), r.w);
            try std.testing.expect(r.clears);
        },
        .end_rendering => saw.end = true,
        else => {},
    };
    try std.testing.expect(saw.barrier and saw.begin and saw.end);
    try std.testing.expect(f.submits.len >= 1 and f.submits[f.submits.len - 1].n_cmds == 1);
}
