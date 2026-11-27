//! The video editor as a workspace any app can host: its state and every command
//! it understands. Input (keys, the panels' controls) becomes an `Action`; `act`
//! is the one place actions change state. Editing itself is a ProjectSession (a
//! multi-track project, the player playing it, thumbnails); the project is a
//! store.Document (save / open / autosave / recovery / recent).
//!
//! Layout: a shell (lib/shell) window — docked panels (media, source, program,
//! inspector, timeline) drawn by its interface layer; the monitors' players sit in
//! cells under the panels that show them. The panels are `panels.zig`.
const Workspace = @This();
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const flex = rtm.flex;
const sys = rtm.sys;
const vector = rtm.vector;
const media = rtm.media;
const fonts = @import("fonts");
const icons = @import("icons");
const lui = @import("ui");
const editor = @import("root.zig");
const panels = @import("panels.zig");
const shell_mod = @import("shell");
const store = rtm.store;

pub const Panel = enum { media, source, preview, inspector, timeline };

pub const Dialog = enum { none, export_project, project_settings };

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
    /// Camera mode: the monitor shows the whole scene and the camera's frame
    /// on it (move, zoom, roll it there); and back.
    toggle_camera_view,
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
    /// The project file: save (asks where the first time), save elsewhere, open.
    doc_save,
    doc_save_as,
    doc_open,
    /// A new, empty project (asked first when there are unsaved changes).
    doc_new,
    /// The unsaved-changes question's answer.
    doc_answer: store.Document.Answer,
    /// Recovered work from a run that didn't end cleanly: in place of what's open,
    /// or dropped.
    doc_restore,
    doc_discard,
    /// Media into the bin, through the desktop's file dialog.
    import,
    /// A dialog over the panels (and closing it).
    show: Dialog,
    quit,
};

pub const Shell = shell_mod.Shell(Panel);

rt: *rtm.Runtime,
/// The window, its panels and interface.
shell: Shell = undefined,
session: editor.ProjectSession = undefined,
/// The project on disk.
doc: store.Document = undefined,
/// The source monitor: a player of one bin file, its marks, its cell.
source: ?struct { player: *rtm.Player, file: u32, in: ?i64 = null, out: ?i64 = null } = null,
source_cell: flex.Node = undefined,
preview_cell: flex.Node = undefined,
/// A file to show in the source monitor: opened in `update`, outside the UI's
/// frame (replacing a player destroys its layer, which can't happen while the
/// frame is being prepared).
source_pending: ?u32 = null,
/// The camera, open in the source monitor (to record from).
camera: ?*editor.CameraRecorder = null,
/// A title's words being edited in place (double-click on it in the program
/// monitor): applied on Enter or when the field loses focus, dropped on Esc.
title_edit: ?struct { clip: u64, buf: lui.widgets.TextBuffer = .{}, frames: u32 = 0 } = null,
/// The name of the marker under the playhead, as typed in the inspector.
marker_name: struct { index: ?usize = null, buf: lui.widgets.TextBuffer = .{} } = .{},
/// The program monitor's timecode being typed (click it): Enter goes there.
timecode_edit: ?struct { buf: lui.widgets.TextBuffer = .{}, frames: u32 = 0 } = null,
view: editor.tracks.View = .{},
ui_state: panels.State = .{},
loop: bool = false,
was_dirty: bool = false,
/// The import dialog open.
importing: ?*rtm.portal.FileChooser = null,
/// The dialog shown over the panels, and what it's editing.
dialog: Dialog = .none,
export_settings: editor.Export.Settings = .{},
settings_draft: @import("timeline").Project.Settings = .{},
quit: bool = false,
/// The window's close request was taken (once).
close_seen: bool = false,
/// The bin's selected file.
bin_selected: ?u32 = null,
/// The preview handles' drag: what it grabbed, where it started (the grab area
/// stays there while dragging: its pointer is relative to it).
handle: ?struct {
    mode: enum { move, scale, rotate, side, corner },
    start_xf: @import("timeline").Project.Transform,
    start_ptr: [2]f32,
    area: [4]f32,
    from_area: bool = false,
    /// A shape's side or corner: which (−1, 0, 1 along its width and height),
    /// and its look when the drag began.
    edge: [2]f32 = .{ 0, 0 },
    start_shape: ?@import("timeline").Project.ShapeStyle = null,
} = null,

/// Shown in the window title.
pub const app_name = "nurnami-edit";

pub const Options = struct {
    /// Media placed one after another (or a project file to open).
    files: []const []const u8,
};

/// In place: the window's views and the session point back at it. The runtime's
/// process (rt.setProcess) is set (documents, state).
pub fn init(a: *Workspace, rt: *rtm.Runtime, o: Options) !void {
    const gpa = rt.gpa;
    a.* = .{ .rt = rt };
    try a.shell.init(rt, .preview, .{ .title = app_name, .font = fonts.inter_regular, .host = .{ .ctx = a, .frame = panels.frame, .label = panels.panelLabel, .content = panels.content, .prepare = prepareGpu, .busy = busy, .overlay = panels.overlay } });
    errdefer a.shell.deinit();
    // (media | source | program | inspector) over the timeline.
    const d = &a.shell.dock;
    const row = d.split(false, 0.15, d.leaf(&.{.media}), d.split(false, 0.45, d.leaf(&.{.source}), d.split(false, 0.72, d.leaf(&.{.preview}), d.leaf(&.{.inspector}))));
    d.setRoot(d.split(true, 0.64, row, d.leaf(&.{.timeline})));
    // The monitors' pictures: above their 44 px of controls.
    a.preview_cell = try a.shell.cell(.preview, 44);
    a.source_cell = try a.shell.cell(.source, 44);
    // A project file opens as a project; media files make a new one.
    const project = for (o.files) |f| {
        if (std.mem.endsWith(u8, f, "." ++ project_extension)) break f;
    } else null;
    a.session = try editor.ProjectSession.init(gpa, &a.shell.dev.ctx, &a.shell.dev.heap, .{ .files = if (project != null) &.{} else o.files, .parent = a.shell.win.root, .letterbox = a.preview_cell, .width = 1280, .height = 720, .font = fonts.inter_regular }, .{ .ctx = a, .say = say });
    a.session.attach(); // at its final address now
    a.shell.raiseUi(); // the panels stay above the video lanes
    a.player().setPaused(true); // an editor opens paused
    a.doc = try store.Document.init(gpa, rt.chooser(), rt.files orelse return error.NoProcess, .{ .noun = "Project", .extension = project_extension }, a.session.codec());
    a.doc.on_event = .{ .ctx = a, .f = docEvent };
    if (project) |p| try a.doc.openPath(p);
    a.player().setPaused(true);
    a.retitle();
}

pub const project_extension = "nurnami";

/// GPU work before the interface samples it: the waveforms the timeline asked for.
fn prepareGpu(ctx: *anyopaque, cmd: rtm.gpu.vk.CommandBufferProxy) void {
    const a: *Workspace = @ptrCast(@alignCast(ctx));
    a.session.renderWaves(cmd) catch |e| std.log.err("waveforms: {t}", .{e});
}

fn busy(ctx: *anyopaque) bool {
    const a: *Workspace = @ptrCast(@alignCast(ctx));
    return !a.player().paused() or a.camera != null or a.session.exporting != null;
}

fn docEvent(ctx: *anyopaque, e: store.Document.Event) void {
    const a: *Workspace = @ptrCast(@alignCast(ctx));
    switch (e) {
        .opened => |p| {
            a.player().setPaused(true);
            a.toastf(icons.@"folder-open", "Opened {s}", .{std.fs.path.basename(p)});
        },
        .saved => |p| a.toastf(icons.save, "Saved {s}", .{std.fs.path.basename(p)}),
        .failed => |err| a.toastf(icons.@"circle-alert", "Couldn't: {t}", .{err}),
    }
    a.retitle();
}

/// The window title: the project's name, a dot while unsaved.
fn retitle(a: *Workspace) void {
    a.shell.setTitle(a.doc.title(app_name));
}

pub fn deinit(a: *Workspace) void {
    if (a.camera) |c| {
        a.cameraStop() catch {};
        c.destroy();
    }
    if (a.importing) |c| c.deinit();
    a.doc.deinit();
    if (a.source) |src| src.player.destroy();
    a.session.deinit();
    a.shell.deinit(); // the player and the interface live in its window
}

pub fn player(a: *const Workspace) *rtm.Player {
    return a.session.player;
}

pub fn say(ctx: *anyopaque, note: editor.Session.Note, msg: []const u8) void {
    const a: *Workspace = @ptrCast(@alignCast(ctx));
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

pub fn toastf(a: *Workspace, icon: []const u8, comptime f: []const u8, args: anytype) void {
    a.shell.toast(icon, f, args);
}

pub fn act(a: *Workspace, action: Action) void {
    a.actOrFail(action) catch |e| a.toastf(icons.@"circle-alert", "Failed: {t}", .{e});
}

fn actOrFail(a: *Workspace, action: Action) !void {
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
            // On the frame grid: the frame nearest the playhead (it may be anywhere
            // within one, after a pause), the next one over — landed a quarter frame
            // into it, so that frame and no other is the one shown.
            const f = a.session.frameNs();
            const k = @divFloor(a.session.playhead() + @divTrunc(f, 2), f) + d;
            try p.seek(@max(0, k * f + @divTrunc(f, 4)), .exact);
        },
        .seek_by_s => |s| try p.seek(p.position() + @as(i64, @intFromFloat(s * std.time.ns_per_s)), .exact),
        .seek_to => |f| try p.seek(@intFromFloat(std.math.clamp(f, 0, 1) * @as(f32, @floatFromInt(p.duration()))), .exact),
        .fit_view => a.player().fitView(),
        .toggle_camera_view => {
            a.session.setCameraView(!a.session.camera_view);
            a.toastf(icons.video, "{s}", .{if (a.session.camera_view) "Camera mode: drag the frame to aim the camera (Shift+C to leave)" else "Through the camera"});
        },
        .camera_open => if (a.camera == null) {
            // The source monitor shows the camera instead of a file.
            if (a.source) |src| {
                src.player.destroy();
                a.source = null;
            }
            a.camera = editor.CameraRecorder.start(a.rt.gpa, a.rt, a.shell.win.root.device) catch |e| {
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
            src.in = src.player.position();
            if (src.out) |o| if (o <= src.in.?) {
                src.out = null;
            };
        },
        .source_mark_out => if (a.source) |*src| {
            const f = src.player.view.queue.fps_ns;
            src.out = (src.player.position()) + @divTrunc(if (f > 0) f else std.time.ns_per_s / 30, 2);
            if (src.in) |i| if (i >= src.out.?) {
                src.in = null;
            };
        },
        .source_insert, .source_overwrite => if (a.source) |src| {
            const span: editor.ProjectSession.Span = .{ .source = src.file, .in = src.in orelse 0, .out = src.out orelse a.session.project.sources.items[src.file].duration };
            try a.session.apply(if (action == .source_insert) .{ .insert = span } else .{ .overwrite = span });
        },
        .doc_save => try a.doc.save(),
        .doc_save_as => try a.doc.saveAs(),
        .doc_open => try a.doc.request(.open),
        .doc_new => {
            try a.doc.request(.new);
            a.retitle();
        },
        .doc_answer => |ans| {
            try a.doc.answer(ans);
            a.retitle();
        },
        .doc_restore => {
            try a.doc.restoreRecovered();
            a.retitle();
        },
        .doc_discard => a.doc.discardRecovered(),
        .import => if (a.importing == null) {
            a.importing = try a.rt.chooseFiles(.{
                .title = "Import media",
                .multiple = true,
                .filters = &.{
                    .{ .name = "Video and audio", .globs = &.{ "*.mp4", "*.mkv", "*.mov", "*.webm", "*.avi", "*.m4v", "*.ts", "*.mp3", "*.flac", "*.wav", "*.ogg", "*.opus", "*.m4a", "*.aac" } },
                    .{ .name = "All files", .globs = &.{"*"} },
                },
            });
        },
        .show => |d| {
            a.dialog = d;
            if (d == .project_settings) a.settings_draft = a.session.project.settings;
        },
        .quit => try a.doc.request(.quit),
    }
}

/// The bin file `i` in the source monitor (paused at its start, marks cleared).
fn openSource(a: *Workspace, i: u32) !void {
    if (a.source) |src| {
        if (src.file == i) return;
        src.player.destroy();
        a.source = null;
    }
    const src = a.session.project.sources.items[i];
    const path = src.path;
    // An audio-only file plays as a project of its one audio track (the picture
    // stays black: its waveform is drawn over it).
    const p = if (src.has_video) try rtm.Player.create(a.rt, a.shell.win.root, .{ .path = path, .width = 1280, .height = 720, .looping = false, .letterbox = a.source_cell }) else blk: {
        const gpa = a.rt.gpa;
        const whole = try media.EditList.init(gpa, &.{.{ .in = 0, .out = src.duration }});
        defer whole.deinit(gpa);
        const nothing = try media.EditList.init(gpa, &.{.{ .source = media.EditList.gap, .in = 0, .out = src.duration }});
        defer nothing.deinit(gpa);
        break :blk try rtm.Player.createProject(a.rt, a.shell.win.root, .{ .paths = &.{path}, .video = &.{nothing}, .audio = &.{.{ .list = whole }}, .canvas = .{ 64, 36 }, .width = 64, .height = 36, .letterbox = a.source_cell, .transforms = .{ .ctx = a, .at = noTransform } });
    };
    p.setPaused(true);
    a.shell.raiseUi(); // the panels stay above it
    a.source = .{ .player = p, .file = i };
}

/// The recording finished and into the media bin.
fn cameraStop(a: *Workspace) !void {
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

/// Per frame, before the runtime ticks: the monitors follow their panels; files
/// dropped on the window go into the bin.
pub fn update(a: *Workspace) !void {
    // The window's close button: like Quit (asked first when unsaved).
    if (a.shell.shouldClose() and !a.close_seen) {
        a.close_seen = true;
        a.act(.quit);
    }
    if (a.doc.quit_ok) a.quit = true;
    a.session.poll();
    if (a.camera) |c| _ = c.update() catch |e| {
        a.toastf(icons.@"circle-alert", "Camera: {t}", .{e});
        c.destroy();
        a.camera = null;
    };
    // A file taken out of the bin leaves the source monitor (outside the UI's
    // frame: destroying a player destroys its layer).
    if (a.source) |src| if (a.session.project.sources.items[src.file].removed) {
        src.player.destroy();
        a.source = null;
    };
    if (a.source_pending) |i| {
        a.source_pending = null;
        a.openSource(i) catch |e| a.toastf(icons.@"circle-alert", "Can't open it: {t}", .{e});
    }
    // One monitor plays at a time.
    if (a.source) |src| if (!src.player.paused() and !a.player().paused()) src.player.setPaused(true);
    const drops = try a.shell.takeDrops();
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

    a.doc.tick();
    if (a.importing) |c| if (c.done()) {
        defer {
            c.deinit();
            a.importing = null;
        }
        if (c.state == .chosen) _ = try a.session.importFiles(c.paths());
    };
    a.retitleIfChanged();
    a.shell.update();
}

fn retitleIfChanged(a: *Workspace) void {
    const d = a.doc.dirty();
    if (d != a.was_dirty) {
        a.was_dirty = d;
        a.retitle();
    }
}
