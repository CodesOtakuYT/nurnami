//! Harness cases. Each renders headlessly and returns the image to compare.
const std = @import("std");
const gpu = @import("gpu");
const harness = @import("main.zig");
const H = harness.H;

pub const all = [_]harness.Case{
    .{ .name = "clear", .run = clear },
    .{ .name = "textured_triangle", .run = texturedTriangle },
    .{ .name = "text", .run = textCase },
    .{ .name = "text_paragraph", .run = paragraphCase },
    .{ .name = "views", .run = viewsCase },
    .{ .name = "quads", .run = quadsCase },
    // Hardware decode + hardware YCbCr sampler vs. FFmpeg software decode + swscale.
    // Max observed delta is 1 (rounding); tolerance 2.
    .{ .name = "video_h264", .reference = @import("test_media").h264_frame15, .tolerance = 2, .run = videoCase("h264") },
    .{ .name = "video_hevc", .reference = @import("test_media").hevc_frame15, .tolerance = 2, .run = videoCase("hevc") },
    .{ .name = "video_hevc10", .reference = @import("test_media").hevc10_frame15, .tolerance = 2, .run = videoCase("hevc10") },
    .{ .name = "video_av1", .reference = @import("test_media").av1_frame15, .tolerance = 2, .run = videoCase("av1") },
};

fn clear(h: *H) !gpu.ImageId {
    const img_id = try h.target(64, 64);
    const img = h.ctx.resources.get(.image, img_id);
    const cmd = try h.rec.begin(h.ctx);
    cmd.clearColorImage(img.handle, gpu.Image.layout, &.{ .float_32 = gpu.color.srgbToLinear(.{ 0.2, 0.4, 0.8, 1 }) }, &.{gpu.Image.range()});
    _ = try h.rec.submit(h.ctx, &.{}, &.{});
    return img_id;
}

/// Graphics path end to end: vertex pulling via device address, a host-copied
/// texture sampled from the descriptor heap, dynamic rendering, shader objects.
fn texturedTriangle(h: *H) !gpu.ImageId {
    const spirv = @import("spirv");
    const vk = gpu.vk;
    const ext: vk.Extent2D = .{ .width = 128, .height = 128 };

    const heap = h.heap;
    const target_id = try h.target(ext.width, ext.height);
    const target = h.ctx.resources.get(.image, target_id);

    // 4x4 checker, uploaded straight from the CPU (host image copy).
    const tex_id = try h.ctx.resources.createImage(h.ctx, "harness: tex", .{ .format = .r8g8b8a8_srgb, .extent = .{ .width = 4, .height = 4 }, .usage = .{ .sampled = true } });
    defer h.ctx.resources.destroy(h.ctx, .image, tex_id);
    const tex = h.ctx.resources.get(.image, tex_id);
    var checker: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| {
        const on = ((i % 4) + (i / 4)) % 2 == 0;
        const v: u8 = if (on) 255 else 64;
        checker[i * 4 ..][0..4].* = .{ v, v, v, 255 };
    }
    try tex.upload(h.ctx, &checker);
    const tex_i = try heap.image(h.ctx, .sampled, tex.handle, tex.format);
    defer heap.release(tex_i);
    const smp = heap.nearest;

    const Vertex = extern struct { pos: [2]f32, uv: [2]f32, color: [4]f32 };
    const vb_id = try h.ctx.resources.createBuffer(h.ctx, "harness: vb", 3 * @sizeOf(Vertex));
    defer h.ctx.resources.destroy(h.ctx, .buffer, vb_id);
    const vb = h.ctx.resources.get(.buffer, vb_id);
    @memcpy(vb.slice(Vertex)[0..3], &[_]Vertex{
        .{ .pos = .{ 0, -0.8 }, .uv = .{ 0.5, 0 }, .color = gpu.color.srgbToLinear(.{ 1, 0.2, 0.2, 1 }) },
        .{ .pos = .{ 0.8, 0.8 }, .uv = .{ 1, 1 }, .color = gpu.color.srgbToLinear(.{ 0.2, 1, 0.2, 1 }) },
        .{ .pos = .{ -0.8, 0.8 }, .uv = .{ 0, 1 }, .color = gpu.color.srgbToLinear(.{ 0.2, 0.2, 1, 1 }) },
    });

    const sh = try gpu.Shader.createGraphics(h.ctx, spirv.@"textured.vert", spirv.@"textured.frag");
    defer gpu.Shader.destroy(h.ctx, sh.vs);
    defer gpu.Shader.destroy(h.ctx, sh.fs);

    const cmd = try h.rec.begin(h.ctx);
    heap.bind(cmd);
    gpu.beginRendering(cmd, target.view, ext, gpu.color.srgbToLinear(.{ 0.05, 0.05, 0.08, 1 }));
    gpu.Shader.defaultGraphicsState(cmd, gpu.fullRect(ext));
    gpu.Shader.bindGraphics(cmd, sh);
    const Push = extern struct { vertices: u64, texture: u32, sampler_index: u32 };
    gpu.Heap.push(cmd, &Push{ .vertices = vb.address, .texture = tex_i.slot(), .sampler_index = smp });
    cmd.draw(3, 1, 0, 0);
    cmd.endRendering();
    try h.rec.wait(h.ctx, try h.rec.submit(h.ctx, &.{}, &.{}));
    return target_id;
}

/// Text stack end to end: HarfBuzz shaping (kerning, ligatures), FreeType glyphs in
/// the GPU atlas via host image copy, instanced quads sampled through the heap.
fn textCase(h: *H) !gpu.ImageId {
    const text = @import("text");
    const fonts = @import("test_fonts");
    const ext: gpu.vk.Extent2D = .{ .width = 320, .height = 96 };
    const target_id = try h.target(ext.width, ext.height);
    const target = h.ctx.resources.get(.image, target_id);

    var lib = text.Font.Library.init();
    defer lib.deinit();
    var big = text.Font.init(&lib, fonts.inter_regular, 28);
    defer big.deinit();
    var small = text.Font.init(&lib, fonts.inter_regular, 14);
    defer small.deinit();
    var atlas = try text.Atlas.init(h.gpa);
    defer atlas.deinit();
    var q = try gpu.Quads.init(h.ctx, h.heap);
    defer q.deinit();

    const title = try big.shape(h.gpa, "nurnami AVA office");
    defer title.deinit(h.gpa);
    const sub = try small.shape(h.gpa, "Vulkan 1.4 · Wayland · io_uring");
    defer sub.deinit(h.gpa);

    try text.draw.run(&q, &atlas, &big, title, 12, 12 + big.ascent(), .{ 1, 1, 1, 1 });
    try text.draw.run(&q, &atlas, &small, sub, 12, 60 + small.ascent(), .{ 0.6, 0.8, 1, 1 });

    const cmd = try h.rec.begin(h.ctx);
    h.heap.bind(cmd);
    gpu.beginRendering(cmd, target.view, ext, gpu.color.srgbToLinear(.{ 0.07, 0.07, 0.1, 1 }));
    try q.draw(cmd, h.rec, gpu.fullRect(ext));
    cmd.endRendering();
    try h.rec.wait(h.ctx, try h.rec.submit(h.ctx, &.{}, &.{}));
    return target_id;
}

/// Line breaking: a paragraph wrapped to 280 px with a hard newline.
fn paragraphCase(h: *H) !gpu.ImageId {
    const text = @import("text");
    const fonts = @import("test_fonts");
    const ext: gpu.vk.Extent2D = .{ .width = 320, .height = 160 };
    const target_id = try h.target(ext.width, ext.height);
    const target = h.ctx.resources.get(.image, target_id);

    var lib = text.Font.Library.init();
    defer lib.deinit();
    var font = text.Font.init(&lib, fonts.inter_regular, 16);
    defer font.deinit();
    var atlas = try text.Atlas.init(h.gpa);
    defer atlas.deinit();
    var q = try gpu.Quads.init(h.ctx, h.heap);
    defer q.deinit();

    const l = try text.Layout.init(h.gpa, &font,
        "Subsurfaces are first-class: every layer presents on its own cadence, zero-copy, with explicit sync.\nNew paragraph after a hard break.",
        280);
    defer l.deinit(h.gpa);

    try text.draw.layout(&q, &atlas, &font, l, 20, 12, .{ 0.9, 0.92, 1, 1 });
    const cmd = try h.rec.begin(h.ctx);
    h.heap.bind(cmd);
    gpu.beginRendering(cmd, target.view, ext, gpu.color.srgbToLinear(.{ 0.07, 0.07, 0.1, 1 }));
    try q.draw(cmd, h.rec, gpu.fullRect(ext));
    cmd.endRendering();
    try h.rec.wait(h.ctx, try h.rec.submit(h.ctx, &.{}, &.{}));
    return target_id;
}

/// Multiple viewports in one target via scene.compose: per-view clears, two views
/// drawing text through one shared renderer, overlap order, 1.5x scale.
fn viewsCase(h: *H) !gpu.ImageId {
    const scene = @import("scene");
    const text = @import("text");
    const fonts = @import("test_fonts");
    const vk = gpu.vk;
    const ext: vk.Extent2D = .{ .width = 360, .height = 180 }; // 240x120 logical at 1.5x
    const target_id = try h.target(ext.width, ext.height);
    const target = h.ctx.resources.get(.image, target_id);

    var lib = text.Font.Library.init();
    defer lib.deinit();
    var font = text.Font.init(&lib, fonts.inter_regular, 18); // device pixels at 1.5x
    defer font.deinit();
    var atlas = try text.Atlas.init(h.gpa);
    defer atlas.deinit();
    var q = try gpu.Quads.init(h.ctx, h.heap);
    defer q.deinit();

    const Label = struct {
        s: []const u8,
        h: *H,
        q: *gpu.Quads,
        atlas: *text.Atlas,
        font: *text.Font,
        fn render(ctx: *anyopaque, cmd: vk.CommandBufferProxy, t: scene.ViewTarget) void {
            const l: *@This() = @ptrCast(@alignCast(ctx));
            const run = l.font.shape(l.h.gpa, l.s) catch unreachable;
            defer run.deinit(l.h.gpa);
            text.draw.run(l.q, l.atlas, l.font, run, 8, 8 + l.font.ascent(), .{ 1, 1, 1, 1 }) catch unreachable;
            l.q.draw(cmd, t.rec, t.area) catch unreachable;
        }
    };
    const Noop = struct {
        fn render(_: *anyopaque, _: vk.CommandBufferProxy, _: scene.ViewTarget) void {}
    };
    var left: Label = .{ .s = "left view", .h = h, .q = &q, .atlas = &atlas, .font = &font };
    var right: Label = .{ .s = "right view", .h = h, .q = &q, .atlas = &atlas, .font = &font };
    var dummy: u8 = 0;
    const views = [_]scene.View{
        .{ .rect = .{ .x = 0, .y = 0, .w = 120, .h = 120 }, .handler = .{ .ctx = &left, .render = Label.render }, .clear = .{ 0.4, 0.1, 0.1, 1 } },
        .{ .rect = .{ .x = 120, .y = 0, .w = 120, .h = 120 }, .handler = .{ .ctx = &right, .render = Label.render }, .clear = .{ 0.1, 0.3, 0.1, 1 } },
        // overlaps both, drawn last → on top
        .{ .rect = .{ .x = 90, .y = 70, .w = 60, .h = 40 }, .handler = .{ .ctx = &dummy, .render = Noop.render }, .clear = .{ 0.1, 0.2, 0.6, 1 } },
    };

    const cmd = try h.rec.begin(h.ctx);
    h.heap.bind(cmd);
    scene.compose(.{ .ctx = h.ctx, .heap = h.heap, .rec = h.rec, .cmd = cmd, .target = target, .scale120 = 180, .background = .{ 0, 0, 0, 1 } }, &views);
    try h.rec.wait(h.ctx, try h.rec.submit(h.ctx, &.{}, &.{}));
    return target_id;
}

/// Decode frame 15 on the GPU (FFmpeg Vulkan Video on our device, frames from
/// gpu.Memory) and convert through the hardware YCbCr sampler into the target.
fn videoCase(comptime clip: []const u8) fn (*H) anyerror!gpu.ImageId {
    return struct {
        fn run(h: *H) !gpu.ImageId {
            const media = @import("media");
            var dev = try media.Device.init(h.ctx);
            defer dev.deinit();
            const d = try media.Decoder.open(h.gpa, &dev, @field(@import("test_media"), clip));
            defer d.close();
            const conv = h.converter;

            var n: u32 = 0;
            while (try d.next()) |f| : (n += 1) {
                defer d.release(f);
                if (n != 15) continue;
                // The converter's output is display-encoded RGB (vs FFmpeg's).
                const target_id = try h.encodedTarget(f.width, f.height);
                const target = h.ctx.resources.get(.image, target_id);
                const dst = try h.heap.image(h.ctx, .storage, target.handle, target.format);
                defer h.heap.release(dst);
                const cmd = try h.rec.begin(h.ctx);
                h.heap.bind(cmd);
                const sync = try conv.record(cmd, h.heap, f, dst);
                const v = try h.rec.submit(h.ctx, &.{sync.wait}, &.{sync.signal});
                conv.submitted(f);
                try h.rec.wait(h.ctx, v);
                return target_id;
            }
            return error.FrameMissing;
        }
    }.run;
}

/// gpu.Quads, every mode in one batch, in order: solid, rounded, translucent
/// overlap (blending), an image (sRGB texture, linear sampler), text coverage.
fn quadsCase(h: *H) !gpu.ImageId {
    const text = @import("text");
    const fonts = @import("test_fonts");
    const ext: gpu.vk.Extent2D = .{ .width = 200, .height = 120 };
    const target_id = try h.target(ext.width, ext.height);
    const target = h.ctx.resources.get(.image, target_id);

    const tex_id = try h.ctx.resources.createImage(h.ctx, "harness: tex", .{ .format = .r8g8b8a8_srgb, .extent = .{ .width = 2, .height = 2 }, .usage = .{ .sampled = true } });
    defer h.ctx.resources.destroy(h.ctx, .image, tex_id);
    const tex = h.ctx.resources.get(.image, tex_id);
    try tex.upload(h.ctx, &[_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 });
    const tex_i = try h.heap.image(h.ctx, .sampled, tex.handle, tex.format);
    defer h.heap.release(tex_i);

    var lib = text.Font.Library.init();
    defer lib.deinit();
    var font = text.Font.init(&lib, fonts.inter_regular, 16);
    defer font.deinit();
    var atlas = try text.Atlas.init(h.gpa);
    defer atlas.deinit();
    var q = try gpu.Quads.init(h.ctx, h.heap);
    defer q.deinit();

    try q.rect(10, 10, 60, 40, .{ 0.9, 0.5, 0.1, 1 }, 0);
    try q.rect(80, 10, 60, 40, .{ 0.2, 0.6, 0.9, 1 }, 12);
    try q.rect(40, 30, 70, 30, .{ 0.5, 0.5, 0.5, 0.5 }, 6); // 50% grey over both
    try q.add(.{ .rect = .{ 150, 10, 40, 40 }, .color = .{ 1, 1, 1, 1 }, .texture = tex_i.slot(), .sampler = h.heap.linear, .mode = .image });
    const run = try font.shape(h.gpa, "quads");
    defer run.deinit(h.gpa);
    try text.draw.run(&q, &atlas, &font, run, 12, 80 + font.ascent(), .{ 1, 1, 1, 1 });
    // Line primitive: a diagonal and a horizontal segment, 4 px wide, round caps.
    try q.line(120, 70, 190, 110, 4, .{ 0.3, 0.9, 0.4, 1 });
    try q.line(120, 115, 180, 115, 4, .{ 1, 1, 1, 1 });
    // Shadow under a small white card (bottom right).
    try q.shadow(150, 62, 30, 20, 4, 6, .{ 0, 0, 0, 0.9 });
    try q.rect(150, 58, 30, 20, .{ 1, 1, 1, 1 }, 4);
    // Clip: a full-target rect drawn through a rounded 50×26 window.
    const prev = q.pushClip(.{ .x = 60, .y = 92, .w = 50, .h = 26 }, 8);
    try q.rect(0, 0, 200, 120, .{ 0.8, 0.2, 0.8, 1 }, 0);
    q.popClip(prev);

    const cmd = try h.rec.begin(h.ctx);
    h.heap.bind(cmd);
    gpu.beginRendering(cmd, target.view, ext, gpu.color.srgbToLinear(.{ 0.05, 0.05, 0.07, 1 }));
    try q.draw(cmd, h.rec, gpu.fullRect(ext));
    cmd.endRendering();
    try h.rec.wait(h.ctx, try h.rec.submit(h.ctx, &.{}, &.{}));
    return target_id;
}
