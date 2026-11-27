//! nurnami demo.
//!
//! A lib/shell window (title bar, edges): its interface draws an animated left
//! half and live info on the right (lib/ui). Child layers: a looping
//! hardware-decoded video (Vulkan Video → YCbCr sampler → dmabuf, scaled by the
//! compositor), a solid-color layer (single-pixel buffer, no GPU work) and a text
//! panel subsurface with its own swapchain. Everything zero-copy with explicit
//! sync, at the output's fractional scale.
//!
//!   drag the panel with the left button · Space: raise/lower the solid layer
//!   H: hide/show the panel · S: toggle panel sync/desync · Escape: quit
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const scene = rtm.scene;
const vk = gpu.vk;
const lui = @import("ui");
const M = lui.Modifier;
const fonts = @import("test_fonts");

const Panel = enum { demo };
const Shell = @import("shell").Shell(Panel);

/// The panel subsurface's own text (it draws into its own swapchain, so it
/// can't share the interface's frame): glyphs at the panel's scale.
const PanelText = struct {
    lib: text.Font.Library,
    font: text.Font,
    font_scale: u32 = 120,
    atlas: text.Atlas,
    quads: gpu.Quads,
    gpa: std.mem.Allocator,

    fn init(t: *PanelText, gpa: std.mem.Allocator, dev: *rtm.Device) !void {
        t.lib = text.Font.Library.init();
        t.font = text.Font.init(&t.lib, fonts.inter_regular, 15);
        t.atlas = try text.Atlas.init(gpa);
        t.quads = try gpu.Quads.init(&dev.ctx, &dev.heap);
        t.gpa = gpa;
    }

    fn deinit(t: *PanelText) void {
        t.quads.deinit();
        t.atlas.deinit();
        t.font.deinit();
        t.lib.deinit();
    }

    /// Glyphs rasterized at device pixels: rebuild the face when the scale changes.
    fn atScale(t: *PanelText, scale120: u32) void {
        if (t.font_scale == scale120) return;
        t.font.deinit();
        t.font = text.Font.init(&t.lib, fonts.inter_regular, 15 * scale120 / 120);
        t.font_scale = scale120;
    }

    fn line(t: *PanelText, y: *f32, k: f32, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
        const r = t.font.shape(t.gpa, s) catch return;
        defer r.deinit(t.gpa);
        text.draw.run(&t.quads, &t.atlas, &t.font, r, 12 * k, y.* + t.font.ascent(), .{ 1, 1, 1, 1 }) catch return;
        y.* += t.font.lineHeight();
    }
};

const App = struct {
    rt: *rtm.Runtime,
    shell: Shell = undefined,
    solid: *rtm.Layer = undefined,
    panel: *rtm.Layer = undefined,
    text: PanelText = undefined,
    t: f32 = 0,
    quit: bool = false,
    /// Where the panel is dragged from (pointer, logical).
    drag: ?[2]f32 = null,
    panel_pos: [2]i32 = .{ 60, 80 },
    panel_sync: bool = false,
    frames: u64 = 0,

    fn panelLabel(_: Panel) []const u8 {
        return "Demo";
    }

    fn frame(ctx: *anyopaque, u: *lui.Ui) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        for (u.keys()) |k| if (!k.repeat) switch (k.keysym) {
            0xff1b => a.quit = true,
            ' ' => {
                if (a.shell.win.root.children.items[a.shell.win.root.children.items.len - 1] == a.solid) a.solid.lower() else a.solid.raise();
                a.shell.raiseUi();
            },
            'h' => a.panel.setVisible(!a.panel.visible),
            's' => {
                a.panel_sync = !a.panel_sync;
                a.panel.setMode(if (a.panel_sync) .sync else .desync);
            },
            else => {},
        };
    }

    /// Left: an animated fill; right: live info; over the panel, its drag handle.
    fn content(ctx: *anyopaque, u: *lui.Ui, _: Panel) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        a.frames += 1;
        a.t += 0.02;
        u.animating = true;
        const s = 0.5 + 0.5 * @sin(a.t);
        const row = u.row(M.init().fillMaxSize(), .{});
        {
            u.spacer(M.init().weighted(1).fillMaxHeight().background(.{ 0.25 * s, 0.05, 0.3 * (1 - s), 0.35 }));
            const info = u.column(M.init().weighted(1).fillMaxHeight().background(.{ 0.06, 0.07, 0.1, 0.5 }).padding(.{ .left = 12, .top = 12 + a.shell.topInset() }), .{ .spacing = 2 });
            defer info.end();
            const dim: lui.Ui.TextStyle = .{ .color = .{ 0.55, 0.65, 0.75, 1 } };
            _ = u.text(.{}, "nurnami", .{});
            u.textf(.{}, .{}, "frame {d} · scale {d:.2}", .{ a.frames, u.scale });
            if (a.shell.win.root.presented()) |p| u.textf(.{}, .{}, "refresh {d:.2} ms", .{@as(f32, @floatFromInt(p.refresh_ns)) / 1e6});
            u.textf(.{}, .{}, "devices {d} · outputs {d}", .{ a.rt.devices.len, a.rt.platform.outputCount() });
            _ = u.text(.{}, "drag panel · Space restack · H hide", dim);
            _ = u.text(.{}, "S sync/desync · Esc quit", dim);
        }
        row.end();
        if (!a.panel.visible) return;
        // The panel's drag handle (the interface is above the subsurfaces).
        const handle = u.box(M.init().floatingOver().offsetBy(@floatFromInt(a.panel_pos[0]), @floatFromInt(a.panel_pos[1])).size(300, 90).hoverable().withCursor(.grab), .{});
        defer handle.end();
        const it = handle.interaction;
        if (it.began) a.drag = u.pointer;
        if (it.pressed) if (a.drag) |d| if (u.pointer) |p| {
            a.panel_pos[0] += @intFromFloat(p[0] - d[0]);
            a.panel_pos[1] += @intFromFloat(p[1] - d[1]);
            a.drag = .{ d[0] + @trunc(p[0] - d[0]), d[1] + @trunc(p[1] - d[1]) };
            a.panel.move(a.panel_pos[0], a.panel_pos[1]);
        };
        if (!it.pressed) a.drag = null;
    }

    fn panelRender(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        a.text.atScale(vt.scale120);
        const k = @as(f32, @floatFromInt(vt.scale120)) / 120.0;
        var y = 10 * k;
        a.text.line(&y, k, "subsurface panel", .{});
        a.text.line(&y, k, "mode {s}", .{if (a.panel_sync) "sync" else "desync"});
        a.text.line(&y, k, "at {d}, {d}", .{ a.panel_pos[0], a.panel_pos[1] });
        a.text.quads.draw(cmd, vt.rec, vt.area) catch |e| std.log.err("text draw: {t}", .{e});
    }
};

fn noFrame(_: *anyopaque, _: *lui.Ui) void {}
fn noContent(_: *anyopaque, _: *lui.Ui, _: Panel) void {}

/// `nurnami <file>`: play a media file (audio master, frame-queue video) and print
/// playback statistics on exit (close the window, or SIGINT).
fn play(rt: *rtm.Runtime, path: []const u8) !void {
    var shell: Shell = undefined;
    try shell.init(rt, .demo, .{ .title = "nurnami", .mode = .single, .size = .{ 1280, 720 }, .background = .{ 0, 0, 0, 1 }, .font = fonts.inter_regular, .host = .{ .ctx = &shell, .frame = noFrame, .label = App.panelLabel, .content = noContent } });
    defer shell.deinit();
    const p = try rtm.Player.create(rt, shell.win.root, .{ .path = path, .width = 1280, .height = 720, .looping = false, .letterbox = try shell.cell(.demo, 0) });
    shell.raiseUi();
    const t0 = rtm.sys.time.monotonicNs();
    while (!shell.takeCloseRequest() and !p.finished() and !rt.stopRequested()) {
        shell.update();
        try rt.tick();
    }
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
        if (st) |x| @as(f64, @floatFromInt(x.worst_ns)) / 1e6 else 0,      @as(f64, @floatFromInt(v.layer.?.latency())) / 1e6,                if (p.sound) |s| s.master().stream.underrun_frames else 0,
    });
}

pub const std_options = rtm.sys.log.options;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const rt = try rtm.Runtime.create(gpa, .wayland);
    defer rt.destroy();
    const Args = struct {
        pub const about = "nurnami — runtime demo; with a file: play it and print playback statistics";
        pub const positional = .{"file"};
        pub const help = .{ .file = "media file to play (optional)" };
        file: ?[:0]const u8 = null,
    };
    const args = rtm.sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse std.process.exit(rtm.sys.cli.exitCode());
    if (args.file) |f| return play(rt, f);

    var app: App = .{ .rt = rt };
    try app.shell.init(rt, .demo, .{ .title = "nurnami", .mode = .single, .size = .{ 960, 540 }, .background = .{ 0, 0, 0, 1 }, .font = fonts.inter_regular, .host = .{ .ctx = &app, .frame = App.frame, .label = App.panelLabel, .content = App.content } });
    // The panel's text outlives the frames using it: freed after the shell
    // (whose deinit destroys the window and waits for the GPU).
    try app.text.init(gpa, app.shell.dev);
    defer app.text.deinit();
    defer app.shell.deinit();
    const root = app.shell.win.root;

    // Owned by their layers: destroyed with the window.
    _ = try rtm.Video.open(rt, root, @import("test_media").h264, true, .{ .x = 40, .y = 220, .width = 400, .height = 225 });
    app.solid = try root.addChild(.{ .x = 380, .y = 300, .width = 200, .height = 120, .content = .{ .solid = .{ 0.9, 0.6, 0.1, 1 } } });
    app.panel = try root.addChild(.{ .x = app.panel_pos[0], .y = app.panel_pos[1], .width = 300, .height = 90, .content = .{ .views = .{ .background = .{ 0.04, 0.05, 0.08, 0.92 } } } });
    _ = try app.panel.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 300, .h = 90 }, .handler = .{ .ctx = &app, .render = App.panelRender } });
    app.shell.raiseUi();

    while (!app.shell.takeCloseRequest() and !app.quit and !rt.stopRequested()) {
        app.shell.update();
        try rt.tick();
    }
}
