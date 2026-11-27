//! nurnami-play's state and every command it understands. Input (keys, mouse, the
//! controls, drops) is turned into an `Action`; `act` is the one place actions
//! change state, and each tells the user what it did (a toast).
//!
//! The window is a lib/shell window in single-content mode (title bar, resize
//! edges, toasts, drops, input): the video (runtime.Player) is letterboxed in
//! it, and the interface (Ui) and the debug overlay (lib/inspect) are its content.
//! The file playing is one state: `switchTo` changes the player, its drawings,
//! trackers and cut together.
const App = @This();
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const scene = rtm.scene;
const flex = rtm.flex;
const sys = rtm.sys;
const media = rtm.media;
const store = rtm.store;
const vk = gpu.vk;
const fonts = @import("test_fonts");
const icons = @import("icons");
const Ui = @import("Ui.zig");
const lui = @import("ui");
const vector = rtm.vector;
const annotate = rtm.annotate;
const editor = @import("editor");
const Debug = @import("inspect").Debug;
const Edit = @import("Edit.zig");
const log = std.log.scoped(.play);

pub const Panel = enum { video };
pub const Shell = @import("shell").Shell(Panel);

pub const speeds = [_]f32{ 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4 };

/// Positions are saved this often while playing (and on every file switch).
const save_every_ns = 30 * std.time.ns_per_s;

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
/// The window: title bar, edges, toasts, drops, the interface's input.
shell: Shell = undefined,
/// Where the video is letterboxed (the whole window).
cell: flex.Node = undefined,
player: *rtm.Player = undefined,
/// Owned paths, in order; `index` is playing.
playlist: std.ArrayList([:0]u8) = .empty,
index: usize = 0,
/// Where each file was left (lib/store), and when it was last saved.
positions: store.Positions,
saved_at: i64 = 0,

/// The debug overlay (lib/inspect): its pages and frame capture.
dbg: Debug = .{},

// state
volume: f32 = 1,
muted: bool = false,
subs: ?*media.Subtitles = null,
sub_choice: SubChoice = .off,
/// External subtitle file given on the command line (applies to the first file).
sub_file: ?[:0]const u8 = null,
/// A dropped subtitle file's path (owned; `sub_choice.file` may point at it).
dropped_sub: ?[:0]u8 = null,
menu: ?Menu = null,
ui_state: Ui.State = .{},
spinner: vector.Picture,
/// Drawings on the current file's frames, what's shown of them on this frame
/// (rebuilt when they, the frame or its size change), the draw mode.
annotations: annotate.Annotations,
drawing: vector.Picture,
drawing_scene: ?vector.Scene = null,
drawing_key: u64 = 0,
draw: Draw = .{},
/// Motion interpolation on (kept across files).
interpolate: bool = false,
/// Spectrum view (video spectrum + audio analyser), and the analyser (lib/fft).
spectrum: bool = false,
analyser: ?rtm.fft.Analyser = null,
/// Exports running in the background (drawings burned in, cuts): they outlive
/// the file that started them.
exports: editor.Exports,
/// Strokes being tracked (one job each), and when their partial tracks were last
/// pulled.
trackers: std.ArrayList(*annotate.Tracker) = .empty,
track_refresh_at: i64 = 0,
/// Edit mode: the cut timeline of the current file, its preview and export.
edit: Edit = .{},
/// Loop at the end (kept across files).
loop: bool = false,
/// This ending of the file was acted on (auto-advance runs once per ending).
advanced: bool = false,
quit: bool = false,

pub const Options = struct {
    files: []const [:0]const u8,
    debug: bool,
    subtitles: ?[:0]const u8,
    speed: f32,
};

/// In place: the window's views and the player point back at `a`. The runtime's
/// process (rt.setProcess) is set (state, output folders).
pub fn init(a: *App, rt: *rtm.Runtime, o: Options) !void {
    const gpa = rt.gpa;
    a.* = .{
        .rt = rt,
        .positions = try store.Positions.load(gpa, rt.files orelse return error.NoProcess),
        .spinner = undefined,
        .annotations = annotate.Annotations.init(gpa),
        .drawing = vector.Picture.initScene(gpa, .{ 1, 1 }),
        .exports = editor.Exports.init(gpa),
        .sub_file = o.subtitles,
    };
    a.dbg.page = if (o.debug) .playback else .hidden;
    errdefer a.positions.deinit();
    a.spinner = try vector.Picture.init(gpa, @embedFile("assets/spinner.json"), .lottie);
    for (o.files) |f| {
        const p = try gpa.dupeSentinel(u8, f, 0);
        a.playlist.append(gpa, p) catch |e| {
            gpa.free(p);
            return e;
        };
    }
    try a.shell.init(rt, .video, .{
        .title = "nurnami-play",
        .mode = .single,
        .size = .{ 1280, 720 },
        .background = .{ 0, 0, 0, 1 },
        .font = fonts.inter_regular,
        .host = .{ .ctx = a, .frame = Ui.frame, .label = Ui.panelLabel, .content = Ui.content, .busy = busy, .prepare_view = prepareView, .input = Ui.input, .idle = Ui.idle },
    });
    a.cell = try a.shell.cell(.video, 0);
    a.player = try a.createPlayer(a.playlist.items[0]);
    a.adopt();
    try a.setSpeed(o.speed);
}

pub fn deinit(a: *App) void {
    const gpa = a.rt.gpa;
    a.rememberPosition();
    a.positions.flush() catch |e| log.err("saving positions: {t}", .{e});
    a.positions.deinit();
    if (a.subs) |s| s.close();
    if (a.dropped_sub) |d| gpa.free(d);
    a.dbg.deinit(gpa);
    a.closeFile(); // trackers, the cut (its export joins the others)
    a.shell.deinit(); // the window: the player lives in its tree; waits for the GPU
    a.spinner.deinit(&a.shell.dev.ctx, &a.shell.dev.heap);
    a.exports.deinit(); // quitting: running exports finish their files
    a.trackers.deinit(gpa);
    a.edit.deinit();
    if (a.analyser) |*an| an.deinit(&a.shell.dev.ctx);
    a.drawing.deinit(&a.shell.dev.ctx, &a.shell.dev.heap);
    if (a.drawing_scene) |*s| s.deinit();
    a.annotations.deinit();
    for (a.playlist.items) |p| gpa.free(p);
    a.playlist.deinit(gpa);
}

fn busy(ctx: *anyopaque) bool {
    const a: *App = @ptrCast(@alignCast(ctx));
    return a.spectrum or a.trackers.items.len > 0 or a.exports.jobs.items.len > 0;
}

/// The analyser's transform, recorded with the interface's frame.
fn prepareView(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    if (!a.spectrum) return;
    if (a.analyser == null) a.analyser = rtm.fft.Analyser.init(&a.shell.dev.ctx) catch |e| blk: {
        log.err("analyser: {t}", .{e});
        break :blk null;
    };
    if (a.analyser) |*an| an.frame(&a.shell.dev.ctx, vt.rec, cmd, .{ .ctx = a.player, .fill = heard });
}

/// The samples the analyser hears: the player's output stream, at its rate.
fn heard(ctx: *anyopaque, out: []f32) ?u32 {
    const p: *rtm.Player = @ptrCast(@alignCast(ctx));
    const s = p.sound orelse return null;
    if (s.outs.items.len == 0 or !p.heardSamples(out)) return null;
    return s.outs.items[0].stream.format.rate;
}

/// A player for `path` in the window (fallible: nothing else changes).
fn createPlayer(a: *App, path: [:0]const u8) !*rtm.Player {
    const p = try rtm.Player.create(a.rt, a.shell.win.root, .{ .path = path, .width = 1280, .height = 720, .looping = false, .letterbox = a.cell });
    a.shell.raiseUi(); // the interface stays above the new video
    return p;
}

/// The new `a.player` takes the settings kept across files, the title, where the
/// file was left, its subtitles.
fn adopt(a: *App) void {
    const p = a.player;
    p.setVolume(if (a.muted) 0 else a.volume);
    p.setLooping(a.loop) catch |e| log.err("looping: {t}", .{e});
    p.view.setInterpolate(a.interpolate);
    p.view.setSpectrum(a.spectrum);
    var tb: [256]u8 = undefined;
    a.shell.setTitle(std.fmt.bufPrint(&tb, "{s} — nurnami-play", .{std.fs.path.basename(p.path)}) catch "nurnami-play");
    // Resume where this file was left (unless near its start or end).
    if (a.positions.get(p.path)) |at| {
        p.seek(at, .exact) catch |e| log.err("resume: {t}", .{e});
        a.say(icons.history, "Resumed at {f}", .{lui.format.Clock{ .ns = at }});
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
    a.positions.put(p.path, p.sourceAt(p.position()), p.video.durationNs()) catch |e| log.err("position: {t}", .{e});
}

/// What belongs to the file playing goes: drawings, tracking jobs (stroke ids
/// restart), the cut (its running export moves to `exports`).
fn closeFile(a: *App) void {
    for (a.trackers.items) |j| j.cancel();
    for (a.trackers.items) |j| {
        const r = j.join();
        if (r.track) |t| t.deinit(a.rt.gpa) else |_| {}
    }
    a.trackers.clearRetainingCapacity();
    a.annotations.deinit();
    a.annotations = annotate.Annotations.init(a.rt.gpa);
    a.drawing_key = 0;
    a.edit.reset(&a.exports);
}

/// The one transition between files: entry `i` plays. The new player opens
/// first; on failure nothing changed (the current file keeps playing).
fn switchTo(a: *App, i: usize) !void {
    if (i >= a.playlist.items.len) return;
    const next = try a.createPlayer(a.playlist.items[i]);
    a.rememberPosition();
    a.positions.flush() catch |e| log.err("saving positions: {t}", .{e});
    a.saved_at = sys.time.monotonicNs();
    const speed = a.player.speed;
    const editing = a.edit.on;
    a.closeFile();
    a.edit.on = false;
    a.player.destroy();
    a.player = next;
    a.index = i;
    a.menu = null;
    a.ui_state.drag = null;
    a.adopt();
    try a.player.setSpeed(speed);
    if (editing) try a.edit.toggle(a);
}

/// The file ended: the next playlist entry that opens plays (those that don't
/// are told and skipped).
fn advance(a: *App) void {
    var i = a.index + 1;
    while (i < a.playlist.items.len) : (i += 1) {
        a.switchTo(i) catch |e| {
            a.say(icons.@"circle-alert", "Can't play {s}: {t}", .{ std.fs.path.basename(a.playlist.items[i]), e });
            continue;
        };
        return;
    }
}

/// Files dropped on the window: added to the playlist; the first plays now.
fn takeDrops(a: *App) !void {
    const gpa = a.rt.gpa;
    const drops = try a.shell.takeDrops();
    defer gpa.free(drops);
    if (drops.len == 0) return;
    // Subtitle files dropped alone apply to what's playing.
    if (drops.len == 1 and isSubtitleFile(drops[0])) {
        a.openSubs(a.player, .{ .file = drops[0] });
        if (a.dropped_sub) |old| gpa.free(old);
        a.dropped_sub = drops[0];
        if (a.subs != null) a.say(icons.captions, "Subtitles: {s}", .{std.fs.path.basename(drops[0])});
        return;
    }
    const first = a.playlist.items.len;
    for (drops, 0..) |d, k| a.playlist.append(gpa, d) catch |e| {
        for (drops[k..]) |rest| gpa.free(rest);
        return e;
    };
    try a.switchTo(first);
    a.say(icons.@"list-plus", "Added {d} file{s}", .{ drops.len, if (drops.len == 1) "" else "s" });
}

fn isSubtitleFile(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".srt", ".ass", ".ssa", ".vtt" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// A short message on screen, with an icon saying what it's about.
pub fn say(a: *App, icon: []const u8, comptime f: []const u8, args: anytype) void {
    a.shell.toast(icon, f, args);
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
            // On the player's timeline: while editing, the cut (clip edges included).
            try p.seek(p.position() + d * a.frameNs(), .exact);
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
        // The window's state is the compositor's (it may leave fullscreen itself).
        .toggle_fullscreen => a.shell.win.setFullscreen(!a.shell.win.fullscreen),
        .exit_fullscreen => if (a.menu != null) {
            a.menu = null;
        } else if (a.shell.win.fullscreen) {
            a.shell.win.setFullscreen(false);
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
            for (p.tracks.of(.audio, &buf)) |t| if (t.index == i) a.say(icons.@"audio-lines", "Audio: {f}", .{lui.format.trackName(t)});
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
                    for (p.tracks.of(.subtitle, &buf)) |t| if (t.index == i) a.say(icons.captions, "Subtitles: {f}", .{lui.format.trackName(t)});
                },
            }
        },
        .next => if (a.index + 1 < a.playlist.items.len) try a.switchTo(a.index + 1) else a.say(icons.@"list-end", "Last in playlist", .{}),
        .prev => if (a.index > 0) try a.switchTo(a.index - 1) else try p.seek(0, .exact),
        .play_index => |i| try a.switchTo(i),
        .screenshot => try a.screenshot(),
        .toggle_menu => |m| a.menu = if (a.menu == m) null else m,
        .close_menu => a.menu = null,
        .debug_page => a.dbg.nextPage(),
        .capture_frame => a.dbg.requestCapture(),
        .toggle_draw => {
            a.draw.on = !a.draw.on;
            if (a.draw.on and !p.paused()) a.act(.toggle_pause);
            a.say(if (a.draw.on) icons.@"pen-line" else icons.@"pen-off", "{s}", .{if (a.draw.on) "Drawing: pen or mouse on the picture" else "Drawing off"});
        },
        .undo_drawing => if (try a.annotations.undo()) a.say(icons.undo, "Undone", .{}) else a.say(icons.undo, "Nothing to undo", .{}),
        .redo_drawing => if (try a.annotations.redo()) a.say(icons.redo, "Redone", .{}) else a.say(icons.redo, "Nothing to redo", .{}),
        .clear_frame_drawing => {
            // From this frame on (earlier frames keep them); undoable.
            const n = try a.annotations.clearAt(a.frameTime() - @divTrunc(a.frameNs(), 2));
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

/// The source (file) time of the frame on screen — strokes are keyed to it, and
/// cuts land on it (the player's timeline may be a cut of the file).
pub fn frameTime(a: *App) i64 {
    return a.player.sourceAt(a.player.position());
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

/// The user's videos folder (lib/store), for exports.
pub fn videosDir(a: *App) ![]u8 {
    return a.rt.files.?.outputDir(a.rt.gpa, .videos);
}

/// Export the file with the drawings burned in → <Videos>/nurnami/<name>-drawn.mkv
/// (never over an earlier one; on its own thread; only the GOPs holding drawings
/// are re-encoded).
fn startExport(a: *App) !void {
    if (a.exports.running(.drawn)) return a.say(icons.hourglass, "Already exporting", .{});
    if (a.annotations.strokes.items.len == 0) return a.say(icons.@"circle-alert", "Nothing drawn yet", .{});
    const gpa = a.rt.gpa;
    const dir = try a.videosDir();
    defer gpa.free(dir);
    var sb: [256]u8 = undefined;
    const out = try a.rt.files.?.uniquePath(gpa, dir, try std.fmt.bufPrint(&sb, "{s}-drawn", .{std.fs.path.stem(a.player.path)}), "mkv");
    defer gpa.free(out);
    a.exports.add(.{ .drawn = try annotate.ExportJob.start(gpa, &a.shell.dev.ctx, &a.shell.dev.heap, &a.annotations, a.player.path, out) });
    a.say(icons.@"file-video", "Exporting {s}…", .{std.fs.path.basename(out)});
}

/// A stroke just finished: track it if tracking is on.
pub fn strokeEnded(a: *App) void {
    if (!a.draw.track) return;
    const s = a.annotations.last() orelse return;
    const j = annotate.Tracker.start(a.rt.gpa, &a.shell.dev.ctx, &a.shell.dev.heap, a.player.path, s, .{}) catch |e| return a.say(icons.@"circle-alert", "Tracking failed: {t}", .{e});
    a.trackers.append(a.rt.gpa, j) catch {
        const r = j.join();
        if (r.track) |t| t.deinit(a.rt.gpa) else |_| {}
    };
}

/// Per frame: tracks and exports that finished, and the drawing shown on this frame.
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
    while (a.exports.takeFinished()) |f| {
        if (f.result) |st| {
            a.say(icons.@"circle-check", "Exported{s} · {d} of {d} GOPs re-encoded, the rest copied", .{ if (f.kind == .cut) " the cut" else "", st.reencoded_gops, st.gops });
        } else |e| a.say(icons.@"circle-alert", "Export failed: {t}", .{e});
    }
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

/// The frame on screen → <Pictures>/nurnami/<file>-<m>m<ss>s.png (lossless;
/// 16-bit for deep sources; never over an earlier one).
fn screenshot(a: *App) !void {
    const gpa = a.rt.gpa;
    const files = a.rt.files.?;
    const px = try a.player.view.capture(gpa) orelse return a.say(icons.camera, "No frame yet", .{});
    defer gpa.free(px.data);
    const png = try media.still.encode(gpa, px, .png);
    defer gpa.free(png);
    const dir = try files.outputDir(gpa, .pictures);
    defer gpa.free(dir);
    const secs: u64 = @intCast(@max(0, @divTrunc(a.player.position(), std.time.ns_per_s)));
    var sb: [256]u8 = undefined;
    const stem = try std.fmt.bufPrint(&sb, "{s}-{d}m{d:0>2}s", .{ std.fs.path.stem(a.player.path), secs / 60, secs % 60 });
    const path = try files.uniquePath(gpa, dir, stem, "png");
    defer gpa.free(path);
    try files.writeAtomic(path, png);
    a.say(icons.camera, "Saved {s}", .{std.fs.path.basename(path)});
}

/// Per frame, before the runtime ticks: playlist advance, drops, positions,
/// background jobs, the debug overlay, the window.
pub fn update(a: *App) !void {
    a.takeDrops() catch |e| a.say(icons.@"circle-alert", "Dropped files: {t}", .{e});
    // At the end: on to the next entry that opens (once per ending).
    if (a.player.finished()) {
        if (!a.advanced) {
            a.advanced = true;
            a.advance();
        }
    } else a.advanced = false;
    const now = sys.time.monotonicNs();
    if (now - a.saved_at > save_every_ns) {
        a.saved_at = now;
        a.rememberPosition();
        a.positions.flush() catch |e| log.err("saving positions: {t}", .{e});
    }
    a.updateDrawing();
    a.edit.update();
    a.dbg.update(a.rt, a.player) catch |e| log.err("frame capture: {t}", .{e});
    Ui.update(a);
    a.shell.update();
}
