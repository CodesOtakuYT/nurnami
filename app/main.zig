//! nurnami demo.
//!
//! Root surface: two viewports (animated left half, info text right half).
//! Children: a looping hardware-decoded video (Vulkan Video → YCbCr sampler → dmabuf,
//! scaled by the compositor), a solid-color layer (single-pixel buffer, no GPU work)
//! and a text panel subsurface with its own swapchain. Everything zero-copy with explicit sync, at the
//! output's fractional scale.
//!
//!   drag the panel with the left button · Space: raise/lower the solid layer
//!   H: hide/show the panel · S: toggle panel sync/desync · Escape: quit
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const scene = rtm.scene;
const vk = gpu.vk;
const fonts = @import("test_fonts");

/// Shared text resources for one device.
const Text = struct {
    lib: text.Font.Library,
    font: text.Font,
    font_scale: u32 = 120,
    atlas: text.Atlas,
    renderer: text.Renderer,
    gpa: std.mem.Allocator,

    fn init(t: *Text, gpa: std.mem.Allocator, dev: *rtm.Device) !void {
        t.lib = text.Font.Library.init();
        t.font = text.Font.init(&t.lib, fonts.inter_regular, 15);
        t.atlas = try text.Atlas.init(gpa);
        t.renderer = try text.Renderer.init(&dev.ctx, &dev.heap);
        t.gpa = gpa;
    }

    fn deinit(t: *Text, dev: *rtm.Device) void {
        t.renderer.deinit(&dev.ctx);
        t.atlas.deinit();
        t.font.deinit();
        t.lib.deinit();
    }

    /// Glyphs rasterized at device pixels: rebuild the face when the scale changes.
    fn atScale(t: *Text, scale120: u32) void {
        if (t.font_scale == scale120) return;
        t.font.deinit();
        t.font = text.Font.init(&t.lib, fonts.inter_regular, 15 * scale120 / 120);
        t.font_scale = scale120;
    }

    fn line(t: *Target, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
        const tx = t.text;
        const r = tx.font.shape(tx.gpa, s) catch return;
        defer r.deinit(tx.gpa);
        tx.renderer.run(&tx.atlas, &tx.font, r, 12 * t.k, t.y + tx.font.ascent(), t.color) catch return;
        t.y += tx.font.lineHeight();
    }

    const Target = struct { text: *Text, vt: scene.ViewTarget, k: f32, y: f32, color: [4]f32 };
};

const App = struct {
    rt: *rtm.Runtime,
    win: *rtm.Window,
    solid: *rtm.Layer,
    panel: *rtm.Layer,
    text: Text,
    t: f32 = 0,
    quit: bool = false,
    pointer: [2]f32 = .{ 0, 0 },
    drag: ?[2]f32 = null,
    panel_pos: [2]i32 = .{ 60, 80 },
    panel_sync: bool = false,
    frames: u64 = 0,

    // Left viewport: animated fill (a cleared view whose color changes each frame).
    fn animPrepare(ctx: *anyopaque, _: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        a.t += 0.02;
        a.text.renderer.begin(vt.timeline) catch |e| std.log.err("text: {t}", .{e}); // one renderer, several views per frame
        const s = 0.5 + 0.5 * @sin(a.t);
        a.win.root.views.items[0].clear = .{ 0.25 * s, 0.05, 0.3 * (1 - s), 1 };
    }

    fn animRender(_: *anyopaque, _: vk.CommandBufferProxy, _: scene.ViewTarget) void {}

    // Right viewport: live info.
    fn infoRender(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        a.frames += 1;
        a.text.atScale(vt.scale120);
        const k = @as(f32, @floatFromInt(vt.scale120)) / 120.0;
        var t: Text.Target = .{ .text = &a.text, .vt = vt, .k = k, .y = 12 * k, .color = .{ 0.85, 0.9, 1, 1 } };
        Text.line(&t, "nurnami", .{});
        Text.line(&t, "frame {d} · scale {d:.2}", .{ a.frames, k });
        if (a.win.root.presented()) |p| Text.line(&t, "refresh {d:.2} ms", .{@as(f32, @floatFromInt(p.refresh_ns)) / 1e6});
        Text.line(&t, "devices {d} · outputs {d}", .{ a.rt.devices.len, a.rt.display.outputs.items.len });
        t.color = .{ 0.55, 0.65, 0.75, 1 };
        Text.line(&t, "drag panel · Space restack · H hide", .{});
        Text.line(&t, "S sync/desync · Esc quit", .{});
        a.text.renderer.draw(cmd, &a.text.atlas, vt.area) catch |e| std.log.err("text draw: {t}", .{e});
    }

    fn panelRender(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        a.text.renderer.begin(vt.timeline) catch |e| std.log.err("text: {t}", .{e}); // the panel is its own surface/command buffer
        a.text.atScale(vt.scale120);
        const k = @as(f32, @floatFromInt(vt.scale120)) / 120.0;
        var t: Text.Target = .{ .text = &a.text, .vt = vt, .k = k, .y = 10 * k, .color = .{ 1, 1, 1, 1 } };
        Text.line(&t, "subsurface panel", .{});
        Text.line(&t, "mode {s}", .{if (a.panel_sync) "sync" else "desync"});
        Text.line(&t, "pointer {d:.0}, {d:.0}", .{ a.pointer[0], a.pointer[1] });
        a.text.renderer.draw(cmd, &a.text.atlas, vt.area) catch |e| std.log.err("text draw: {t}", .{e});
    }

    fn input(ctx: *anyopaque, e: scene.Event) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        switch (e) {
            .key => |k| if (k.pressed) switch (k.keysym) {
                0xff1b => a.quit = true,
                ' ' => if (a.win.root.children.items[a.win.root.children.items.len - 1] == a.solid) a.solid.lower() else a.solid.raise(),
                'h' => a.panel.setVisible(!a.panel.visible),
                's' => {
                    a.panel_sync = !a.panel_sync;
                    a.panel.setMode(if (a.panel_sync) .sync else .desync);
                },
                else => {},
            },
            else => {},
        }
    }

    fn panelInput(ctx: *anyopaque, e: scene.Event) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        switch (e) {
            .pointer_motion => |m| {
                a.pointer = .{ m.x, m.y };
                if (a.drag) |d| {
                    const k = @as(f32, @floatFromInt(a.panel.scale120)) / 120.0;
                    a.panel_pos[0] += @intFromFloat((m.x - d[0]) / k);
                    a.panel_pos[1] += @intFromFloat((m.y - d[1]) / k);
                    a.panel.move(a.panel_pos[0], a.panel_pos[1]);
                }
            },
            .pointer_button => |b| if (b.button == 272) {
                a.drag = if (b.pressed) a.pointer else null;
            },
            .pointer_leave => a.drag = null,
            else => input(ctx, e),
        }
    }
};

/// `nurnami <file>`: play a media file (audio master, frame-queue video) and print
/// playback statistics on exit (close the window, or SIGINT).
fn play(rt: *rtm.Runtime, path: []const u8) !void {
    // The layout outlives the layers bound to it: created first, freed last.
    const layout = rtm.flex.Node.init(.{ .justify = .center, .align_items = .center });
    defer layout.deinit();
    const win = try rtm.Window.create(rt, "nurnami", .{ .width = 1280, .height = 720, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer win.destroy();
    win.root.layout = layout;
    const p = try rtm.Player.create(rt, win.root, .{ .path = path, .width = 1280, .height = 720, .looping = false, .letterbox = layout });
    const t0 = rtm.sys.time.monotonicNs();
    while (!win.shouldClose() and !p.finished() and !rt.stopRequested()) try rt.tick();
    const secs = @as(f64, @floatFromInt(rtm.sys.time.monotonicNs() - t0)) / 1e9;
    const v = p.view;
    const st = v.syncStats();
    std.debug.print(
        \\played {d:.1} s: {d} vsyncs ({d:.1}/s), {d} blended, {d} frames from the decode thread ({d:.1}/s)
        \\A/V at scanout (last {d}): mean {d:.2} ms, worst {d:.2} ms; latency {d:.2} ms; audio underrun {d} frames
        \\
    , .{
        secs,                                                             v.shown,                                                         @as(f64, @floatFromInt(v.shown)) / secs,
        v.blended,                                                        p.video.received,                                                @as(f64, @floatFromInt(p.video.received)) / secs,
        if (st) |x| x.samples else 0,                                     if (st) |x| @as(f64, @floatFromInt(x.mean_ns)) / 1e6 else 0,
        if (st) |x| @as(f64, @floatFromInt(x.worst_ns)) / 1e6 else 0,      @as(f64, @floatFromInt(v.layer.latency())) / 1e6,                if (p.sound) |s| s.master().stream.underrun_frames else 0,
    });
}

pub const std_options = rtm.sys.log.options;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const rt = try rtm.Runtime.create(gpa);
    defer rt.destroy();
    const Args = struct {
        pub const about = "nurnami — runtime demo; with a file: play it and print playback statistics";
        pub const positional = .{"file"};
        pub const help = .{ .file = "media file to play (optional)" };
        file: ?[:0]const u8 = null,
    };
    const args = rtm.sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse std.process.exit(rtm.sys.cli.exitCode());
    if (args.file) |f| return play(rt, f);
    const dev = rt.preferredDevice();

    var app: App = undefined;
    app = .{ .rt = rt, .win = undefined, .solid = undefined, .panel = undefined, .text = undefined };
    try app.text.init(gpa, dev);
    defer app.text.deinit(dev);

    app.win = try rtm.Window.create(rt, "nurnami", .{ .width = 960, .height = 540, .content = .{ .views = .{ .background = .{ 0, 0, 0, 1 } } }, .device = dev });
    defer app.win.destroy();
    const root = app.win.root;
    _ = try root.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 480, .h = 540 }, .handler = .{ .ctx = &app, .prepare = App.animPrepare, .render = App.animRender, .input = App.input }, .clear = .{ 0, 0, 0, 1 } });
    _ = try root.addView(.{ .rect = .{ .x = 480, .y = 0, .w = 480, .h = 540 }, .handler = .{ .ctx = &app, .render = App.infoRender, .input = App.input }, .clear = .{ 0.06, 0.07, 0.1, 1 } });

    // Owned by its layer: destroyed with the window.
    _ = try rtm.Video.open(rt, root, @import("test_media").h264, true, .{ .x = 40, .y = 220, .width = 400, .height = 225 });
    app.solid = try root.addChild(.{ .x = 380, .y = 300, .width = 200, .height = 120, .content = .{ .solid = .{ 0.9, 0.6, 0.1, 1 } } });
    app.panel = try root.addChild(.{ .x = app.panel_pos[0], .y = app.panel_pos[1], .width = 300, .height = 90, .content = .{ .views = .{ .background = .{ 0.04, 0.05, 0.08, 0.92 } } } });
    _ = try app.panel.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 300, .h = 90 }, .handler = .{ .ctx = &app, .render = App.panelRender, .input = App.panelInput } });

    while (!app.win.shouldClose() and !app.quit and !rt.stopRequested()) try rt.tick();
}
