//! nurnami-wall — one decoded stream on many outputs, and many streams at once.
//!
//!   nurnami-wall <file>      (zig build wall -- <file>)
//!
//! Left: <file> whole (a Player: audio is the master clock), and below it the same
//! stream's R, G, B and luma — four more views of the *same* decode, each its own
//! subsurface, all following one clock. Right: four independent streams (HEVC
//! 10-bit, AV1, HEVC, H.264), each with its own decode thread.
//!
//! Everything is placed by one flex tree on the window's root layer: cells are flex
//! items; each video letterboxes inside its cell; each label is a small text layer
//! positioned in the same tree. Resize the window and everything reflows.
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const scene = rtm.scene;
const flex = rtm.flex;
const vk = gpu.vk;
const fonts = @import("test_fonts");
const test_media = @import("test_media");

pub const std_options = rtm.sys.log.options;

const Labels = struct {
    lib: text.Font.Library,
    font: text.Font,
    atlas: text.Atlas,
    renderer: text.Renderer,
    gpa: std.mem.Allocator,
    /// The label each layer shows (indexed by the view's handler ctx).
    items: std.ArrayList(Item) = .empty,

    const Item = struct { labels: *Labels, s: []const u8 };

    fn prepare(ctx: *anyopaque, _: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const it: *Item = @ptrCast(@alignCast(ctx));
        it.labels.renderer.begin(vt.timeline) catch |e| std.log.err("label: {t}", .{e});
    }

    fn render(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const it: *Item = @ptrCast(@alignCast(ctx));
        const l = it.labels;
        const k = @as(f32, @floatFromInt(vt.scale120)) / 120.0;
        const run = l.font.shape(l.gpa, it.s) catch return;
        defer run.deinit(l.gpa);
        l.renderer.run(&l.atlas, &l.font, run, 8 * k, 4 * k + l.font.ascent(), .{ 1, 1, 1, 1 }) catch return;
        l.renderer.draw(cmd, &l.atlas, vt.area) catch |e| std.log.err("label: {t}", .{e});
    }
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const Args = struct {
        pub const about = "nurnami-wall — one decoded stream on many outputs, and many streams at once";
        pub const positional = .{"file"};
        pub const help = .{ .file = "media file (shown whole + per channel)" };
        file: [:0]const u8,
    };
    const args = rtm.sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return rtm.sys.cli.exitCode();
    const rt = try rtm.Runtime.create(gpa);
    defer rt.destroy();
    const dev = rt.preferredDevice();

    var labels: Labels = .{ .lib = text.Font.Library.init(), .font = undefined, .atlas = undefined, .renderer = undefined, .gpa = gpa };
    defer labels.lib.deinit();
    labels.font = text.Font.init(&labels.lib, fonts.inter_regular, 15);
    defer labels.font.deinit();
    labels.atlas = try text.Atlas.init(gpa);
    defer labels.atlas.deinit();
    labels.renderer = try text.Renderer.init(&dev.ctx, &dev.heap);
    defer labels.renderer.deinit(&dev.ctx);
    try labels.items.ensureTotalCapacity(gpa, 16); // stable addresses (handler ctx)
    defer labels.items.deinit(gpa);

    // ── layout (outlives the layers bound to it) ───────────────────────────────
    const root = flex.Node.init(.{ .direction = .row, .padding = flex.Edges.all(8), .gap = 8 });
    defer root.deinit();
    const left = flex.Node.init(.{ .grow = 3, .gap = 8 });
    root.add(left);
    const right = flex.Node.init(.{ .grow = 1, .gap = 8 });
    root.add(right);
    const cell = struct {
        fn f(parent: flex.Node, grow: f32) flex.Node {
            const n = flex.Node.init(.{ .grow = grow, .basis = .{ .points = 0 }, .justify = .center, .align_items = .center });
            parent.add(n);
            return n;
        }
    }.f;
    const main_cell = cell(left, 3);
    const channels = flex.Node.init(.{ .direction = .row, .grow = 1, .basis = .{ .points = 0 }, .gap = 8 });
    left.add(channels);
    const channel_cells = [_]flex.Node{ cell(channels, 1), cell(channels, 1), cell(channels, 1), cell(channels, 1) };
    const other_cells = [_]flex.Node{ cell(right, 1), cell(right, 1), cell(right, 1), cell(right, 1) };

    const win = try rtm.Window.create(rt, "nurnami-wall", .{ .width = 1600, .height = 900, .content = .{ .solid = .{ 0.06, 0.06, 0.07, 1 } } });
    defer win.destroy(); // destroys every view, label, stream and the player
    win.root.layout = root;
    win.wl_window.setTitle("nurnami-wall — one stream, many outputs; many streams");

    const Label = struct {
        fn add(l: *Labels, parent: *rtm.Layer, in: flex.Node, s: []const u8) !void {
            const node = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 6, .top = 6 }, .width = .{ .points = 230 }, .height = .{ .points = 26 } });
            in.add(node);
            const layer = try parent.addChild(.{ .width = 230, .height = 26, .node = node, .content = .{ .views = .{ .background = .{ 0, 0, 0, 0.55 } } } });
            l.items.appendAssumeCapacity(.{ .labels = l, .s = s });
            const it = &l.items.items[l.items.items.len - 1];
            _ = try layer.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 230, .h = 26 }, .handler = .{ .ctx = it, .prepare = Labels.prepare, .render = Labels.render } });
        }
    };

    // ── one stream, five outputs ───────────────────────────────────────────────
    const player = try rtm.Player.create(rt, win.root, .{ .path = args.file, .width = 640, .height = 360, .looping = true, .letterbox = main_cell });
    try Label.add(&labels, win.root, main_cell, "whole · audio master clock");
    const comps = [_]struct { ch: rtm.media.Mixer.Channel, name: []const u8 }{
        .{ .ch = .red, .name = "same decode · R" },
        .{ .ch = .green, .name = "same decode · G" },
        .{ .ch = .blue, .name = "same decode · B" },
        .{ .ch = .luma, .name = "same decode · luma" },
    };
    for (comps, channel_cells) |cp, cc| {
        _ = try player.addView(win.root, .{ .width = 320, .height = 180, .letterbox = cc, .channel = cp.ch });
        try Label.add(&labels, win.root, cc, cp.name);
    }

    // ── four more streams, each its own decode thread ──────────────────────────
    const others = [_]struct { path: []const u8, name: []const u8 }{
        .{ .path = test_media.hevc10, .name = "HEVC 10-bit · own decode" },
        .{ .path = test_media.av1, .name = "AV1 · own decode" },
        .{ .path = test_media.hevc, .name = "HEVC · own decode" },
        .{ .path = test_media.seek, .name = "H.264 · own decode" },
    };
    for (others, other_cells) |o, oc| {
        _ = try rtm.Video.open(rt, win.root, o.path, true, .{ .width = 320, .height = 180, .letterbox = oc });
        try Label.add(&labels, win.root, oc, o.name);
    }

    while (!win.shouldClose() and !rt.stopRequested()) try rt.tick();
    dev.ctx.device.deviceWaitIdle() catch {}; // text resources outlive the frames using them
    return 0;
}
