//! nurnami-play's state and every command it understands. Input (keys, mouse, the
//! controls, drops) is turned into an `Action`; `act` is the one place actions
//! change state, and each tells the user what it did (a toast).
//!
//! Layers: the window root is black; the video (runtime.Player) is letterboxed in
//! it; on top, one transparent full-window views layer draws the controls, menus,
//! toasts, title and subtitles (Ui) and the debug panel (Debug).
const App = @This();
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const scene = rtm.scene;
const flex = rtm.flex;
const sys = rtm.sys;
const media = rtm.media;
const vk = gpu.vk;
const fonts = @import("test_fonts");
const icons = @import("icons");
const Ui = @import("Ui.zig");
const lui = @import("ui");
const vector = rtm.vector;
const annotate = rtm.annotate;
const Debug = @import("Debug.zig");
const Resume = @import("Resume.zig");
const Edit = @import("Edit.zig");
const log = std.log.scoped(.play);

pub const speeds = [_]f32{ 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4 };

pub const SubChoice = union(enum) {
    off,
    /// A subtitle stream of the file (container index).
    stream: u32,
    /// An external file.
    file: [:0]const u8,
};

pub const Menu = enum { speed, audio, subtitles };

pub const Action = union(enum) {
    toggle_pause,
    /// Seconds; `scrub` for held keys (keyframe landings, coalesced).
    seek_by: struct { s: f32, scrub: bool = false },
    /// Fraction of the duration; `scrub` while dragging (keyframe landings).
    seek_to: struct { frac: f32, scrub: bool = false },
    /// ±1 frame (pauses first).
    frame_step: i8,
    volume_by: f32,
    set_volume: f32,
    toggle_mute,
    toggle_fullscreen,
    exit_fullscreen,
    /// Steps through `speeds`.
    speed_step: i8,
    /// Leaves unclocked mode.
    set_speed: f32,
    /// As fast as decoding goes; audio follows (Player.setUnclocked).
    toggle_unclocked,
    /// Motion interpolation (optical flow): draw frames between decoded ones.
    toggle_interpolate,
    /// Spectrum view: the frame's 2D Fourier spectrum and an audio analyser (lib/fft).
    toggle_spectrum,
    cycle_audio,
    set_audio: u32,
    cycle_subs,
    set_subs: SubChoice,
    next,
    prev,
    /// Play playlist entry `i`.
    play_index: usize,
    screenshot,
    toggle_menu: Menu,
    close_menu,
    debug_page,
    /// Record every command of the next frame (debug overlay, frame page).
    capture_frame,
    /// Drawing on frames (lib/annotate): mode, history, brush, export.
    toggle_draw,
    undo_drawing,
    redo_drawing,
    clear_frame_drawing,
    set_brush_color: u8,
    set_brush_width: f32,
    /// Frames a new stroke stays on (from the current one); 0 = until deleted.
    set_hold: u32,
    toggle_track,
    export_drawings,
    /// Edit mode: cut the file on a timeline (Edit).
    toggle_edit,
    /// Start over at the end (the file, or the cut while editing).
    toggle_loop,
    edit: Edit.Op,
    quit,
};

/// Brush colors (sRGB), in the draw toolbar's order.
pub const brush_colors = [_][4]f32{
    .{ 0.95, 0.25, 0.25, 1 },
    .{ 0.98, 0.56, 0.12, 1 },
    .{ 0.98, 0.9, 0.3, 1 },
    .{ 0.3, 0.85, 0.45, 1 },
    .{ 0.3, 0.6, 1, 1 },
    .{ 1, 1, 1, 1 },
};
/// Frames a new stroke stays on; 0 = until deleted.
pub const holds = [_]u32{ 0, 1, 5, 15 };

pub const Draw = struct {
    on: bool = false,
    color: u8 = 0,
    /// Fraction of the frame height at full pressure.
    width: f32 = 0.008,
    hold: u32 = 0,
    /// New strokes follow the motion of what they're drawn on (annotate.Tracker).
    track: bool = false,
};

rt: *rtm.Runtime,
io: std.Io,
/// Screenshots go to $HOME/Pictures/nurnami.
home: []const u8,
dev: *rtm.Device,
win: *rtm.Window,
player: *rtm.Player,
osd: *rtm.Layer,
/// Owned paths, in order; `index` is playing.
playlist: std.ArrayList([:0]u8) = .empty,
index: usize = 0,
resume_store: Resume,

// text
atlas: text.Atlas,
quads: gpu.Quads,

// debug overlay
page: Debug.Page = .hidden,
dbg: Debug = .{},
/// Frame capture: requested → recording (until a drawn frame was submitted, at
/// most 1 s) → stored in `dbg.frame`.
capture: enum { idle, requested, recording } = .idle,
capture_since: i64 = 0,

// state
volume: f32 = 1,
muted: bool = false,
fullscreen: bool = false,
subs: ?*media.Subtitles = null,
sub_choice: SubChoice = .off,
/// External subtitle file given on the command line (applies to the first file).
sub_file: ?[:0]const u8 = null,
/// A dropped subtitle file's path (owned; `sub_choice.file` may point at it).
dropped_sub: ?[:0]u8 = null,
menu: ?Menu = null,
toast: struct { buf: [96]u8 = undefined, len: usize = 0, until: i64 = 0, icon: []const u8 = icons.info } = .{},
ui: lui.Ui,
ui_state: Ui.State = .{},
/// Vector graphics: the renderer and the pictures the interface shows.
vectors: vector.Renderer,
spinner: vector.Picture,
/// Drawings on the current file's frames, what's shown of them on this frame
/// (rebuilt when they, the frame or its size change), the draw mode, an export.
annotations: annotate.Annotations,
drawing: vector.Picture,
drawing_scene: ?vector.Scene = null,
drawing_key: u64 = 0,
draw: Draw = .{},
/// Motion interpolation on (kept across files).
interpolate: bool = false,
/// Spectrum view (video spectrum + audio analyser), and the analyser's GPU FFT.
spectrum: bool = false,
analyser: ?Analyser = null,
export_job: ?*annotate.ExportJob = null,
/// Strokes being tracked (one job each), and when their partial tracks were last
/// pulled.
trackers: std.ArrayList(*annotate.Tracker) = .empty,
track_refresh_at: i64 = 0,
/// Edit mode: the cut timeline of the current file, its preview and export.
edit: Edit = .{},
/// Loop at the end (kept across files).
loop: bool = false,
/// The drag in Ui.State.drag is the timeline strip's (not the seek bar's).
edit_dragging: bool = false,
quit: bool = false,

// layout (owned; freed after the layers)
win_layout: flex.Node = undefined,
osd_layout: flex.Node = undefined,

pub const Options = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    files: []const [:0]const u8,
    debug: bool,
    subtitles: ?[:0]const u8,
    speed: f32,
};

/// In place: views and players point back at `a`.
pub fn init(a: *App, rt: *rtm.Runtime, o: Options) !void {
    const gpa = rt.gpa;
    const dev = rt.preferredDevice();
    a.* = .{
        .rt = rt,
        .io = o.io,
        .home = o.env.get("HOME") orelse return error.NoHome,
        .dev = dev,
        .win = undefined,
        .player = undefined,
        .osd = undefined,
        .resume_store = try Resume.load(gpa, o.io, o.env),
        .ui = lui.Ui.init(gpa, lui.Theme.dark(fonts.inter_regular)),
        .vectors = try vector.Renderer.init(&dev.ctx),
        .spinner = try vector.Picture.init(gpa, @embedFile("assets/spinner.json"), .lottie),
        .annotations = annotate.Annotations.init(gpa),
        .drawing = vector.Picture.initScene(gpa, .{ 1, 1 }),
        .atlas = try text.Atlas.init(gpa),
        .quads = try gpu.Quads.init(&dev.ctx, &dev.heap),
        .sub_file = o.subtitles,
        .page = if (o.debug) .playback else .hidden,
    };
    for (o.files) |f| try a.playlist.append(gpa, try gpa.dupeSentinel(u8, f, 0));

    a.win_layout = flex.Node.init(.{ .justify = .center, .align_items = .center });
    a.osd_layout = flex.Node.init(.{});
    a.win = try rtm.Window.create(rt, "nurnami-play", .{ .width = 1280, .height = 720, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    a.win.root.layout = a.win_layout;
    const osd_node = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } });
    a.win_layout.add(osd_node);
    a.osd = try a.win.root.addChild(.{ .width = 1280, .height = 720, .node = osd_node, .content = .{ .views = .{ .background = .{ 0, 0, 0, 0 } } } });
    try a.setupViews();
    a.player = try a.openPlayer(a.playlist.items[0]);
    try a.setSpeed(o.speed);
}

pub fn deinit(a: *App) void {
    const gpa = a.rt.gpa;
    a.rememberPosition();
    a.resume_store.save() catch |e| log.err("saving resume positions: {t}", .{e});
    a.resume_store.deinit();
    if (a.subs) |s| s.close();
    if (a.dropped_sub) |d| gpa.free(d);
    a.dbg.deinit(gpa);
    a.win.destroy(); // the player and the OSD live in its tree
    a.dev.ctx.device.deviceWaitIdle() catch {}; // text resources outlive the frames using them
    a.win_layout.deinit();
    a.osd_layout.deinit();
    a.quads.deinit();
    a.atlas.deinit();
    a.ui.releasePictures(&a.dev.ctx, &a.dev.heap);
    a.ui.deinit();
    a.spinner.deinit(&a.dev.ctx, &a.dev.heap);
    if (a.export_job) |j| _ = j.join() catch {};
    a.edit.deinit();
    for (a.trackers.items) |j| j.cancel(); // quitting: stop them now
    for (a.trackers.items) |j| {
        const r = j.join();
        if (r.track) |t| t.deinit(a.rt.gpa) else |_| {}
    }
    a.trackers.deinit(a.rt.gpa);
    if (a.analyser) |*an| an.deinit(&a.dev.ctx);
    a.drawing.deinit(&a.dev.ctx, &a.dev.heap);
    if (a.drawing_scene) |*s| s.deinit();
    a.annotations.deinit();
    a.vectors.deinit(&a.dev.ctx);
    for (a.playlist.items) |p| gpa.free(p);
    a.playlist.deinit(gpa);
}

fn setupViews(a: *App) !void {
    const fill = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } });
    a.osd_layout.add(fill);
    a.osd.layout = a.osd_layout;
    _ = try a.osd.addView(.{ .node = fill, .handler = .{ .ctx = a, .prepare = Ui.prepare, .render = Ui.render, .input = Ui.input } });
}

pub const v_ui = 0;

fn openPlayer(a: *App, path: [:0]const u8) !*rtm.Player {
    const p = try rtm.Player.create(a.rt, a.win.root, .{ .path = path, .width = 1280, .height = 720, .looping = false, .letterbox = a.win_layout });
    a.osd.raise(); // controls stay above the new video
    p.setVolume(if (a.muted) 0 else a.volume);
    p.setLooping(a.loop) catch {};
    const title = try std.fmt.allocPrintSentinel(a.rt.gpa, "{s} — nurnami-play", .{std.fs.path.basename(path)}, 0);
    defer a.rt.gpa.free(title);
    a.win.wl_window.setTitle(title);
    // Resume where this file was left (unless near its start or end).
    if (a.resume_store.get(path)) |at| {
        p.seek(at, .exact) catch |e| log.err("resume: {t}", .{e});
        a.say(icons.history, "Resumed at {f}", .{Ui.Time{ .ns = at }});
    }
    // Subtitles: the command-line file for the first entry, else the default stream.
    a.closeSubs();
    if (a.sub_file) |f| {
        a.sub_file = null;
        a.openSubs(p, .{ .file = f });
    } else {
        var buf: [16]media.tracks.Track = undefined;
        for (p.tracks.of(.subtitle, &buf)) |t| if (t.default) {
            a.openSubs(p, .{ .stream = t.index });
            break;
        };
    }
    return p;
}

fn closeSubs(a: *App) void {
    if (a.subs) |s| s.close();
    a.subs = null;
    a.sub_choice = .off;
}

fn openSubs(a: *App, p: *rtm.Player, choice: SubChoice) void {
    a.closeSubs();
    const s = switch (choice) {
        .off => return,
        .stream => |i| media.Subtitles.open(a.rt.gpa, p.path, i),
        .file => |f| media.Subtitles.open(a.rt.gpa, f, null),
    } catch |e| {
        a.say(icons.@"triangle-alert", "Subtitles unavailable ({t})", .{e});
        return;
    };
    a.subs = s;
    a.sub_choice = choice;
}

fn rememberPosition(a: *App) void {
    const p = a.player;
    a.resume_store.put(p.path, p.position(), p.duration()) catch {};
}

/// Switch the playlist to entry `i`.
fn play(a: *App, i: usize) !void {
    if (i >= a.playlist.items.len) return;
    a.rememberPosition();
    const speed = a.player.speed;
    a.player.destroy();
    a.index = i;
    a.player = try a.openPlayer(a.playlist.items[i]);
    a.player.view.setInterpolate(a.interpolate);
    a.player.view.setSpectrum(a.spectrum);
    // Drawings belong to their file (and so do tracking jobs: stroke ids restart).
    for (a.trackers.items) |j| {
        j.cancel();
        const r = j.join();
        if (r.track) |t| t.deinit(a.rt.gpa) else |_| {}
    }
    a.trackers.clearRetainingCapacity();
    a.annotations.deinit();
    a.annotations = annotate.Annotations.init(a.rt.gpa);
    // So does the cut timeline.
    a.edit.reset();
    if (a.edit.on) {
        a.edit.on = false;
        try a.edit.toggle(a);
    }
    try a.player.setSpeed(speed);
    a.menu = null;
}

/// Files dropped on the window: added to the playlist; the first plays now.
fn takeDrops(a: *App) !void {
    const drops = try a.win.takeDrops();
    defer a.rt.gpa.free(drops);
    if (drops.len == 0) return;
    // Subtitle files dropped alone apply to what's playing.
    if (drops.len == 1 and isSubtitleFile(drops[0])) {
        a.openSubs(a.player, .{ .file = drops[0] });
        if (a.dropped_sub) |old| a.rt.gpa.free(old);
        a.dropped_sub = drops[0];
        if (a.subs != null) a.say(icons.captions, "Subtitles: {s}", .{std.fs.path.basename(drops[0])});
        return;
    }
    const first = a.playlist.items.len;
    for (drops) |d| try a.playlist.append(a.rt.gpa, d);
    try a.play(first);
    a.say(icons.@"list-plus", "Added {d} file{s}", .{ drops.len, if (drops.len == 1) "" else "s" });
}

fn isSubtitleFile(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".srt", ".ass", ".ssa", ".vtt" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// A short message on screen, with an icon saying what it's about.
pub fn say(a: *App, icon: []const u8, comptime f: []const u8, args: anytype) void {
    a.toast.icon = icon;
    const s = std.fmt.bufPrint(&a.toast.buf, f, args) catch a.toast.buf[0..0];
    a.toast.len = s.len;
    a.toast.until = sys.time.monotonicNs() + 1500 * std.time.ns_per_ms;
}

fn setSpeed(a: *App, s: f32) !void {
    try a.player.setSpeed(s);
    a.say(icons.gauge, "Speed {d}×", .{a.player.speed});
}

fn applyVolume(a: *App) void {
    a.player.setVolume(if (a.muted) 0 else a.volume);
}

/// The one place commands change state.
pub fn act(a: *App, action: Action) void {
    a.actOrFail(action) catch |e| a.say(icons.@"circle-alert", "Failed: {t}", .{e});
    a.ui_state.poke();
}

fn actOrFail(a: *App, action: Action) !void {
    const p = a.player;
    switch (action) {
        .toggle_pause => {
            if (a.edit.atEnd(a)) {
                try a.edit.apply(a, .{ .seek = .{ .t = 0 } });
                p.setPaused(false);
                return a.say(icons.play, "Playing the cut from the start", .{});
            }
            if (p.finished()) {
                try p.seek(0, .exact); // play again from the start
                return a.say(icons.play, "Playing", .{});
            }
            p.setPaused(!p.paused());
            a.say(if (p.paused()) icons.pause else icons.play, "{s}", .{if (p.paused()) "Paused" else "Playing"});
        },
        .seek_by => |s| {
            try p.seek(p.position() + @as(i64, @intFromFloat(s.s * std.time.ns_per_s)), if (s.scrub) .scrub else .auto);
            if (!s.scrub) a.say(if (s.s > 0) icons.@"fast-forward" else icons.rewind, "{s}{d} s", .{ if (s.s > 0) "+" else "", s.s });
        },
        .seek_to => |t| try p.seek(@intFromFloat(std.math.clamp(t.frac, 0, 1) * @as(f32, @floatFromInt(p.duration()))), if (t.scrub) .scrub else .exact),
        .frame_step => |d| {
            p.setPaused(true);
            const frame: i64 = if (p.view.queue.fps_ns > 0) p.view.queue.fps_ns else std.time.ns_per_s / 30;
            // Editing: through the cut (across clip edges, skipping what's cut out).
            if (a.edit.on) try a.edit.step(a, d) else try p.seek(p.position() + d * frame, .exact);
            a.say(icons.@"step-forward", "Frame {s}", .{if (d > 0) "→" else "←"});
        },
        .volume_by => |d| {
            a.volume = std.math.clamp(a.volume + d, 0, 2);
            a.muted = false;
            a.applyVolume();
            a.say(icons.@"volume-2", "Volume {d}%", .{@as(u32, @intFromFloat(@round(a.volume * 100)))});
        },
        .set_volume => |v| {
            a.volume = std.math.clamp(v, 0, 2);
            a.muted = false;
            a.applyVolume();
        },
        .toggle_mute => {
            a.muted = !a.muted;
            a.applyVolume();
            a.say(if (a.muted) icons.@"volume-x" else icons.@"volume-2", "{s}", .{if (a.muted) "Muted" else "Unmuted"});
        },
        .toggle_fullscreen => {
            a.fullscreen = !a.fullscreen;
            a.win.wl_window.setFullscreen(a.fullscreen);
        },
        .exit_fullscreen => if (a.menu != null) {
            a.menu = null;
        } else if (a.fullscreen) {
            a.fullscreen = false;
            a.win.wl_window.setFullscreen(false);
        },
        .speed_step => |d| {
            try p.setUnclocked(false);
            const cur = std.mem.indexOfScalar(f32, &speeds, p.speed) orelse 3;
            const next: usize = @intCast(std.math.clamp(@as(i64, @intCast(cur)) + d, 0, speeds.len - 1));
            try a.setSpeed(speeds[next]);
        },
        .set_speed => |s| {
            try p.setUnclocked(false);
            try a.setSpeed(s);
        },
        .toggle_spectrum => {
            a.spectrum = !a.spectrum;
            p.view.setSpectrum(a.spectrum);
            a.say(icons.@"chart-spline", "{s}", .{if (a.spectrum) "Spectrum: the frame's 2D Fourier transform, audio analyser" else "Spectrum off"});
        },
        .toggle_interpolate => {
            a.interpolate = !a.interpolate;
            p.view.setInterpolate(a.interpolate);
            a.say(icons.sparkles, "{s}", .{if (a.interpolate) "Motion interpolation on: frames between frames from optical flow" else "Motion interpolation off"});
        },
        .toggle_unclocked => {
            try p.setUnclocked(!p.unclocked);
            a.say(icons.zap, "{s}", .{if (p.unclocked) "Max speed (unclocked): as fast as decoding" else "Clocked playback"});
        },
        .cycle_audio => {
            var buf: [32]media.tracks.Track = undefined;
            const list = p.tracks.of(.audio, &buf);
            if (list.len < 2) return a.say(icons.@"audio-lines", "No other audio track", .{});
            const cur = p.audioTrack() orelse list[0].index;
            const i = for (list, 0..) |t, i| {
                if (t.index == cur) break i;
            } else 0;
            try a.actOrFail(.{ .set_audio = list[(i + 1) % list.len].index });
        },
        .set_audio => |i| {
            try p.setAudioTrack(i);
            var buf: [32]media.tracks.Track = undefined;
            for (p.tracks.of(.audio, &buf)) |t| if (t.index == i) a.say(icons.@"audio-lines", "Audio: {f}", .{Ui.TrackName{ .t = t }});
        },
        .cycle_subs => {
            var buf: [32]media.tracks.Track = undefined;
            const list = p.tracks.of(.subtitle, &buf);
            const next: SubChoice = switch (a.sub_choice) {
                .off => if (list.len > 0) .{ .stream = list[0].index } else return a.say(icons.captions, "No subtitles", .{}),
                .stream => |cur| blk: {
                    for (list, 0..) |t, i| if (t.index == cur and i + 1 < list.len) break :blk .{ .stream = list[i + 1].index };
                    break :blk .off;
                },
                .file => .off,
            };
            try a.actOrFail(.{ .set_subs = next });
        },
        .set_subs => |choice| {
            a.openSubs(p, choice);
            switch (a.sub_choice) {
                .off => a.say(icons.@"captions-off", "Subtitles off", .{}),
                .file => |f| a.say(icons.captions, "Subtitles: {s}", .{std.fs.path.basename(f)}),
                .stream => |i| {
                    var buf: [32]media.tracks.Track = undefined;
                    for (p.tracks.of(.subtitle, &buf)) |t| if (t.index == i) a.say(icons.captions, "Subtitles: {f}", .{Ui.TrackName{ .t = t }});
                },
            }
        },
        .next => if (a.index + 1 < a.playlist.items.len) try a.play(a.index + 1) else a.say(icons.@"list-end", "Last in playlist", .{}),
        .prev => if (a.index > 0) try a.play(a.index - 1) else try p.seek(0, .exact),
        .play_index => |i| try a.play(i),
        .screenshot => try a.screenshot(),
        .toggle_menu => |m| a.menu = if (a.menu == m) null else m,
        .close_menu => a.menu = null,
        .debug_page => a.page = switch (a.page) {
            .hidden => .playback,
            .playback => .gpu,
            .gpu => .shaders,
            .shaders => .frame,
            .frame => .hidden,
        },
        .capture_frame => {
            a.capture = .requested;
            a.page = .frame;
        },
        .toggle_draw => {
            a.draw.on = !a.draw.on;
            if (a.draw.on and !p.paused()) a.act(.toggle_pause);
            a.say(if (a.draw.on) icons.@"pen-line" else icons.@"pen-off", "{s}", .{if (a.draw.on) "Drawing: pen or mouse on the picture" else "Drawing off"});
        },
        .undo_drawing => if (try a.annotations.undo()) a.say(icons.undo, "Undone", .{}) else a.say(icons.undo, "Nothing to undo", .{}),
        .redo_drawing => if (try a.annotations.redo()) a.say(icons.redo, "Redone", .{}) else a.say(icons.redo, "Nothing to redo", .{}),
        .clear_frame_drawing => {
            // From this frame on (earlier frames keep them).
            const n = a.annotations.clearAt(a.frameTime() - @divTrunc(a.frameNs(), 2));
            a.say(icons.eraser, "Deleted {d} stroke{s} from here on", .{ n, if (n == 1) "" else "s" });
        },
        .set_brush_color => |i| a.draw.color = @min(i, brush_colors.len - 1),
        .set_brush_width => |wd| a.draw.width = std.math.clamp(wd, 0.002, 0.05),
        .set_hold => |h| a.draw.hold = h,
        .toggle_track => {
            a.draw.track = !a.draw.track;
            a.say(icons.crosshair, "{s}", .{if (a.draw.track) "Tracking: new strokes follow what they're drawn on" else "Tracking off"});
        },
        .export_drawings => try a.startExport(),
        .toggle_edit => try a.edit.toggle(a),
        .toggle_loop => {
            a.loop = !a.loop;
            try p.setLooping(a.loop);
            a.say(if (a.loop) icons.repeat else icons.@"repeat-off", "{s}", .{if (a.loop) "Loop on" else "Loop off"});
        },
        .edit => |op| try a.edit.apply(a, op),
        .quit => a.quit = true,
    }
}

/// Audio analyser: the last `n` samples heard, Hann-windowed, through a GPU FFT
/// (lib/fft) recorded with the interface's frame; its magnitudes are read one
/// frame later (once that submission completed) and folded into log-spaced bars.
pub const Analyser = struct {
    pub const n = 2048;
    pub const bars = 48;
    fft: rtm.fft.Fft,
    /// Host-visible: n real samples, then n complex bins.
    buf_id: gpu.Resources.BufferId,
    pending: ?u64 = null,
    /// dB-scaled 0…1 per bar, smoothed.
    level: [bars]f32 = @splat(0),

    pub fn init(ctx: *const gpu.Context) !Analyser {
        return .{ .fft = try rtm.fft.Fft.init(ctx), .buf_id = try ctx.resources.createBuffer(ctx, "player: analyser", n * 4 + n * 8) };
    }
    pub fn deinit(an: *Analyser, ctx: *const gpu.Context) void {
        an.fft.deinit(ctx);
        ctx.resources.destroy(ctx, .buffer, an.buf_id);
    }

    /// Per interface frame: take finished results, record the next transform.
    pub fn frame(an: *Analyser, ctx: *const gpu.Context, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, player: *rtm.Player) void {
        const buf = ctx.resources.get(.buffer, an.buf_id);
        if (an.pending) |v| {
            if ((rec.timeline.completed(ctx) catch 0) < v) return;
            an.pending = null;
            const bins: []const [2]f32 = @alignCast(std.mem.bytesAsSlice([2]f32, buf.mapped[n * 4 ..][0 .. n * 8]));
            // Log-spaced bands from ~30 Hz to Nyquist (48 kHz source rate).
            const lo: f32 = @log(30.0 * n / 48000.0);
            const hi: f32 = @log(@as(f32, n / 2));
            for (&an.level, 0..) |*l, i| {
                const f0: usize = @intFromFloat(@exp(lo + (hi - lo) * @as(f32, @floatFromInt(i)) / bars));
                const f1: usize = @max(f0 + 1, @as(usize, @intFromFloat(@exp(lo + (hi - lo) * @as(f32, @floatFromInt(i + 1)) / bars))));
                var peak: f32 = 0;
                for (bins[f0..@min(f1, n / 2)]) |b| peak = @max(peak, @sqrt(b[0] * b[0] + b[1] * b[1]));
                // Hann-windowed full-scale sine: n/4. dB over a 72 dB range.
                const db = 20 * std.math.log10(@max(peak / (n / 4), 1e-6));
                const target = std.math.clamp((db + 72) / 72, 0, 1);
                l.* = if (target > l.*) target else l.* * 0.85 + target * 0.15;
            }
        }
        const samples: []f32 = @alignCast(std.mem.bytesAsSlice(f32, buf.mapped[0 .. n * 4]));
        if (!player.heardSamples(samples)) return;
        an.fft.record1d(cmd, .{ .src = buf.address, .dst = buf.address + n * 4, .n = n, .real_in = true, .window = true });
        an.pending = rec.open;
    }
};

/// The presentation time of the frame on screen (strokes are keyed to it).
pub fn frameTime(a: *App) i64 {
    return a.player.shown() orelse a.player.position();
}

/// A frame's duration (ns), from the stream rate.
pub fn frameNs(a: *App) i64 {
    const f = a.player.view.queue.fps_ns;
    return if (f > 0) f else std.time.ns_per_s / 30;
}

/// The span a stroke drawn now covers: from this frame until deleted, or this
/// frame and the next `hold − 1` (half-frame margins absorb timestamp rounding).
pub fn strokeSpan(a: *App) [2]i64 {
    const t = a.frameTime();
    const f = a.frameNs();
    const end = if (a.draw.hold == 0) annotate.Annotations.forever else t + @as(i64, a.draw.hold) * f - @divTrunc(f, 2);
    return .{ t - @divTrunc(f, 2), end };
}

/// Export the file with the drawings burned in → ~/Videos/nurnami/<name>-drawn.mkv
/// (on its own thread; only the GOPs holding drawings are re-encoded).
fn startExport(a: *App) !void {
    if (a.export_job != null) return a.say(icons.hourglass, "Already exporting", .{});
    if (a.annotations.strokes.items.len == 0) return a.say(icons.@"circle-alert", "Nothing drawn yet", .{});
    const gpa = a.rt.gpa;
    const dir = try std.fs.path.join(gpa, &.{ a.home, "Videos", "nurnami" });
    defer gpa.free(dir);
    std.Io.Dir.cwd().createDirPath(a.io, dir) catch {};
    const out = try std.fmt.allocPrint(gpa, "{s}/{s}-drawn.mkv", .{ dir, std.fs.path.stem(a.player.path) });
    defer gpa.free(out);
    a.export_job = try annotate.ExportJob.start(gpa, &a.dev.ctx, &a.dev.heap, &a.annotations, a.player.path, out);
    a.say(icons.@"file-video", "Exporting {s}…", .{std.fs.path.basename(out)});
}

/// A stroke just finished: track it if tracking is on.
pub fn strokeEnded(a: *App) void {
    if (!a.draw.track) return;
    const s = a.annotations.last() orelse return;
    const j = annotate.Tracker.start(a.rt.gpa, &a.dev.ctx, &a.dev.heap, a.player.path, s, .{}) catch |e| return a.say(icons.@"circle-alert", "Tracking failed: {t}", .{e});
    a.trackers.append(a.rt.gpa, j) catch {
        const r = j.join();
        if (r.track) |t| t.deinit(a.rt.gpa) else |_| {}
    };
}

/// Per frame: an export that finished, and the drawing shown on this frame.
fn updateDrawing(a: *App) void {
    // Tracking jobs: running ones publish what they have (the stroke follows as
    // tracking goes on, ~4× a second); finished ones attach their whole track.
    const now = sys.time.monotonicNs();
    const refresh = now - a.track_refresh_at > 250 * std.time.ns_per_ms;
    if (refresh) a.track_refresh_at = now;
    var ti: usize = 0;
    while (ti < a.trackers.items.len) {
        const j = a.trackers.items[ti];
        if (!j.done()) {
            if (refresh) if (j.partial(a.rt.gpa) catch null) |t| a.annotations.setTrack(j.id, t);
            ti += 1;
            continue;
        }
        _ = a.trackers.swapRemove(ti);
        const r = j.join();
        if (r.track) |t| {
            const secs = @as(f64, @floatFromInt(t.frames[t.frames.len - 1] - t.frames[0])) / 1e9;
            a.annotations.setTrack(r.id, t);
            a.say(icons.crosshair, "Tracked {d:.1} s", .{secs});
        } else |e| a.say(icons.@"circle-alert", "Tracking failed: {t}", .{e});
    }
    if (a.export_job) |j| if (j.done()) {
        a.export_job = null;
        if (j.join()) |st| {
            a.say(icons.@"circle-check", "Exported · {d} of {d} GOPs re-encoded, the rest copied", .{ st.reencoded_gops, st.gops });
        } else |e| a.say(icons.@"circle-alert", "Export failed: {t}", .{e});
    };
    const pl = a.player.view.placement() orelse return;
    const t = a.frameTime();
    const size: [2]f32 = .{ @floatFromInt(pl.frame[0]), @floatFromInt(pl.frame[1]) };
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&a.annotations.version));
    h.update(std.mem.asBytes(&t));
    h.update(std.mem.asBytes(&size));
    const key = h.final();
    if (key == a.drawing_key) return;
    a.drawing_key = key;
    if (a.drawing_scene) |*s| s.deinit();
    a.drawing_scene = a.annotations.sceneAt(a.rt.gpa, t, size) catch null;
    a.drawing.setScene(if (a.drawing_scene) |*s| s else null, key, size);
}

/// The frame on screen → ~/Pictures/nurnami/<file>-<m>m<ss>s.png (lossless; 16-bit
/// for deep sources).
fn screenshot(a: *App) !void {
    const gpa = a.rt.gpa;
    const px = try a.player.view.capture(gpa) orelse return a.say(icons.camera, "No frame yet", .{});
    defer gpa.free(px.data);
    const png = try media.still.encode(gpa, px, .png);
    defer gpa.free(png);
    const dir = try std.fs.path.join(gpa, &.{ a.home, "Pictures", "nurnami" });
    defer gpa.free(dir);
    const io = a.io;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    const secs: u64 = @intCast(@max(0, @divTrunc(a.player.position(), std.time.ns_per_s)));
    const stem = std.fs.path.stem(a.player.path);
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}m{d:0>2}s.png", .{ dir, stem, secs / 60, secs % 60 });
    defer gpa.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
    a.say(icons.camera, "Saved {s}", .{std.fs.path.basename(path)});
}

/// Per frame, before the runtime ticks: playlist advance, drops, overlay sizing.
pub fn update(a: *App) !void {
    try a.takeDrops();
    if (a.player.finished()) {
        if (a.index + 1 < a.playlist.items.len) try a.play(a.index + 1);
    }
    a.updateDrawing();
    a.edit.update(a);
    Ui.update(a);
    if (a.page != .hidden) a.dbg.sample(a.player);
    // A capture covers one displayed frame: from the request until a submission
    // carrying a render pass went out (ticks without drawing just wait), capped at
    // 1 s so a paused, undrawn window still ends it.
    switch (a.capture) {
        .idle => {},
        .requested => {
            gpu.Trace.beginCapture();
            a.capture = .recording;
            a.capture_since = sys.time.monotonicNs();
        },
        .recording => if (gpu.Trace.capturedFrame() or sys.time.monotonicNs() - a.capture_since > std.time.ns_per_s) {
            a.capture = .idle;
            const f = try gpu.Trace.endCapture(a.rt.gpa);
            a.dbg.setFrame(a.rt.gpa, f, &a.dev.ctx);
        } else a.rt.loop.wakeAt(sys.time.monotonicNs() + 4 * std.time.ns_per_ms),
    }
}
