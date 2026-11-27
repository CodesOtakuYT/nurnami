//! nurnami-edit's state and every command it understands. Input (keys, the
//! panel's controls) becomes an `Action`; `act` is the one place actions change
//! state. Editing itself is an editor.ProjectSession (a multi-track project, the
//! player playing it, thumbnails).
//!
//! Layout: docked panels (lib/ui Dock: media, preview, inspector, timeline —
//! resizable, movable, tabbable) drawn by one transparent full-window views layer
//! (Ui); the composited video sits in a cell the preview panel's rect places each
//! frame, under that layer.
const App = @This();
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const flex = rtm.flex;
const sys = rtm.sys;
const vector = rtm.vector;
const media = rtm.media;
const fonts = @import("test_fonts");
const icons = @import("icons");
const lui = @import("ui");
const editor = @import("editor");
const Ui = @import("Ui.zig");

pub const Panel = enum { media, source, preview, inspector, timeline };

pub const Action = union(enum) {
    toggle_pause,
    /// ±frames (pauses first).
    frame_step: i8,
    seek_by_s: f32,
    /// Timeline fraction.
    seek_to: f32,
    toggle_loop,
    /// The program monitor back to the whole frame.
    fit_view,
    /// The camera in the source monitor (a preview to record from), and out.
    camera_open,
    camera_close,
    /// Recording from it: start; stop (the file goes into the media bin).
    camera_record,
    camera_stop,
    /// Timeline zoom: ×factor about the playhead; 0 = fit the project.
    zoom: f32,
    edit: editor.ProjectSession.Op,
    /// The source monitor: the bin file `open` in it; play, step, scrub, mark
    /// in / out, and put the marked span on the timeline.
    source_open: u32,
    source_toggle,
    source_step: i8,
    source_seek: struct { frac: f32, scrub: bool = false },
    source_mark_in,
    source_mark_out,
    source_insert,
    source_overwrite,
    quit,
};

rt: *rtm.Runtime,
io: std.Io,
home: []const u8,
dev: *rtm.Device,
win: *rtm.Window,
overlay: *rtm.Layer,
session: editor.ProjectSession = undefined,
dock: lui.Dock(Panel) = .{},
/// The preview cell's place as last set (window logical: x, y, w, h).
preview_at: [4]f32 = .{ 0, 0, 0, 0 },
/// The source monitor: a player of one bin file, its marks, its cell.
source: ?struct { player: *rtm.Player, file: u32, in: ?i64 = null, out: ?i64 = null } = null,
source_cell: flex.Node = undefined,
/// A file to show in the source monitor: opened in `update`, outside the UI's
/// frame (replacing a player destroys its layer, which can't happen while the
/// frame is being prepared).
source_pending: ?u32 = null,
/// The camera, open in the source monitor (to record from).
camera: ?*editor.CameraRecorder = null,
/// A title's words being edited in place (double-click on it in the program
/// monitor): applied on Enter or when the field loses focus, dropped on Esc.
title_edit: ?struct { clip: u64, buf: lui.widgets.TextBuffer = .{}, frames: u32 = 0 } = null,
source_at: [4]f32 = .{ 0, 0, 0, 0 },
/// The panel keys go to (the last one pressed in).
focus: Panel = .preview,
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
/// The preview handles' drag: what it grabbed, where it started (the grab area
/// stays there while dragging: its pointer is relative to it).
handle: ?struct { mode: enum { move, scale, rotate }, start_xf: @import("timeline").Project.Transform, start_ptr: [2]f32, area: [4]f32, from_area: bool = false } = null,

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
    a.win_layout = flex.Node.init(.{});
    // Placed each frame where the preview panel is (see update).
    a.preview_cell = flex.Node.init(.{ .absolute = true, .width = .{ .points = 1 }, .height = .{ .points = 1 } });
    a.win_layout.add(a.preview_cell);
    a.source_cell = flex.Node.init(.{ .absolute = true, .width = .{ .points = 1 }, .height = .{ .points = 1 } });
    a.win_layout.add(a.source_cell);
    // (media | source | program | inspector) over the timeline.
    const d = &a.dock;
    const row = d.split(false, 0.15, d.leaf(&.{.media}), d.split(false, 0.45, d.leaf(&.{.source}), d.split(false, 0.72, d.leaf(&.{.preview}), d.leaf(&.{.inspector}))));
    d.setRoot(d.split(true, 0.64, row, d.leaf(&.{.timeline})));
    a.overlay_layout = flex.Node.init(.{});
    a.win = try rtm.Window.create(rt, "nurnami-edit", .{ .width = 1600, .height = 900, .content = .{ .solid = .{ 0.012, 0.012, 0.016, 1 } } });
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
    for (files, o.files) |*dst, f| dst.* = f;
    a.session = try editor.ProjectSession.init(gpa, &dev.ctx, &dev.heap, .{ .files = files, .parent = a.win.root, .letterbox = a.preview_cell, .width = 1280, .height = 720, .font = fonts.inter_regular }, .{ .ctx = a, .say = say });
    a.session.attach(); // at its final address now
    a.overlay.raise(); // the panel stays above the video lanes
    a.player().setPaused(true); // an editor opens paused
    const title = try std.fmt.allocPrintSentinel(gpa, "{s}{s} — nurnami-edit", .{ std.fs.path.basename(o.files[0]), if (o.files.len > 1) " …" else "" }, 0);
    defer gpa.free(title);
    a.win.wl_window.setTitle(title);
}

pub fn deinit(a: *App) void {
    if (a.camera) |c| {
        a.cameraStop() catch {};
        c.destroy();
    }
    if (a.source) |src| src.player.destroy();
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
            if (a.source) |src| src.player.setPaused(true);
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
        .fit_view => a.player().fitView(),
        .camera_open => if (a.camera == null) {
            // The source monitor shows the camera instead of a file.
            if (a.source) |src| {
                src.player.destroy();
                a.source = null;
            }
            a.camera = editor.CameraRecorder.start(a.rt.gpa, a.rt, a.win.root.device) catch |e| {
                a.toastf(icons.@"circle-alert", "No camera: {t}", .{e});
                return;
            };
        },
        .camera_close => if (a.camera) |c| {
            if (c.state() == .recording) try a.cameraStop();
            c.destroy();
            a.camera = null;
        },
        .camera_record => if (a.camera) |c| {
            const path = try a.session.freshPath("{s}", "camera");
            c.record(path) catch |e| {
                a.rt.gpa.free(path);
                a.toastf(icons.@"circle-alert", "Can't record: {t}", .{e});
                return;
            };
            a.toastf(icons.circle, "Recording {s}", .{std.fs.path.basename(path)});
        },
        .camera_stop => try a.cameraStop(),
        .toggle_loop => {
            a.loop = !a.loop;
            try p.setLooping(a.loop);
            a.toastf(if (a.loop) icons.repeat else icons.@"repeat-off", "{s}", .{if (a.loop) "Loop on" else "Loop off"});
        },
        .zoom => |k| if (k == 0) {
            a.view.fit = true;
        } else {
            a.view.fit = false;
            const head = a.session.playhead();
            const hx = @as(f64, @floatFromInt(head - a.view.start)) / a.view.ns_per_px;
            a.view.ns_per_px = std.math.clamp(a.view.ns_per_px / k, 1e5, 1e10);
            a.view.start = @max(0, head - @as(i64, @intFromFloat(hx * a.view.ns_per_px)));
        },
        .edit => |op| try a.session.apply(op),
        .source_open => |i| a.source_pending = i,
        .source_toggle => if (a.source) |src| {
            const sp = src.player;
            if (sp.finished()) try sp.seek(src.in orelse 0, .exact);
            const play = sp.paused() or sp.finished();
            if (play) a.player().setPaused(true); // one monitor plays at a time
            sp.setPaused(!play);
        },
        .source_step => |d| if (a.source) |src| {
            src.player.setPaused(true);
            const f = src.player.view.queue.fps_ns;
            try src.player.seek(src.player.position() + d * (if (f > 0) f else std.time.ns_per_s / 30), .exact);
        },
        .source_seek => |sk| if (a.source) |src| try src.player.seek(@intFromFloat(std.math.clamp(sk.frac, 0, 1) * @as(f32, @floatFromInt(src.player.duration()))), if (sk.scrub) .scrub else .exact),
        .source_mark_in => if (a.source) |*src| {
            src.in = src.player.shown() orelse src.player.position();
            if (src.out) |o| if (o <= src.in.?) {
                src.out = null;
            };
        },
        .source_mark_out => if (a.source) |*src| {
            const f = src.player.view.queue.fps_ns;
            src.out = (src.player.shown() orelse src.player.position()) + @divTrunc(if (f > 0) f else std.time.ns_per_s / 30, 2);
            if (src.in) |i| if (i >= src.out.?) {
                src.in = null;
            };
        },
        .source_insert, .source_overwrite => if (a.source) |src| {
            const span: editor.ProjectSession.Span = .{ .source = src.file, .in = src.in orelse 0, .out = src.out orelse a.session.project.sources.items[src.file].duration };
            try a.session.apply(if (action == .source_insert) .{ .insert = span } else .{ .overwrite = span });
        },
        .quit => a.quit = true,
    }
}

/// The bin file `i` in the source monitor (paused at its start, marks cleared).
fn openSource(a: *App, i: u32) !void {
    if (a.source) |src| {
        if (src.file == i) return;
        src.player.destroy();
        a.source = null;
    }
    const src = a.session.project.sources.items[i];
    const path = src.path;
    // An audio-only file plays as a project of its one audio track (the picture
    // stays black: its waveform is drawn over it).
    const p = if (src.has_video) try rtm.Player.create(a.rt, a.win.root, .{ .path = path, .width = 1280, .height = 720, .looping = false, .letterbox = a.source_cell }) else blk: {
        const gpa = a.rt.gpa;
        const whole = try media.EditList.init(gpa, &.{.{ .in = 0, .out = src.duration }});
        defer whole.deinit(gpa);
        const nothing = try media.EditList.init(gpa, &.{.{ .source = media.EditList.gap, .in = 0, .out = src.duration }});
        defer nothing.deinit(gpa);
        break :blk try rtm.Player.createProject(a.rt, a.win.root, .{ .paths = &.{path}, .video = &.{nothing}, .audio = &.{.{ .list = whole }}, .canvas = .{ 64, 36 }, .width = 64, .height = 36, .letterbox = a.source_cell, .transforms = .{ .ctx = a, .at = noTransform } });
    };
    p.setPaused(true);
    a.overlay.raise(); // the panels stay above it
    a.source = .{ .player = p, .file = i };
}

/// The recording finished and into the media bin.
fn cameraStop(a: *App) !void {
    const c = a.camera orelse return;
    if (c.state() != .recording) return;
    const path = c.stop() catch |e| {
        a.toastf(icons.@"circle-alert", "Recording failed: {t}", .{e});
        return;
    };
    defer a.rt.gpa.free(path);
    _ = try a.session.importFiles(&.{path});
    a.toastf(icons.@"circle-check", "Recorded {s} — in the media bin", .{std.fs.path.basename(path)});
}

fn noTransform(_: *anyopaque, _: usize, _: i64) media.Composite.Transform {
    return .{};
}

/// Monitor `cell`'s place: where the dock shows panel `p` (1×1 when hidden).
fn placeCell(a: *App, cell: flex.Node, p: Panel, last: *[4]f32) void {
    const r = a.dock.rectOf(p) orelse lui.Ui.Rect{ .x = 0, .y = 0, .w = 1, .h = 1 };
    // The monitors' controls take the panel's bottom 44 px (source) — the picture
    // above them.
    const ctl: f32 = if (p == .source or p == .preview) 44 else 0;
    const at: [4]f32 = .{ r.x, r.y, @max(1, r.w), @max(1, r.h - ctl) };
    if (std.meta.eql(at, last.*)) return;
    last.* = at;
    cell.setStyle(.{ .absolute = true, .inset = .{ .left = at[0], .top = at[1] }, .width = .{ .points = at[2] }, .height = .{ .points = at[3] } });
}

/// Per frame, before the runtime ticks: the monitors follow their panels; files
/// dropped on the window go into the bin.
pub fn update(a: *App) !void {
    a.session.poll();
    if (a.camera) |c| _ = c.update() catch |e| {
        a.toastf(icons.@"circle-alert", "Camera: {t}", .{e});
        c.destroy();
        a.camera = null;
    };
    if (a.source_pending) |i| {
        a.source_pending = null;
        a.openSource(i) catch |e| a.toastf(icons.@"circle-alert", "Can't open it: {t}", .{e});
    }
    a.placeCell(a.preview_cell, .preview, &a.preview_at);
    a.placeCell(a.source_cell, .source, &a.source_at);
    // One monitor plays at a time.
    if (a.source) |src| if (!src.player.paused() and !a.player().paused()) src.player.setPaused(true);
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
