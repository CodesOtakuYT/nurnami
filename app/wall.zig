//! nurnami-wall — one decoded stream on many outputs, and many streams at once.
//!
//!   nurnami-wall <file>      (zig build wall -- <file>)
//!
//! Left: <file> whole (a Player: audio is the master clock), and below it the same
//! stream's R, G, B and luma — four more views of the *same* decode, each its own
//! subsurface, all following one clock. Right: four independent streams (HEVC
//! 10-bit, AV1, HEVC, H.264), each with its own decode thread.
//!
//! The window is a lib/shell window (title bar, edges). Everything is placed by
//! one flex tree in its content cell: cells are flex items; each video letterboxes
//! inside its cell; each cell's label is lib/ui text drawn where the tree put it.
//! Resize the window and everything reflows.
const std = @import("std");
const rtm = @import("runtime");
const flex = rtm.flex;
const lui = @import("ui");
const M = lui.Modifier;
const fonts = @import("test_fonts");
const test_media = @import("test_media");

pub const std_options = rtm.sys.log.options;

const Panel = enum { wall };
const Shell = @import("shell").Shell(Panel);

/// A cell's caption: drawn at its node's place.
const Label = struct { node: flex.Node, s: []const u8 };

const Wall = struct {
    labels: std.ArrayList(Label) = .empty,

    fn frame(_: *anyopaque, _: *lui.Ui) void {}
    fn panelLabel(_: Panel) []const u8 {
        return "Wall";
    }
    fn content(ctx: *anyopaque, u: *lui.Ui, _: Panel) void {
        const w: *Wall = @ptrCast(@alignCast(ctx));
        const area = u.box(M.init().fillMaxSize(), .{});
        defer area.end();
        for (w.labels.items, 0..) |l, i| {
            const r = l.node.absolute();
            u.key(i + 1);
            const chip = u.box(M.init().floatingOver().offsetBy(r.x + 6, r.y + 6).padding(.xy(8, 4)).background(.{ 0, 0, 0, 0.55 }).rounded(4), .{});
            defer chip.end();
            _ = u.text(.{}, l.s, .{ .face = .label });
        }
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
    const rt = try rtm.Runtime.create(gpa, .wayland);
    defer rt.destroy();

    var wall: Wall = .{};
    defer wall.labels.deinit(gpa);
    var shell: Shell = undefined;
    try shell.init(rt, .wall, .{
        .title = "nurnami-wall",
        .mode = .single,
        .size = .{ 1600, 900 },
        .background = .{ 0.06, 0.06, 0.07, 1 },
        .font = fonts.inter_regular,
        .host = .{ .ctx = &wall, .frame = Wall.frame, .label = Wall.panelLabel, .content = Wall.content },
    });
    defer shell.deinit(); // destroys every view, stream and the player
    shell.setTitle("nurnami-wall — one stream, many outputs; many streams");

    // ── layout: in the shell's content cell, below its title bar ────────────────
    const area = try shell.cell(.wall, 0);
    const root = flex.Node.init(.{ .direction = .row, .grow = 1, .padding = .{ .left = 8, .right = 8, .bottom = 8, .top = 8 + Shell.bar_h }, .gap = 8 });
    area.add(root);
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

    // ── one stream, five outputs ───────────────────────────────────────────────
    const player = try rtm.Player.create(rt, shell.win.root, .{ .path = args.file, .width = 640, .height = 360, .looping = true, .letterbox = main_cell });
    try wall.labels.append(gpa, .{ .node = main_cell, .s = "whole · audio master clock" });
    const comps = [_]struct { ch: rtm.media.Mixer.Channel, name: []const u8 }{
        .{ .ch = .red, .name = "same decode · R" },
        .{ .ch = .green, .name = "same decode · G" },
        .{ .ch = .blue, .name = "same decode · B" },
        .{ .ch = .luma, .name = "same decode · luma" },
    };
    for (comps, channel_cells) |cp, cc| {
        _ = try player.addView(shell.win.root, .{ .width = 320, .height = 180, .letterbox = cc, .channel = cp.ch });
        try wall.labels.append(gpa, .{ .node = cc, .s = cp.name });
    }

    // ── four more streams, each its own decode thread ──────────────────────────
    const others = [_]struct { path: []const u8, name: []const u8 }{
        .{ .path = test_media.hevc10, .name = "HEVC 10-bit · own decode" },
        .{ .path = test_media.av1, .name = "AV1 · own decode" },
        .{ .path = test_media.hevc, .name = "HEVC · own decode" },
        .{ .path = test_media.seek, .name = "H.264 · own decode" },
    };
    for (others, other_cells) |o, oc| {
        _ = try rtm.Video.open(rt, shell.win.root, o.path, true, .{ .width = 320, .height = 180, .letterbox = oc });
        try wall.labels.append(gpa, .{ .node = oc, .s = o.name });
    }
    shell.raiseUi(); // the labels and the title bar over the videos

    while (!shell.takeCloseRequest() and !rt.stopRequested()) {
        shell.update();
        try rt.tick();
    }
    return 0;
}
