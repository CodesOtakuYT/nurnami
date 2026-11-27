//! nurnami-edit's state and every command it understands. Input (keys, the
//! panel's controls) becomes an `Action`; `act` is the one place actions change
//! state. Editing itself is an editor.ProjectSession (a multi-track project, the
//! player playing it, thumbnails).
//!
//! Layout: the window root is a column — a row of the media bin's space, the
//! preview cell (grows; the video tracks are letterboxed in it) and the
//! inspector's space, over a fixed-height space for the timeline panel; one
//! transparent full-window views layer on top draws the bin, the inspector, the
//! panel, the preview handles and toasts (Ui).
const App = @This();
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const flex = rtm.flex;
const sys = rtm.sys;
const vector = rtm.vector;
const fonts = @import("test_fonts");
const icons = @import("icons");
const lui = @import("ui");
const editor = @import("editor");
const Ui = @import("Ui.zig");

/// The panel's height and the side columns' widths (logical px).
pub const panel_h = 300;
pub const bin_w = 260;
pub const inspector_w = 290;

pub const Action = union(enum) {
    toggle_pause,
    /// ±frames (pauses first).
    frame_step: i8,
    seek_by_s: f32,
    /// Timeline fraction.
    seek_to: f32,
    toggle_loop,
    edit: editor.ProjectSession.Op,
    quit,
};

rt: *rtm.Runtime,
io: std.Io,
home: []const u8,
dev: *rtm.Device,
win: *rtm.Window,
overlay: *rtm.Layer,
session: editor.ProjectSession = undefined,
view: editor.tracks.View = .{},

atlas: text.Atlas,
quads: gpu.Quads,
ui: lui.Ui,
ui_state: Ui.State = .{},
vectors: vector.Renderer,
toast: struct { buf: [128]u8 = undefined, len: usize = 0, until: i64 = 0, icon: []const u8 = icons.info } = .{},
loop: bool = false,
quit: bool = false,
/// The bin's selected file.
bin_selected: ?u32 = null,
/// A transform being dragged (handles, inspector sliders): shown live, applied
/// as one edit when the drag ends.
pending: ?struct { clip: u64, xf: @import("timeline").Project.Transform } = null,
/// The preview handles' drag: what it grabbed and where it started.
handle: ?struct { mode: enum { move, scale }, start_xf: @import("timeline").Project.Transform, start_ptr: [2]f32, start_box: [4]f32 } = null,

win_layout: flex.Node = undefined,
preview_cell: flex.Node = undefined,
overlay_layout: flex.Node = undefined,

pub const Options = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    files: []const [:0]const u8,
};

/// In place: views and the session point back at `a`.
pub fn init(a: *App, rt: *rtm.Runtime, o: Options) !void {
    const gpa = rt.gpa;
    const dev = rt.preferredDevice();
    a.* = .{
        .rt = rt,
        .io = o.io,
        .home = o.env.get("HOME") orelse return error.NoHome,
        .dev = dev,
        .win = undefined,
        .overlay = undefined,
        .atlas = try text.Atlas.init(gpa),
        .quads = try gpu.Quads.init(&dev.ctx, &dev.heap),
        .ui = lui.Ui.init(gpa, lui.Theme.dark(fonts.inter_regular)),
        .vectors = try vector.Renderer.init(&dev.ctx),
    };
    // Window: preview cell over the panel's space; the overlay over both.
    a.win_layout = flex.Node.init(.{ .direction = .column });
    const top = flex.Node.init(.{ .direction = .row, .grow = 1 });
    a.win_layout.add(top);
    top.add(flex.Node.init(.{ .width = .{ .points = bin_w } }));
    a.preview_cell = flex.Node.init(.{ .grow = 1, .justify = .center, .align_items = .center });
    top.add(a.preview_cell);
    top.add(flex.Node.init(.{ .width = .{ .points = inspector_w } }));
    a.win_layout.add(flex.Node.init(.{ .height = .{ .points = panel_h } }));
    a.overlay_layout = flex.Node.init(.{});
    a.win = try rtm.Window.create(rt, "nurnami-edit", .{ .width = 1600, .height = 900, .content = .{ .solid = .{ 0.06, 0.06, 0.07, 1 } } });
    a.win.root.layout = a.win_layout;
    const overlay_node = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } });
    a.win_layout.add(overlay_node);
    a.overlay = try a.win.root.addChild(.{ .width = 1600, .height = 900, .node = overlay_node, .content = .{ .views = .{ .background = .{ 0, 0, 0, 0 } } } });
    const fill = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } });
    a.overlay_layout.add(fill);
    a.overlay.layout = a.overlay_layout;
    _ = try a.overlay.addView(.{ .node = fill, .handler = .{ .ctx = a, .prepare = Ui.prepare, .render = Ui.render, .input = Ui.input } });

    const files = try gpa.alloc([]const u8, o.files.len);
    defer gpa.free(files);
    for (files, o.files) |*d, f| d.* = f;
    a.session = try editor.ProjectSession.init(gpa, &dev.ctx, &dev.heap, .{ .files = files, .parent = a.win.root, .letterbox = a.preview_cell, .width = 1280, .height = 720 }, .{ .ctx = a, .say = say });
    a.overlay.raise(); // the panel stays above the video lanes
    a.player().setPaused(true); // an editor opens paused
    const title = try std.fmt.allocPrintSentinel(gpa, "{s}{s} — nurnami-edit", .{ std.fs.path.basename(o.files[0]), if (o.files.len > 1) " …" else "" }, 0);
    defer gpa.free(title);
    a.win.wl_window.setTitle(title);
}

pub fn deinit(a: *App) void {
    a.session.deinit();
    a.win.destroy(); // the player and the overlay live in its tree
    a.dev.ctx.device.deviceWaitIdle() catch {};
    a.win_layout.deinit();
    a.overlay_layout.deinit();
    a.quads.deinit();
    a.atlas.deinit();
    a.ui.releasePictures(&a.dev.ctx, &a.dev.heap);
    a.ui.deinit();
    a.vectors.deinit(&a.dev.ctx);
}

pub fn player(a: *const App) *rtm.Player {
    return a.session.player;
}

pub fn say(ctx: *anyopaque, note: editor.Session.Note, msg: []const u8) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    a.toastf(switch (note) {
        .split => icons.scissors,
        .removed => icons.trash,
        .trimmed_in => icons.@"arrow-right-to-line",
        .trimmed_out => icons.@"arrow-left-to-line",
        .moved => icons.@"move-horizontal",
        .undone => icons.undo,
        .redone => icons.redo,
        .nothing => icons.info,
        .refused, .failed => icons.@"circle-alert",
        .exporting => icons.@"file-video",
        .exported => icons.@"circle-check",
    }, "{s}", .{msg});
}

pub fn toastf(a: *App, icon: []const u8, comptime f: []const u8, args: anytype) void {
    a.toast.icon = icon;
    const s = std.fmt.bufPrint(&a.toast.buf, f, args) catch a.toast.buf[0..0];
    a.toast.len = s.len;
    a.toast.until = sys.time.monotonicNs() + 1800 * std.time.ns_per_ms;
}

pub fn act(a: *App, action: Action) void {
    a.actOrFail(action) catch |e| a.toastf(icons.@"circle-alert", "Failed: {t}", .{e});
}

fn actOrFail(a: *App, action: Action) !void {
    const p = a.player();
    switch (action) {
        .toggle_pause => {
            if (p.finished()) {
                try p.seek(0, .exact);
                p.setPaused(false);
                return;
            }
            p.setPaused(!p.paused());
        },
        .frame_step => |d| {
            p.setPaused(true);
            try p.seek(p.position() + d * a.session.frameNs(), .exact);
        },
        .seek_by_s => |s| try p.seek(p.position() + @as(i64, @intFromFloat(s * std.time.ns_per_s)), .exact),
        .seek_to => |f| try p.seek(@intFromFloat(std.math.clamp(f, 0, 1) * @as(f32, @floatFromInt(p.duration()))), .exact),
        .toggle_loop => {
            a.loop = !a.loop;
            try p.setLooping(a.loop);
            a.toastf(if (a.loop) icons.repeat else icons.@"repeat-off", "{s}", .{if (a.loop) "Loop on" else "Loop off"});
        },
        .edit => |op| try a.session.apply(op),
        .quit => a.quit = true,
    }
}

/// Per frame, before the runtime ticks: files dropped on the window go into the
/// bin.
pub fn update(a: *App) !void {
    const drops = try a.win.takeDrops();
    defer {
        for (drops) |d| a.rt.gpa.free(d);
        a.rt.gpa.free(drops);
    }
    if (drops.len > 0) {
        const files = try a.rt.gpa.alloc([]const u8, drops.len);
        defer a.rt.gpa.free(files);
        for (files, drops) |*f, d| f.* = d;
        _ = try a.session.importFiles(files);
    }

    Ui.update(a);
}
