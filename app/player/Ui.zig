//! The player's interface, described with lib/ui from the app's state every frame:
//! title, toasts, subtitles, the control bar (seek bar with hover time, play/prev/
//! next, volume, time, speed/subtitle/audio menus, screenshot, fullscreen), and
//! the key bindings. Controls fade out while playing untouched; so does the cursor.
//!
//! Hosted in one full-window scene view: `prepare` composes and lays out, `render`
//! draws, `input` feeds the UI.
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const scene = rtm.scene;
const sys = rtm.sys;
const media = rtm.media;
const vk = gpu.vk;
const lui = @import("ui");
const icons = @import("icons");
const annotate = @import("runtime").annotate;
const App = @import("App.zig");
const Debug = @import("Debug.zig");
const Ui = lui.Ui;
const M = lui.Modifier;
const w = lui.widgets;

const hide_after_ns = 2500 * std.time.ns_per_ms;

/// App-side UI state (the rest lives in `remember` slots).
pub const State = struct {
    osd_until: i64 = 0,
    /// The seek bar or the timeline strip is being dragged (scrubbing).
    seeking: bool = false,
    /// While scrubbing: where the pointer is, as a fraction of what's dragged.
    /// Scrub landings are keyframes (seconds behind), so whatever is dragged shows
    /// this, not the frame on screen — else it jumps back and forth.
    drag: ?f32 = null,

    /// The pointer is over the control bar (keeps it up).
    over_controls: bool = false,

    /// Show the controls for a while (any interaction).
    pub fn poke(s: *State) void {
        s.osd_until = sys.time.monotonicNs() + hide_after_ns;
    }

    pub fn dragTo(s: *State, f: f32) void {
        s.seeking = true;
        s.drag = f;
    }

    pub fn dragEnd(s: *State) void {
        s.seeking = false;
        s.drag = null;
    }
};

// ── host (scene view) ─────────────────────────────────────────────────────

pub fn prepare(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    const k = @as(f32, @floatFromInt(vt.scale120)) / 120.0;
    const size = .{ @as(f32, @floatFromInt(vt.area.extent.width)) / k, @as(f32, @floatFromInt(vt.area.extent.height)) / k };
    a.ui.begin(size, k, sys.time.monotonicNs());
    content(&a.ui, a);
    a.ui.end();
    // Vector pictures (spinner, icons) at their laid-out sizes, before drawing.
    a.dev.heap.bind(cmd);
    a.ui.renderPictures(&a.vectors, &a.dev.ctx, &a.dev.heap, vt.rec, cmd);
    if (a.spectrum) {
        if (a.analyser == null) a.analyser = App.Analyser.init(&a.dev.ctx) catch null;
        if (a.analyser) |*an| {
            an.frame(&a.dev.ctx, vt.rec, cmd, a.player);
            a.ui.animating = true; // keep the bars moving
        }
    }
}

pub fn render(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    a.ui.draw(&a.quads, &a.atlas);
    a.quads.draw(cmd, vt.rec, vt.area) catch |e| std.log.err("ui draw: {t}", .{e});
}

pub fn input(ctx: *anyopaque, e: scene.Event) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    switch (e) {
        .pointer_motion => |m| {
            a.ui.feed(.{ .motion = .{ m.tx, m.ty } });
            a.ui_state.poke();
        },
        .pointer_leave => a.ui.feed(.leave),
        .pen => |p| {
            a.ui.feed(.{ .pen = .{ .pos = .{ p.tx, p.ty }, .pressure = p.pressure, .tilt = p.tilt, .down = p.down, .near = p.near, .eraser = p.eraser, .buttons = p.buttons } });
            a.ui_state.poke();
        },
        .pointer_button => |b| if (b.button == 272) a.ui.feed(.{ .button = .{ .pressed = b.pressed } }),
        .pointer_axis => |ax| if (ax.axis == 0) a.ui.feed(.{ .scroll = ax.value }),
        .key => |k| if (k.pressed) a.ui.feed(.{ .key = .{ .keysym = k.keysym, .codepoint = k.codepoint, .repeat = k.repeat } }),
        else => {},
    }
}

/// Per frame (after composing): the view's cursor, and frames while animating.
pub fn update(a: *App) void {
    const v = &a.osd.views.items[App.v_ui];
    v.cursor = if (!controlsShown(a)) .hidden else switch (a.ui.cursor()) {
        .default => .default,
        .pointer => .pointer,
        .text => .text,
        .grab => .grab,
        .grabbing => .grabbing,
        .ew_resize => .ew_resize,
        .crosshair => .crosshair,
    };
    if (controlsShown(a)) a.rt.loop.wakeAt(a.ui_state.osd_until);
    if (a.ui.animating) a.rt.loop.wakeAt(sys.time.monotonicNs());
}

fn controlsShown(a: *const App) bool {
    const p = a.player;
    return a.ui_state.seeking or a.menu != null or p.paused() or p.finished() or a.ui_state.over_controls or sys.time.monotonicNs() < a.ui_state.osd_until;
}

// ── composition ───────────────────────────────────────────────────────────

fn content(u: *Ui, a: *App) void {
    const shown = controlsShown(a);
    const fade = u.animate(if (shown) 1 else 0, 180);
    a.ui_state.over_controls = false; // set again if the bar is composed

    // The whole window: click to pause, double-click for fullscreen, wheel = volume.
    const root = u.box(M.init().fillMaxSize().hoverable(), .{});
    defer root.end();
    if (root.interaction.clicked) a.act(if (a.menu != null) .close_menu else .toggle_pause);
    if (root.interaction.double_clicked) {
        a.act(.toggle_pause);
        a.act(.toggle_fullscreen);
    }
    if (root.interaction.scroll != 0) a.act(.{ .volume_by = if (root.interaction.scroll > 0) -0.05 else 0.05 });
    for (u.keys()) |k| if (keymap(k.keysym, k.repeat, a.edit.on)) |act| a.act(act);

    subtitles(u, a, fade);
    drawingLayer(u, a);
    if (a.spectrum) analyserBars(u, a);
    if (a.draw.on) drawToolbar(u, a);
    if (a.edit.on) editPanel(u, a);
    loading(u, a);
    if (fade > 0.01) {
        title(u, a, fade);
        controls(u, a, fade);
        if (a.menu) |m| menu(u, a, m);
    }
    if (a.page != .hidden) Debug.content(u, a);
    toast(u, a);
}

fn title(u: *Ui, a: *App, fade: f32) void {
    const top = u.column(M.init().fillMaxWidth().height(110).verticalGradient(.{ 0, 0, 0, 0.5 }, .{ 0, 0, 0, 0 }).padding(.xy(20, 16)).alphaOf(fade), .{});
    defer top.end();
    const r = u.row(.{}, .{ .spacing = 14, .cross = .center });
    defer r.end();
    _ = u.icon(.{}, icons.film, 22, u.theme.colors.on_surface_dim);
    _ = u.text(.{}, std.fs.path.basename(a.player.path), .{ .face = .title });
    if (a.playlist.items.len > 1) {
        _ = u.icon(.{}, icons.@"list-video", 18, u.theme.colors.on_surface_dim);
        u.textf(.{}, .{ .color = u.theme.colors.on_surface_dim }, "{d} / {d}", .{ a.index + 1, a.playlist.items.len });
    }
}

fn controls(u: *Ui, a: *App, fade: f32) void {
    const p = a.player;
    const dock = u.box(M.init().fillMaxSize(), .{ .content_align = .{ .start, .end } });
    defer dock.end();
    const bar = u.column(M.init().fillMaxWidth().verticalGradient(.{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0.62 }).padding(.{ .left = 12, .right = 12, .top = 60, .bottom = 8 }).alphaOf(fade).hoverable(), .{ .spacing = 2 });
    defer bar.end();
    a.ui_state.over_controls = u.pointerIn(bar.interaction.rect);

    seekBar(u, a);

    const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 2 });
    defer row.end();
    if (w.iconButton(u, if (p.paused() or p.finished()) icons.play else icons.pause, .{ .tooltip = "Play / pause (Space)" }).clicked) a.act(.toggle_pause);
    if (w.iconButton(u, icons.@"skip-back", .{ .tooltip = "Previous (P)" }).clicked) a.act(.prev);
    if (w.iconButton(u, icons.@"chevron-left", .{ .tooltip = "Frame back (,)" }).clicked) a.act(.{ .frame_step = -1 });
    if (w.iconButton(u, icons.@"chevron-right", .{ .tooltip = "Frame forward (.)" }).clicked) a.act(.{ .frame_step = 1 });
    if (w.iconButton(u, icons.@"skip-forward", .{ .enabled = a.index + 1 < a.playlist.items.len, .tooltip = "Next (N)" }).clicked) a.act(.next);
    const vol_icon = if (a.muted or a.volume == 0) icons.@"volume-x" else if (a.volume < 0.5) icons.@"volume-1" else icons.@"volume-2";
    if (w.iconButton(u, vol_icon, .{ .tooltip = "Mute (M)" }).clicked) a.act(.toggle_mute);
    const vol = w.slider(u, M.init().width(90).margin(.xy(4, 0)), if (a.muted) 0 else a.volume / 2, .{ .color = u.theme.colors.on_surface, .thumb = 12 });
    if (vol.dragged) |f| a.act(.{ .set_volume = f * 2 });
    u.textf(M.init().margin(.{ .left = 14 }), .{}, "{f}  /  {f}", .{ Time{ .ns = p.position() }, Time{ .ns = p.duration() } });
    u.spacer(M.init().weighted(1));

    var sb: [24]u8 = undefined;
    const speed: []const u8 = (if (p.unclocked) std.fmt.bufPrint(&sb, "max {d:.1}×", .{p.rate}) else std.fmt.bufPrint(&sb, "{d}×", .{p.speed})) catch "";
    if (w.textButton(u, speed, .{ .min_width = 64, .icon = if (p.unclocked) icons.zap else icons.gauge, .tooltip = "Speed ([ ])", .color = if (p.speed == 1 and !p.unclocked) null else u.theme.colors.primary }).clicked) a.act(.{ .toggle_menu = .speed });
    if (w.iconButton(u, icons.@"chart-spline", .{ .tint = if (a.spectrum) u.theme.colors.primary else null, .tooltip = "Spectrum: video and audio (V)" }).clicked) a.act(.toggle_spectrum);
    if (w.iconButton(u, icons.sparkles, .{ .tint = if (a.interpolate) u.theme.colors.primary else null, .tooltip = if (a.interpolate) "Motion interpolation: on (I)" else "Motion interpolation: off (I)" }).clicked) a.act(.toggle_interpolate);
    if (w.iconButton(u, icons.@"pen-line", .{ .tint = if (a.draw.on) u.theme.colors.primary else null, .tooltip = "Draw on frames (E)" }).clicked) a.act(.toggle_draw);
    if (w.iconButton(u, if (a.loop) icons.repeat else icons.@"repeat-off", .{ .tint = if (a.loop) u.theme.colors.primary else null, .tooltip = if (a.loop) "Loop: on (Shift+L)" else "Loop: off (Shift+L)" }).clicked) a.act(.toggle_loop);
    if (w.iconButton(u, icons.scissors, .{ .tint = if (a.edit.on) u.theme.colors.primary else null, .tooltip = "Edit: cut on a timeline (R)" }).clicked) a.act(.toggle_edit);
    if (w.iconButton(u, icons.captions, .{ .tint = if (a.sub_choice == .off) u.theme.colors.on_surface_dim else null, .tooltip = "Subtitles (C)" }).clicked) a.act(.{ .toggle_menu = .subtitles });
    if (w.iconButton(u, icons.@"audio-lines", .{ .tooltip = "Audio track (A)" }).clicked) a.act(.{ .toggle_menu = .audio });
    if (w.iconButton(u, icons.camera, .{ .tooltip = "Screenshot (S)" }).clicked) a.act(.screenshot);
    if (w.iconButton(u, if (a.fullscreen) icons.minimize else icons.maximize, .{ .tooltip = "Fullscreen (F)" }).clicked) a.act(.toggle_fullscreen);
}

/// The seek bar: scrubs (keyframes) while dragged, lands exactly where released;
/// a bubble shows the time under the pointer.
fn seekBar(u: *Ui, a: *App) void {
    const p = a.player;
    const dur = p.duration();
    const holder = u.box(M.init().fillMaxWidth(), .{});
    defer holder.end();
    // While dragging, the thumb stays where it's dragged: scrub landings are
    // keyframes (seconds apart), and showing those made the thumb jump back and forth.
    const frac: f32 = (if (a.edit_dragging) null else a.ui_state.drag) orelse if (dur > 0) std.math.clamp(@as(f32, @floatFromInt(p.position())) / @as(f32, @floatFromInt(dur)), 0, 1) else 0;
    const s = w.slider(u, M.init().fillMaxWidth(), frac, .{ .always_thumb = false, .thumb = 14 });
    const fd: f32 = @floatFromInt(dur);
    if (s.dragged) |f| {
        a.ui_state.dragTo(f);
        a.edit_dragging = false;
        a.act(.{ .seek_to = .{ .frac = f, .scrub = true } });
    }
    if (s.interaction.released) {
        a.ui_state.dragEnd();
        a.act(.{ .seek_to = .{ .frac = s.interaction.fraction[0] } });
    }
    if ((s.interaction.hovered or s.interaction.pressed) and s.interaction.rect.w > 0) {
        var buf: [24]u8 = undefined;
        const label: []const u8 = std.fmt.bufPrint(&buf, "{f}", .{Time{ .ns = @intFromFloat(s.interaction.fraction[0] * fd) }}) catch "";
        const x = s.interaction.fraction[0] * s.interaction.rect.w - 30;
        const bubble = u.box(M.init().height(28).padding(.xy(10, 0)).background(u.theme.colors.surface).rounded(6).floatingOver().offsetBy(std.math.clamp(x, 0, s.interaction.rect.w - 60), -34), .{ .content_align = .{ .center, .center } });
        defer bubble.end();
        _ = u.text(.{}, label, .{});
    }
}

fn menu(u: *Ui, a: *App, which: App.Menu) void {
    const p = a.player;
    const dock = u.box(M.init().fillMaxSize().padding(.{ .right = 12, .bottom = 104 }), .{ .content_align = .{ .end, .end } });
    defer dock.end();
    var items: [40]w.MenuItem = undefined;
    var actions: [40]App.Action = undefined;
    var n: usize = 0;
    const fa = u.frameAllocator();
    switch (which) {
        .speed => {
            for (App.speeds) |s| {
                items[n] = .{ .label = std.fmt.allocPrint(fa, "{d}×{s}", .{ s, if (s == 1) "  (normal)" else "" }) catch "", .selected = !p.unclocked and p.speed == s };
                actions[n] = .{ .set_speed = s };
                n += 1;
            }
            items[n] = .{ .label = "Max — as fast as decoding", .selected = p.unclocked };
            actions[n] = .toggle_unclocked;
            n += 1;
        },
        .audio => {
            var buf: [32]media.tracks.Track = undefined;
            for (p.tracks.of(.audio, &buf)) |t| {
                items[n] = .{ .label = std.fmt.allocPrint(fa, "{f}", .{TrackName{ .t = t }}) catch "", .selected = p.audioTrack() == t.index };
                actions[n] = .{ .set_audio = t.index };
                n += 1;
            }
        },
        .subtitles => {
            items[0] = .{ .label = "Off", .selected = a.sub_choice == .off };
            actions[0] = .{ .set_subs = .off };
            n = 1;
            var buf: [32]media.tracks.Track = undefined;
            for (p.tracks.of(.subtitle, &buf)) |t| {
                const cur = switch (a.sub_choice) {
                    .stream => |i| i == t.index,
                    else => false,
                };
                items[n] = .{ .label = std.fmt.allocPrint(fa, "{f}", .{TrackName{ .t = t }}) catch "", .selected = cur };
                actions[n] = .{ .set_subs = .{ .stream = t.index } };
                n += 1;
            }
            if (a.sub_choice == .file) {
                items[n] = .{ .label = std.fs.path.basename(a.sub_choice.file), .selected = true };
                actions[n] = .{ .set_subs = a.sub_choice };
                n += 1;
            }
        },
    }
    const heading = switch (which) {
        .speed => "Playback speed",
        .audio => "Audio track",
        .subtitles => "Subtitles",
    };
    const heading_icon = switch (which) {
        .speed => icons.gauge,
        .audio => icons.@"audio-lines",
        .subtitles => icons.captions,
    };
    if (w.menu(u, M.init().widthIn(220, 360), heading, heading_icon, items[0..n], icons.check)) |i| {
        a.act(actions[i]);
        a.act(.close_menu);
    }
}

/// Subtitles: centered at the bottom, above the controls while they're up.
fn subtitles(u: *Ui, a: *App, fade: f32) void {
    const s = a.subs orelse return;
    var buf: [1024]u8 = undefined;
    const line = s.active(a.player.sourceAt(a.player.position()), &buf);
    if (line.len == 0) return;
    const dock = u.box(M.init().fillMaxSize().padding(.{ .bottom = 36 + 70 * fade }), .{ .content_align = .{ .center, .end } });
    defer dock.end();
    _ = u.text(M.init().fillWidth(0.8), line, .{ .size = 26, .wrap = true, .align_lines = .center, .outline = .{ 0, 0, 0, 0.85 } });
}

/// The audio analyser: log-spaced bars (dB), bottom left above the controls.
fn analyserBars(u: *Ui, a: *App) void {
    const an = a.analyser orelse return;
    const dock = u.box(M.init().fillMaxSize().padding(.{ .left = 20, .bottom = 110 }), .{ .content_align = .{ .start, .end } });
    defer dock.end();
    const D = struct {
        level: [App.Analyser.bars]f32,
        color: [4]f32,
        fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
            const d: *const @This() = @ptrCast(@alignCast(ctx));
            p.rect(r, .{ 0, 0, 0, 0.45 }, 8);
            const n: f32 = @floatFromInt(App.Analyser.bars);
            const bw = (r.w - 16) / n;
            for (d.level, 0..) |l, i| {
                const h = @max(2, l * (r.h - 16));
                p.rect(.{ .x = r.x + 8 + @as(f32, @floatFromInt(i)) * bw, .y = r.y + r.h - 8 - h, .w = bw - 2, .h = h }, d.color, 2);
            }
        }
    };
    const d = u.frameAllocator().create(D) catch return;
    d.* = .{ .level = an.level, .color = u.theme.colors.primary };
    _ = u.canvas(M.init().size(360, 120), .{ .ctx = d, .draw = D.draw });
}

/// Drawings on the picture: what this frame shows (lib/annotate's scene in a vector
/// picture over the letterboxed video) and, in draw mode, an ink surface there —
/// pen pressure from a tablet, the eraser end erases.
fn drawingLayer(u: *Ui, a: *App) void {
    const pl = a.player.view.placement() orelse return;
    const shown = if (a.drawing_scene) |s| s.shapes.items.len > 0 else false;
    if (!shown and !a.draw.on) return;
    const r = pl.rect;
    const area = u.box(M.init().fillMaxSize(), .{});
    defer area.end();
    const over = M.init().size(r[2], r[3]).offsetBy(r[0], r[1]).floatingOver();
    // Keyed: the picture appears once something is drawn on this frame, and the
    // ink surface must keep its identity (and the press in progress) when it does.
    u.key(1);
    if (shown) _ = u.vector(over, &a.drawing, .{});
    if (!a.draw.on) return;
    u.key(2);
    const ink = w.ink(u, over);
    const t = a.frameTime();
    if (ink.eraser) {
        const aspect = r[2] / @max(1, r[3]);
        for (ink.points) |p| _ = a.annotations.eraseNear(t, p.at, a.draw.width * 2, aspect);
        return;
    }
    if (ink.began) {
        const span = a.strokeSpan();
        a.annotations.begin(span[0], span[1], .{ .color = App.brush_colors[a.draw.color], .width = a.draw.width });
    }
    var buf: [256]annotate.Point = undefined;
    const n = @min(buf.len, ink.points.len);
    for (ink.points[0..n], buf[0..n]) |p, *q| q.* = .{ .at = p.at, .pressure = p.pressure };
    a.annotations.add(buf[0..n]) catch {};
    if (ink.ended) {
        a.annotations.end() catch {};
        a.strokeEnded();
    }
}

/// Draw mode's tools: brush colors, width, how many frames a stroke stays, undo /
/// redo / clear this frame, export, leave.
fn drawToolbar(u: *Ui, a: *App) void {
    const dock = u.box(M.init().fillMaxSize().padding(.{ .top = 70 }), .{ .content_align = .{ .center, .start } });
    defer dock.end();
    const bar = u.row(M.init().background(u.theme.colors.surface).rounded(12).padding(.xy(10, 6)).shadow(8), .{ .spacing = 10 });
    defer bar.end();
    _ = u.icon(.{}, icons.@"pen-line", 18, u.theme.colors.primary);
    for (App.brush_colors, 0..) |col, i| {
        u.key(i + 1);
        const on = a.draw.color == i;
        const sw = u.box(M.init().size(24, 24).circle().clickable().bordered(if (on) 2 else 0, u.theme.colors.on_surface), .{ .content_align = .{ .center, .center } });
        u.spacer(M.init().size(if (on) 14 else 18, if (on) 14 else 18).circle().background(col));
        if (sw.interaction.clicked) a.act(.{ .set_brush_color = @intCast(i) });
        sw.end();
    }
    {
        const wcol = u.row(.{}, .{ .spacing = 6 });
        defer wcol.end();
        _ = u.icon(.{}, icons.brush, 16, u.theme.colors.on_surface_dim);
        const frac = (a.draw.width - 0.002) / (0.05 - 0.002);
        if (w.slider(u, M.init().width(90), frac, .{}).dragged) |f| a.act(.{ .set_brush_width = 0.002 + f * (0.05 - 0.002) });
    }
    {
        const hrow = u.row(.{}, .{ .spacing = 4 });
        defer hrow.end();
        _ = u.icon(.{}, icons.layers, 16, u.theme.colors.on_surface_dim);
        for (App.holds, 0..) |h, i| {
            u.key(i + 100);
            const on = a.draw.hold == h;
            const lab = if (h == 0) "∞" else std.fmt.allocPrint(u.frameAllocator(), "{d}f", .{h}) catch "";
            if (w.chip(u, lab, if (on) u.theme.colors.primary else .{ 1, 1, 1, 0.08 }, if (on) u.theme.colors.on_primary else u.theme.colors.on_surface_dim, M.init().clickable()).clicked) a.act(.{ .set_hold = h });
        }
    }
    if (w.iconButton(u, icons.crosshair, .{ .size = 34, .icon_size = 18, .tint = if (a.draw.track) u.theme.colors.primary else null, .tooltip = if (a.draw.track) "Tracking: on — strokes follow motion (T)" else "Tracking: off (T)" }).clicked) a.act(.toggle_track);
    if (a.trackers.items.len > 0) {
        // Seconds tracked by the newest job.
        _ = u.icon(.{}, icons.@"scan-search", 18, u.theme.colors.primary);
        const j = a.trackers.items[a.trackers.items.len - 1];
        u.textf(.{}, .{ .face = .label, .color = u.theme.colors.on_surface_dim }, "{d:.1} s", .{@as(f64, @floatFromInt(j.progressNs())) / 1e9});
        u.animating = true; // progress and finished jobs are picked up per frame
    }
    if (w.iconButton(u, icons.undo, .{ .size = 34, .icon_size = 18, .tooltip = "Undo (Z)" }).clicked) a.act(.undo_drawing);
    if (w.iconButton(u, icons.redo, .{ .size = 34, .icon_size = 18, .tooltip = "Redo (Y)" }).clicked) a.act(.redo_drawing);
    if (w.iconButton(u, icons.eraser, .{ .size = 34, .icon_size = 18, .tooltip = "Delete what's shown, from here on (Delete)" }).clicked) a.act(.clear_frame_drawing);
    if (a.export_job) |j| {
        _ = u.icon(.{}, icons.hourglass, 18, u.theme.colors.primary);
        w.meter(u, M.init().size(70, 6), j.progress(), u.theme.colors.primary, .{ 1, 1, 1, 0.15 });
        u.animating = true; // keep the progress moving
    } else if (w.iconButton(u, icons.@"file-video", .{ .size = 34, .icon_size = 18, .tooltip = "Export video with drawings (X)" }).clicked) a.act(.export_drawings);
    if (w.iconButton(u, icons.x, .{ .size = 34, .icon_size = 18, .tooltip = "Leave drawing (E)" }).clicked) a.act(.toggle_draw);
}

/// Edit mode: a toolbar and the timeline strip — clips side by side (width by
/// length), the selected one outlined, the playhead; click selects, drag scrubs.
fn editPanel(u: *Ui, a: *App) void {
    const e = &a.edit;
    const t = &(e.tl orelse return);
    const dock = u.box(M.init().fillMaxSize().padding(.{ .left = 16, .right = 16, .bottom = 104 }), .{ .content_align = .{ .center, .end } });
    defer dock.end();
    const panel = u.column(M.init().fillMaxWidth().background(u.theme.colors.surface).rounded(12).padding(.xy(10, 8)).shadow(8).hoverable(), .{ .spacing = 6 });
    defer panel.end();
    if (u.pointerIn(panel.interaction.rect)) a.ui_state.over_controls = true;
    {
        const bar = u.row(M.init().fillMaxWidth(), .{ .spacing = 4, .cross = .center });
        defer bar.end();
        _ = u.icon(.{}, icons.scissors, 18, u.theme.colors.primary);
        const head: i64 = if (a.edit_dragging) if (a.ui_state.drag) |f| @intFromFloat(f * @as(f32, @floatFromInt(t.duration()))) else e.playhead(a) else e.playhead(a);
        u.textf(M.init().margin(.xy(8, 0)), .{}, "{f}  /  {f}", .{ Time{ .ns = head }, Time{ .ns = t.duration() } });
        u.textf(.{}, .{ .color = u.theme.colors.on_surface_dim }, "{d} clip{s}", .{ t.clips.items.len, if (t.clips.items.len == 1) "" else "s" });
        u.spacer(M.init().weighted(1));
        const o: w.IconButtonOptions = .{ .size = 34, .icon_size = 18 };
        if (w.iconButton(u, icons.scissors, withTip(o, "Split at this frame (B)")).clicked) a.act(.{ .edit = .split });
        if (w.iconButton(u, icons.@"arrow-right-to-line", withTip(o, "Clip starts here (I)")).clicked) a.act(.{ .edit = .trim_in });
        if (w.iconButton(u, icons.@"arrow-left-to-line", withTip(o, "Clip ends here (O)")).clicked) a.act(.{ .edit = .trim_out });
        if (w.iconButton(u, icons.@"chevron-left", withTip(o, "Move clip earlier (−)")).clicked) a.act(.{ .edit = .{ .move = -1 } });
        if (w.iconButton(u, icons.@"chevron-right", withTip(o, "Move clip later (=)")).clicked) a.act(.{ .edit = .{ .move = 1 } });
        if (w.iconButton(u, icons.trash, withTip(o, "Remove clip (Delete)")).clicked) a.act(.{ .edit = .remove });
        if (w.iconButton(u, icons.undo, withTip(o, "Undo (Z)")).clicked) a.act(.{ .edit = .undo });
        if (w.iconButton(u, icons.redo, withTip(o, "Redo (Y)")).clicked) a.act(.{ .edit = .redo });
        if (e.job) |j| {
            _ = u.icon(.{}, icons.hourglass, 18, u.theme.colors.primary);
            w.meter(u, M.init().size(70, 6), j.progress(), u.theme.colors.primary, .{ 1, 1, 1, 0.15 });
            u.animating = true;
        } else if (w.iconButton(u, icons.@"file-video", withTip(o, "Export the cut (X)")).clicked) a.act(.{ .edit = .export_cut });
        if (w.iconButton(u, icons.x, withTip(o, "Leave editing (R)")).clicked) a.act(.toggle_edit);
    }
    const strip = u.box(M.init().fillMaxWidth().height(44).hoverable().withCursor(.pointer), .{});
    defer strip.end();
    const dur = t.duration();
    const it = strip.interaction;
    if (it.pressed and dur > 0) {
        const at: i64 = @intFromFloat(it.fraction[0] * @as(f32, @floatFromInt(dur)));
        if (it.began) if (t.locate(at)) |l| a.act(.{ .edit = .{ .select = l.clip } });
        a.ui_state.dragTo(it.fraction[0]);
        a.edit_dragging = true;
        a.act(.{ .edit = .{ .seek = .{ .t = at, .scrub = true } } });
    }
    if (it.released and dur > 0) {
        a.ui_state.dragEnd();
        a.act(.{ .edit = .{ .seek = .{ .t = @intFromFloat(it.fraction[0] * @as(f32, @floatFromInt(dur))) } } });
    }
    const fa = u.frameAllocator();
    const d = fa.create(StripDraw) catch return;
    const fracs = fa.alloc([2]f32, t.clips.items.len) catch return;
    var tiles: std.ArrayList(StripDraw.Tile) = .empty;
    const strip_w = it.rect.w; // last frame's layout (0 on the first: no tiles yet)
    const tile_h = 44.0 - 8.0;
    var start: i64 = 0;
    for (t.clips.items, fracs) |c, *f| {
        const fd: f32 = @floatFromInt(@max(dur, 1));
        f.* = .{ @as(f32, @floatFromInt(start)) / fd, @as(f32, @floatFromInt(start + c.len())) / fd };
        start += c.len();
        // Thumbnails across the clip, each the one nearest the source time at
        // its middle; the last one cut to fit.
        const th = e.thumbs orelse continue;
        const x0 = f[0] * strip_w + 1;
        const x1 = f[1] * strip_w - 1;
        if (x1 - x0 < 2) continue;
        var x = x0;
        while (x < x1) {
            const probe = th.nearest(c.in) orelse break;
            const tw = tile_h * @as(f32, @floatFromInt(probe.size[0])) / @as(f32, @floatFromInt(probe.size[1]));
            const wdt = @min(tw, x1 - x);
            const mid = (x + wdt / 2 - x0) / (x1 - x0);
            const src = c.in + @as(i64, @intFromFloat(mid * @as(f32, @floatFromInt(c.len()))));
            const pic = th.nearest(src) orelse break;
            tiles.append(fa, .{ .x = x, .w = wdt, .texture = pic.sampled.slot(), .u1 = wdt / tw }) catch break;
            x += tw;
        }
    }
    if (e.thumbs) |th| if (!th.done()) {
        u.animating = true; // they arrive as they're made
    };
    d.* = .{
        .tiles = tiles.items,
        .clips = fracs,
        .selected = e.selected,
        .head = (if (a.edit_dragging) a.ui_state.drag else null) orelse (@as(f32, @floatFromInt(e.playhead(a))) / @as(f32, @floatFromInt(@max(dur, 1)))),
        .colors = .{ u.theme.colors.primary, withAlpha(u.theme.colors.primary, 0.6) },
        .outline = u.theme.colors.on_surface,
    };
    _ = u.canvas(M.init().fillMaxSize(), .{ .ctx = d, .draw = StripDraw.draw });
}

fn withTip(o: w.IconButtonOptions, tip: []const u8) w.IconButtonOptions {
    var x = o;
    x.tooltip = tip;
    return x;
}

fn withAlpha(c: [4]f32, alpha: f32) [4]f32 {
    return .{ c[0], c[1], c[2], alpha };
}

const StripDraw = struct {
    /// Thumbnail tiles: x and width (from the strip's left), heap slot, the
    /// shown part's right edge in u.
    const Tile = struct { x: f32, w: f32, texture: u32, u1: f32 };

    tiles: []const Tile,
    /// Each clip's [start, end) as fractions of the timeline.
    clips: []const [2]f32,
    selected: ?usize,
    head: f32,
    colors: [2][4]f32,
    outline: [4]f32,

    fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
        const d: *const StripDraw = @ptrCast(@alignCast(ctx));
        for (d.clips, 0..) |f, i| {
            const x0 = r.x + r.w * f[0] + 1;
            const x1 = r.x + r.w * f[1] - 1;
            const cr: Ui.Rect = .{ .x = x0, .y = r.y + 4, .w = @max(1, x1 - x0), .h = r.h - 8 };
            if (d.selected == i) p.rect(.{ .x = cr.x - 2, .y = cr.y - 2, .w = cr.w + 4, .h = cr.h + 4 }, d.outline, 6);
            p.rect(cr, d.colors[i % 2], 5); // under the thumbnails (and while they load)
        }
        for (d.tiles) |tl| p.image(.{ .x = r.x + tl.x, .y = r.y + 4, .w = tl.w, .h = r.h - 8 }, tl.texture, .{ 0, 0, tl.u1, 1 }, 0);
        // A bar along each clip's bottom tells neighbours apart.
        for (d.clips, 0..) |f, i| {
            const x0 = r.x + r.w * f[0] + 1;
            const x1 = r.x + r.w * f[1] - 1;
            p.rect(.{ .x = x0, .y = r.y + r.h - 8, .w = @max(1, x1 - x0), .h = 4 }, d.colors[i % 2], 2);
        }
        p.rect(.{ .x = r.x + r.w * d.head - 1, .y = r.y, .w = 2, .h = r.h }, .{ 1, 1, 1, 1 }, 1);
    }
};

/// A spinner in the middle while a seek is landing (after 150 ms: quick seeks don't
/// flash it).
fn loading(u: *Ui, a: *App) void {
    const since = u.remember(i64, 0);
    const now = sys.time.monotonicNs();
    // Scrubbing: the moving picture is the feedback — no spinner, no dimming.
    if (a.player.state != .landing or a.ui_state.seeking) {
        since.* = 0;
        _ = u.animate(0, 150);
        return;
    }
    if (since.* == 0) since.* = now;
    // Only a seek that's genuinely slow shows it (quick ones never flash it).
    const t = u.animate(if (now - since.* > 400 * std.time.ns_per_ms) 1 else 0, 150);
    if (t < 0.01) return;
    const dock = u.box(M.init().fillMaxSize(), .{ .content_align = .{ .center, .center } });
    defer dock.end();
    const disc = u.box(M.init().size(72, 72).circle().background(.{ 0, 0, 0, 0.45 }).alphaOf(t), .{ .content_align = .{ .center, .center } });
    defer disc.end();
    _ = u.lottie(M.init().size(48, 48), &a.spinner, .{});
}

fn toast(u: *Ui, a: *App) void {
    const now = sys.time.monotonicNs();
    const visible = now < a.toast.until and a.toast.len > 0;
    const t = u.animate(if (visible) 1 else 0, 150);
    if (t < 0.01 or a.toast.len == 0) return;
    const dock = u.box(M.init().fillMaxSize().padding(.{ .top = 60 }), .{ .content_align = .{ .center, .start } });
    defer dock.end();
    const pill = u.row(M.init().height(38).padding(.{ .left = 14, .right = 18 }).background(u.theme.colors.surface).rounded(19).alphaOf(t).offsetBy(0, (1 - t) * -8), .{ .spacing = 10 });
    defer pill.end();
    _ = u.icon(.{}, a.toast.icon, 18, u.theme.colors.primary);
    _ = u.text(.{}, a.toast.buf[0..a.toast.len], .{});
}

// ── formatting ────────────────────────────────────────────────────────────

/// Media time formatted h:mm:ss / m:ss.
pub const Time = struct {
    ns: i64,
    pub fn format(t: Time, wr: *std.Io.Writer) std.Io.Writer.Error!void {
        const s: u64 = @intCast(@max(0, @divTrunc(t.ns, std.time.ns_per_s)));
        if (s >= 3600) try wr.print("{d}:{d:0>2}:{d:0>2}", .{ s / 3600, (s / 60) % 60, s % 60 }) else try wr.print("{d}:{d:0>2}", .{ s / 60, s % 60 });
    }
};

/// "English · Second (aac)" from a track's labels.
pub const TrackName = struct {
    t: media.tracks.Track,
    pub fn format(n: TrackName, wr: *std.Io.Writer) std.Io.Writer.Error!void {
        const t = n.t;
        var any = false;
        if (t.language.len > 0) {
            try wr.print("{s}", .{languageName(t.language)});
            any = true;
        }
        if (t.title.len > 0) {
            try wr.print("{s}{s}", .{ if (any) " · " else "", t.title });
            any = true;
        }
        if (!any) try wr.print("Track {d}", .{t.index});
        try wr.print(" ({s})", .{t.codec});
    }
};

fn languageName(code: []const u8) []const u8 {
    const names = .{
        .{ "eng", "English" }, .{ "fra", "French" },     .{ "fre", "French" },   .{ "deu", "German" },
        .{ "ger", "German" },  .{ "spa", "Spanish" },    .{ "ita", "Italian" },  .{ "jpn", "Japanese" },
        .{ "ara", "Arabic" },  .{ "por", "Portuguese" }, .{ "rus", "Russian" }, .{ "chi", "Chinese" },
        .{ "zho", "Chinese" }, .{ "kor", "Korean" },
    };
    inline for (names) |n| if (std.mem.eql(u8, code, n[0])) return n[1];
    return code;
}

// ── keys ──────────────────────────────────────────────────────────────────

/// Keyboard bindings (keysyms; letters are their lowercase codepoint).
///   Space / K   play/pause           ← →  5 s (hold: scrub)      J L  10 s
///   ↑ ↓         volume               M    mute                  F    fullscreen
///   , .         frame step           [ ]  speed                 Backspace  normal speed
///   U           unclocked: as fast as decoding (audio follows)
///   C           subtitles            A    audio track           S    screenshot
///   N / PgDn    next                 P / PgUp  previous          0–9  jump to 0–90%
///   Home End    start / end          D    debug overlay         Esc  leave fullscreen / menu
///   Q           quit
pub fn keymap(keysym: u32, repeat: bool, editing: bool) ?App.Action {
    // Editing takes over a few keys (drawing's undo/redo/delete/export among them).
    if (editing) if (switch (keysym) {
        'b' => if (repeat) null else App.Action{ .edit = .split },
        'i' => if (repeat) null else App.Action{ .edit = .trim_in },
        'o' => if (repeat) null else App.Action{ .edit = .trim_out },
        0xffff => if (repeat) null else App.Action{ .edit = .remove }, // Delete
        '-' => App.Action{ .edit = .{ .move = -1 } },
        '=' => App.Action{ .edit = .{ .move = 1 } },
        'z' => App.Action{ .edit = .undo },
        'y' => App.Action{ .edit = .redo },
        'x' => if (repeat) null else App.Action{ .edit = .export_cut },
        else => @as(?App.Action, null),
    }) |act| return act;
    return switch (keysym) {
        'r' => if (repeat) null else .toggle_edit,
        'L' => if (repeat) null else .toggle_loop, // Shift+L (l is +10 s)
        ' ', 'k' => if (repeat) null else .toggle_pause,
        0xff51 => .{ .seek_by = .{ .s = -5, .scrub = repeat } }, // Left
        0xff53 => .{ .seek_by = .{ .s = 5, .scrub = repeat } }, // Right
        'j' => .{ .seek_by = .{ .s = -10, .scrub = repeat } },
        'l' => .{ .seek_by = .{ .s = 10, .scrub = repeat } },
        0xff52 => .{ .volume_by = 0.05 }, // Up
        0xff54 => .{ .volume_by = -0.05 }, // Down
        'm' => if (repeat) null else .toggle_mute,
        'f' => if (repeat) null else .toggle_fullscreen,
        ',' => .{ .frame_step = -1 },
        '.' => .{ .frame_step = 1 },
        '[' => .{ .speed_step = -1 },
        ']' => .{ .speed_step = 1 },
        0xff08 => .{ .set_speed = 1 }, // BackSpace
        'u' => if (repeat) null else .toggle_unclocked,
        'c' => if (repeat) null else .cycle_subs,
        'a' => if (repeat) null else .cycle_audio,
        's' => if (repeat) null else .screenshot,
        'n', 0xff56 => if (repeat) null else .next, // PgDn
        'p', 0xff55 => if (repeat) null else .prev, // PgUp
        '0'...'9' => .{ .seek_to = .{ .frac = @as(f32, @floatFromInt(keysym - '0')) / 10 } },
        0xff50 => .{ .seek_to = .{ .frac = 0 } }, // Home
        0xff57 => .{ .seek_to = .{ .frac = 0.999 } }, // End
        'd' => if (repeat) null else .debug_page,
        'g' => if (repeat) null else .capture_frame,
        0xff1b => .exit_fullscreen, // Esc (closes a menu first, see App.act)
        'e' => if (repeat) null else .toggle_draw,
        'i' => if (repeat) null else .toggle_interpolate,
        'v' => if (repeat) null else .toggle_spectrum,
        't' => if (repeat) null else .toggle_track,
        'z' => .undo_drawing,
        'y' => .redo_drawing,
        0xffff => if (repeat) null else .clear_frame_drawing, // Delete
        'x' => if (repeat) null else .export_drawings,
        'q' => .quit,
        else => null,
    };
}

test "keymap: repeats scrub, toggles don't repeat" {
    try std.testing.expectEqual(true, keymap(0xff53, true, false).?.seek_by.scrub);
    try std.testing.expectEqual(@as(?App.Action, null), keymap(' ', true, false));
    try std.testing.expectEqual(@as(f32, 0.3), keymap('3', false, false).?.seek_to.frac);
    // Editing: Z undoes the cut, not the drawing; other keys unchanged.
    try std.testing.expectEqual(App.Action{ .edit = .undo }, keymap('z', false, true).?);
    try std.testing.expectEqual(App.Action.undo_drawing, keymap('z', false, false).?);
    try std.testing.expectEqual(App.Action.toggle_pause, keymap(' ', false, true).?);
    // Shift+L loops; plain l still seeks.
    try std.testing.expectEqual(App.Action.toggle_loop, keymap('L', false, false).?);
    try std.testing.expectEqual(@as(f32, 10), keymap('l', false, false).?.seek_by.s);
}
