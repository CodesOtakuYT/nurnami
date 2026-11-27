//! The player's on-screen interface, drawn into one full-window view: the control
//! bar (seek bar with hover time, play/prev/next, volume, time, speed, subtitle and
//! audio menus, screenshot, fullscreen), the title, toasts, and subtitles.
//!
//! `layout` computes every rectangle from the window size; `render` draws from it
//! and `input` hit-tests against it, so what you see is exactly what you click.
//! Every input becomes an `App.Action` (keys through `keymap`).
const Ui = @This();
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const scene = rtm.scene;
const sys = rtm.sys;
const media = rtm.media;
const vk = gpu.vk;
const icons = @import("icons");
const App = @import("App.zig");

const hide_after_ns = 2500 * std.time.ns_per_ms;
const double_click_ns = 350 * std.time.ns_per_ms;
const bar_h: f32 = 92;
const btn: f32 = 40;
const menu_item_h: f32 = 32;
const menu_w: f32 = 240;

// Colors: sRGB, premultiplied.
const white = [4]f32{ 1, 1, 1, 1 };
const dim = [4]f32{ 0.72, 0.72, 0.76, 1 };
const accent = [4]f32{ 0.98, 0.56, 0.12, 1 };
const panel = [4]f32{ 0.07 * 0.92, 0.075 * 0.92, 0.085 * 0.92, 0.92 };
const hover_bg = [4]f32{ 0.12, 0.12, 0.12, 0.12 };

pub const Drag = enum { none, seek, volume };

osd_until: i64 = 0,
pointer: [2]f32 = .{ -1, -1 },
drag: Drag = .none,
last_click: i64 = 0,
/// The view's size in logical units (from the last render).
size: [2]f32 = .{ 1280, 720 },

/// Show the controls for a while (any interaction).
pub fn poke(u: *Ui) void {
    u.osd_until = sys.time.monotonicNs() + hide_after_ns;
}

fn shown(u: *const Ui, a: *const App) bool {
    if (u.drag != .none or a.menu != null or a.player.paused()) return true;
    if (u.pointer[1] >= u.size[1] - bar_h and u.pointer[1] <= u.size[1]) return true;
    return sys.time.monotonicNs() < u.osd_until;
}

// ── layout ────────────────────────────────────────────────────────────────

pub const Button = enum { play, prev, next, mute, speed, subtitles, audio, screenshot, fullscreen };

const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    fn has(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and px < r.x + r.w and py >= r.y and py < r.y + r.h;
    }
};

const Layout = struct {
    bar: Rect,
    /// Hit area of the seek bar (the drawn track is thinner, centered in it).
    track: Rect,
    volume: Rect,
    buttons: std.EnumArray(Button, Rect),
    time_x: f32,
    row_y: f32,
    menu: ?Rect,
    menu_items: usize,
};

fn layout(a: *const App, w: f32, h: f32) Layout {
    const bar: Rect = .{ .x = 0, .y = h - bar_h, .w = w, .h = bar_h };
    const row_y = h - btn - 10;
    var b: std.EnumArray(Button, Rect) = .initUndefined();
    var x: f32 = 12;
    inline for (.{ Button.play, Button.prev, Button.next, Button.mute }) |id| {
        b.set(id, .{ .x = x, .y = row_y, .w = btn, .h = btn });
        x += btn + 2;
    }
    const volume: Rect = .{ .x = x + 2, .y = row_y + btn / 2 - 9, .w = 90, .h = 18 };
    const time_x = volume.x + volume.w + 18;
    var rx = w - 12;
    inline for (.{ Button.fullscreen, Button.screenshot, Button.audio, Button.subtitles }) |id| {
        rx -= btn;
        b.set(id, .{ .x = rx, .y = row_y, .w = btn, .h = btn });
        rx -= 2;
    }
    rx -= 84;
    b.set(.speed, .{ .x = rx, .y = row_y, .w = 84, .h = btn });

    const n = menuLen(a);
    const menu: ?Rect = if (a.menu) |m| blk: {
        const anchor = b.get(switch (m) {
            .speed => .speed,
            .audio => .audio,
            .subtitles => .subtitles,
        });
        const mh = @as(f32, @floatFromInt(n)) * menu_item_h + 40;
        break :blk .{ .x = std.math.clamp(anchor.x + anchor.w - menu_w, 8, w - menu_w - 8), .y = bar.y - mh - 6, .w = menu_w, .h = mh };
    } else null;
    return .{ .bar = bar, .track = .{ .x = 16, .y = bar.y + 8, .w = w - 32, .h = 20 }, .volume = volume, .buttons = b, .time_x = time_x, .row_y = row_y, .menu = menu, .menu_items = n };
}

const max_items = 32;

/// The open menu's entries: label + the action choosing it + whether it's current.
const Item = struct {
    label: [64]u8 = undefined,
    len: usize = 0,
    action: App.Action,
    current: bool,

    fn setLabel(it: *Item, comptime f: []const u8, args: anytype) void {
        const out: []const u8 = std.fmt.bufPrint(&it.label, f, args) catch "";
        it.len = out.len;
    }
};

fn menuItems(a: *const App, out: *[max_items]Item) []Item {
    var n: usize = 0;
    const p = a.player;
    switch (a.menu orelse return out[0..0]) {
        .speed => {
            for (App.speeds) |s| {
                out[n] = .{ .action = .{ .set_speed = s }, .current = !p.unclocked and p.speed == s };
                out[n].setLabel("{d}×{s}", .{ s, if (s == 1) "  (normal)" else "" });
                n += 1;
            }
            out[n] = .{ .action = .toggle_unclocked, .current = p.unclocked };
            out[n].setLabel("Max — as fast as decoding", .{});
            n += 1;
        },
        .audio => {
            var buf: [max_items]media.tracks.Track = undefined;
            for (p.tracks.of(.audio, &buf)) |t| {
                out[n] = .{ .action = .{ .set_audio = t.index }, .current = p.audioTrack() == t.index };
                out[n].setLabel("{f}", .{TrackName{ .t = t }});
                n += 1;
            }
        },
        .subtitles => {
            out[0] = .{ .action = .{ .set_subs = .off }, .current = a.sub_choice == .off };
            out[0].setLabel("Off", .{});
            n = 1;
            var buf: [max_items]media.tracks.Track = undefined;
            for (p.tracks.of(.subtitle, &buf)) |t| {
                if (n == max_items) break;
                const cur = switch (a.sub_choice) {
                    .stream => |i| i == t.index,
                    else => false,
                };
                out[n] = .{ .action = .{ .set_subs = .{ .stream = t.index } }, .current = cur };
                out[n].setLabel("{f}", .{TrackName{ .t = t }});
                n += 1;
            }
            if (a.sub_choice == .file and n < max_items) {
                out[n] = .{ .action = .{ .set_subs = a.sub_choice }, .current = true };
                out[n].setLabel("{s}", .{std.fs.path.basename(a.sub_choice.file)});
                n += 1;
            }
        },
    }
    return out[0..n];
}

fn menuLen(a: *const App) usize {
    var items: [max_items]Item = undefined;
    return menuItems(a, &items).len;
}

const Target = union(enum) { none, track, volume, button: Button, menu_item: usize, menu_bg };

fn hit(l: Layout, x: f32, y: f32) Target {
    if (l.menu) |m| if (m.has(x, y)) {
        const i = (y - m.y - 34) / menu_item_h;
        if (i >= 0 and @as(usize, @intFromFloat(i)) < l.menu_items) return .{ .menu_item = @intFromFloat(i) };
        return .menu_bg;
    };
    if (l.track.has(x, y)) return .track;
    if (l.volume.has(x, y)) return .volume;
    for (std.enums.values(Button)) |b| if (l.buttons.get(b).has(x, y)) return .{ .button = b };
    return .none;
}

// ── per frame ─────────────────────────────────────────────────────────────

/// Cursor: hidden while playing with the controls hidden; a hand over controls.
pub fn update(u: *Ui, a: *App) void {
    const v = &a.osd.views.items[App.v_ui];
    const show = u.shown(a);
    const l = layout(a, u.size[0], u.size[1]);
    v.cursor = switch (u.drag) {
        .seek, .volume => .grabbing,
        .none => if (!show) .hidden else switch (hit(l, u.pointer[0], u.pointer[1])) {
            .none, .menu_bg => .default,
            else => .pointer,
        },
    };
    // Keep animating while visible (hover time, clock) and wake to hide on time.
    if (show) a.rt.loop.wakeAt(u.osd_until);
}

pub fn prepare(ctx: *anyopaque, _: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    a.setFontScale(vt.scale120);
    const k = @as(f32, @floatFromInt(vt.scale120)) / 120.0;
    a.ui.size = .{ @as(f32, @floatFromInt(vt.area.extent.width)) / k, @as(f32, @floatFromInt(vt.area.extent.height)) / k };
}

/// Media time formatted h:mm:ss / m:ss.
pub const Time = struct {
    ns: i64,
    pub fn format(t: Time, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s: u64 = @intCast(@max(0, @divTrunc(t.ns, std.time.ns_per_s)));
        if (s >= 3600) try w.print("{d}:{d:0>2}:{d:0>2}", .{ s / 3600, (s / 60) % 60, s % 60 }) else try w.print("{d}:{d:0>2}", .{ s / 60, s % 60 });
    }
};

/// "English · Second · aac" from a track's labels.
pub const TrackName = struct {
    t: media.tracks.Track,
    pub fn format(n: TrackName, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const t = n.t;
        var any = false;
        if (t.language.len > 0) {
            try w.print("{s}", .{languageName(t.language)});
            any = true;
        }
        if (t.title.len > 0) {
            try w.print("{s}{s}", .{ if (any) " · " else "", t.title });
            any = true;
        }
        if (!any) try w.print("Track {d}", .{t.index});
        try w.print(" ({s})", .{t.codec});
    }
};

fn languageName(code: []const u8) []const u8 {
    const names = .{
        .{ "eng", "English" }, .{ "fra", "French" },   .{ "fre", "French" },   .{ "deu", "German" },
        .{ "ger", "German" },  .{ "spa", "Spanish" },  .{ "ita", "Italian" },  .{ "jpn", "Japanese" },
        .{ "ara", "Arabic" },  .{ "por", "Portuguese" }, .{ "rus", "Russian" }, .{ "chi", "Chinese" },
        .{ "zho", "Chinese" }, .{ "kor", "Korean" },
    };
    inline for (names) |n| if (std.mem.eql(u8, code, n[0])) return n[1];
    return code;
}

const Draw = struct {
    a: *App,
    g: scene.Painter,
    k: f32,

    /// Text with its top-left at (x, y) in logical units; returns its width.
    fn txt(d: Draw, font: *const text.Font, x: f32, y: f32, color: [4]f32, s: []const u8) f32 {
        const r = font.shape(d.a.rt.gpa, s) catch return 0;
        defer r.deinit(d.a.rt.gpa);
        text.draw.run(&d.a.quads, &d.a.atlas, font, r, @round(x * d.k), @round(y * d.k + font.ascent()), color) catch {};
        return r.advance / d.k;
    }

    fn width(d: Draw, font: *const text.Font, s: []const u8) f32 {
        const r = font.shape(d.a.rt.gpa, s) catch return 0;
        defer r.deinit(d.a.rt.gpa);
        return r.advance / d.k;
    }

    fn print(d: Draw, font: *const text.Font, x: f32, y: f32, color: [4]f32, comptime f: []const u8, args: anytype) f32 {
        var buf: [160]u8 = undefined;
        return d.txt(font, x, y, color, std.fmt.bufPrint(&buf, f, args) catch return 0);
    }

    /// An icon centered in `r`.
    fn icon(d: Draw, r: Rect, cp: u21, color: [4]f32) void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        const w = d.width(&d.a.icon_font, buf[0..n]);
        const h = d.a.icon_font.lineHeight() / d.k;
        _ = d.txt(&d.a.icon_font, r.x + (r.w - w) / 2, r.y + (r.h - h) / 2, color, buf[0..n]);
    }
};

pub fn render(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    const u = &a.ui;
    const g = scene.Painter.init(&a.quads, vt);
    const d: Draw = .{ .a = a, .g = g, .k = g.k };
    const w = u.size[0];
    const h = u.size[1];
    const show = u.shown(a);
    const l = layout(a, w, h);
    const p = a.player;
    const now = sys.time.monotonicNs();

    // Subtitles: above the bar when it's up.
    if (a.subs) |s| {
        var buf: [1024]u8 = undefined;
        const line = s.active(p.position(), &buf);
        if (line.len > 0) drawSubtitle(d, line, w, if (show) l.bar.y - 12 else h - 40);
    }

    if (show) {
        // Soft shades so the controls read on any picture: eased, dithered.
        g.gradient(0, l.bar.y - 90, w, bar_h + 90, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0.62 });
        g.gradient(0, 0, w, 110, .{ 0, 0, 0, 0.5 }, .{ 0, 0, 0, 0 });
        // Title (and playlist position).
        const name = std.fs.path.basename(p.path);
        const tw = d.txt(&a.font_big, 20, 16, white, name);
        if (a.playlist.items.len > 1) _ = d.print(&a.font, 20 + tw + 14, 24, dim, "{d} / {d}", .{ a.index + 1, a.playlist.items.len });

        drawTrack(d, l, u);

        // Buttons.
        const over = hit(l, u.pointer[0], u.pointer[1]);
        for (std.enums.values(Button)) |b| {
            const r = l.buttons.get(b);
            if (over == .button and over.button == b) g.rounded(r.x, r.y, r.w, r.h, 8, hover_bg);
            if (b == .speed) {
                var sb: [24]u8 = undefined;
                const st: []const u8 = (if (p.unclocked) std.fmt.bufPrint(&sb, "max {d:.1}×", .{p.rate}) else std.fmt.bufPrint(&sb, "{d}×", .{p.speed})) catch "";
                const sw = d.width(&a.font, st);
                _ = d.txt(&a.font, r.x + (r.w - sw) / 2, r.y + 11, if (p.speed == 1 and !p.unclocked) white else accent, st);
                continue;
            }
            const cp: u21 = switch (b) {
                .play => if (p.paused() or p.finished()) icons.play else icons.pause,
                .prev => icons.@"skip-back",
                .next => icons.@"skip-forward",
                .mute => if (a.muted or a.volume == 0) icons.@"volume-x" else if (a.volume < 0.5) icons.@"volume-1" else icons.@"volume-2",
                .subtitles => icons.captions,
                .audio => icons.@"audio-lines",
                .screenshot => icons.camera,
                .fullscreen => if (a.fullscreen) icons.minimize else icons.maximize,
                .speed => unreachable,
            };
            const enabled = switch (b) {
                .next => a.index + 1 < a.playlist.items.len,
                .subtitles => a.sub_choice != .off,
                else => true,
            };
            d.icon(r, cp, if (enabled) white else dim);
        }

        // Volume slider.
        const vr = l.volume;
        const vol = if (a.muted) 0 else a.volume / 2;
        g.rounded(vr.x, vr.y + 7, vr.w, 4, 2, .{ 0.35, 0.35, 0.35, 0.7 });
        g.rounded(vr.x, vr.y + 7, vr.w * vol, 4, 2, white);
        g.rounded(vr.x + vr.w * vol - 6, vr.y + 3, 12, 12, 6, white);

        // Time.
        _ = d.print(&a.font, l.time_x, l.row_y + 11, white, "{f}  /  {f}", .{ Time{ .ns = p.position() }, Time{ .ns = p.duration() } });

        if (l.menu) |m| drawMenu(d, a, l, m, over);
    }

    // Toast.
    if (now < a.toast.until and a.toast.len > 0) {
        const s = a.toast.buf[0..a.toast.len];
        const tw = d.width(&a.font, s);
        const x = (w - tw) / 2;
        g.rounded(x - 16, 60, tw + 32, 34, 17, panel);
        _ = d.txt(&a.font, x, 68, white, s);
    }

    a.quads.draw(cmd, vt.rec, vt.area) catch |e| std.log.err("ui draw: {t}", .{e});
}

fn drawTrack(d: Draw, l: Layout, u: *const Ui) void {
    const g = d.g;
    const p = d.a.player;
    const t = l.track;
    const dur = p.duration();
    const frac: f32 = if (dur > 0) std.math.clamp(@as(f32, @floatFromInt(p.position())) / @as(f32, @floatFromInt(dur)), 0, 1) else 0;
    const hovering = t.has(u.pointer[0], u.pointer[1]) or u.drag == .seek;
    const th: f32 = if (hovering) 6 else 4;
    const ty = t.y + (t.h - th) / 2;
    g.rounded(t.x, ty, t.w, th, th / 2, .{ 0.4, 0.4, 0.4, 0.6 });
    if (hovering) {
        const hx = std.math.clamp(u.pointer[0], t.x, t.x + t.w);
        g.rounded(t.x, ty, hx - t.x, th, th / 2, .{ 0.55, 0.55, 0.55, 0.6 });
    }
    g.rounded(t.x, ty, t.w * frac, th, th / 2, accent);
    if (hovering) {
        const r: f32 = 7;
        g.rounded(t.x + t.w * frac - r, t.y + t.h / 2 - r, 2 * r, 2 * r, r, accent);
        // Hover time bubble.
        const hx = std.math.clamp(u.pointer[0], t.x, t.x + t.w);
        const at: i64 = @intFromFloat((hx - t.x) / t.w * @as(f32, @floatFromInt(dur)));
        var buf: [32]u8 = undefined;
        const s: []const u8 = std.fmt.bufPrint(&buf, "{f}", .{Time{ .ns = at }}) catch "";
        const sw = d.width(&d.a.font, s);
        const bx = std.math.clamp(hx - sw / 2 - 10, 4, u.size[0] - sw - 24);
        g.rounded(bx, t.y - 36, sw + 20, 28, 6, panel);
        _ = d.txt(&d.a.font, bx + 10, t.y - 31, white, s);
    }
}

fn drawMenu(d: Draw, a: *App, l: Layout, m: Rect, over: Target) void {
    const g = d.g;
    g.rounded(m.x, m.y, m.w, m.h, 10, panel);
    _ = d.txt(&a.font, m.x + 16, m.y + 10, dim, switch (a.menu.?) {
        .speed => "Playback speed",
        .audio => "Audio track",
        .subtitles => "Subtitles",
    });
    var items: [max_items]Item = undefined;
    for (menuItems(a, &items), 0..) |it, i| {
        const y = m.y + 34 + @as(f32, @floatFromInt(i)) * menu_item_h;
        if (over == .menu_item and over.menu_item == i) g.rounded(m.x + 6, y, m.w - 12, menu_item_h, 6, hover_bg);
        if (it.current) d.icon(.{ .x = m.x + 8, .y = y, .w = 24, .h = menu_item_h }, icons.check, accent);
        _ = d.txt(&a.font, m.x + 38, y + 7, if (it.current) white else dim, it.label[0..it.len]);
    }
    _ = l;
}

/// Centered, wrapped, outlined text with its last line's bottom at `bottom`.
fn drawSubtitle(d: Draw, s: []const u8, w: f32, bottom: f32) void {
    const a = d.a;
    const font = &a.font_big;
    const lay = text.Layout.init(a.rt.gpa, font, s, w * 0.8 * d.k) catch return;
    defer lay.deinit(a.rt.gpa);
    const top = bottom * d.k - lay.height;
    const outline = [_][2]f32{ .{ -2, 0 }, .{ 2, 0 }, .{ 0, -2 }, .{ 0, 2 }, .{ -1.5, -1.5 }, .{ 1.5, -1.5 }, .{ -1.5, 1.5 }, .{ 1.5, 1.5 } };
    for (lay.lines) |line| {
        const x0 = (w * d.k - line.width) / 2;
        for (line.runs) |run| {
            for (outline) |o| text.draw.run(&a.quads, &a.atlas, font, run.run, x0 + run.x + o[0] * d.k, top + line.baseline + o[1] * d.k, .{ 0, 0, 0, 0.85 }) catch {};
            text.draw.run(&a.quads, &a.atlas, font, run.run, x0 + run.x, top + line.baseline, white) catch {};
        }
    }
}

// ── input ─────────────────────────────────────────────────────────────────

pub fn input(ctx: *anyopaque, e: scene.Event) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    const u = &a.ui;
    switch (e) {
        .pointer_motion => |m| {
            u.pointer = .{ m.tx, m.ty };
            u.poke();
            u.dragTo(a, false);
        },
        .pointer_leave => u.pointer = .{ -1, -1 },
        .pointer_button => |b| if (b.button == 272) {
            if (b.pressed) u.press(a) else u.release(a);
        },
        .pointer_axis => |ax| if (ax.axis == 0) a.act(.{ .volume_by = if (ax.value > 0) -0.05 else 0.05 }),
        .key => |k| if (k.pressed) if (keymap(k.keysym, k.repeat)) |act| a.act(act),
        else => {},
    }
}

fn press(u: *Ui, a: *App) void {
    const l = layout(a, u.size[0], u.size[1]);
    const t = hit(l, u.pointer[0], u.pointer[1]);
    switch (t) {
        .track => {
            u.drag = .seek;
            u.dragTo(a, false);
        },
        .volume => {
            u.drag = .volume;
            u.dragTo(a, false);
        },
        .button => |b| {
            a.act(switch (b) {
                .play => .toggle_pause,
                .prev => .prev,
                .next => .next,
                .mute => .toggle_mute,
                .speed => .{ .toggle_menu = .speed },
                .subtitles => .{ .toggle_menu = .subtitles },
                .audio => .{ .toggle_menu = .audio },
                .screenshot => .screenshot,
                .fullscreen => .toggle_fullscreen,
            });
        },
        .menu_item => |i| {
            var items: [max_items]Item = undefined;
            const list = menuItems(a, &items);
            if (i < list.len) a.act(list[i].action);
            a.act(.close_menu);
        },
        .menu_bg => {},
        .none => {
            if (a.menu != null) return a.act(.close_menu);
            // Click toggles pause; a double click toggles fullscreen (and undoes the
            // first click's pause toggle).
            const now = sys.time.monotonicNs();
            if (now - u.last_click < double_click_ns) {
                a.act(.toggle_pause);
                a.act(.toggle_fullscreen);
                u.last_click = 0;
            } else {
                a.act(.toggle_pause);
                u.last_click = now;
            }
        },
    }
}

fn release(u: *Ui, a: *App) void {
    if (u.drag == .seek) u.dragTo(a, true);
    u.drag = .none;
}

/// Apply a drag at the pointer: seeking scrubs (keyframes) while moving and lands
/// exactly on release; the volume follows the pointer.
fn dragTo(u: *Ui, a: *App, final: bool) void {
    const l = layout(a, u.size[0], u.size[1]);
    switch (u.drag) {
        .none => {},
        .seek => {
            const f = (u.pointer[0] - l.track.x) / l.track.w;
            a.act(.{ .seek_to = .{ .frac = f, .scrub = !final } });
        },
        .volume => a.act(.{ .set_volume = std.math.clamp((u.pointer[0] - l.volume.x) / l.volume.w, 0, 1) * 2 }),
    }
}

/// Keyboard bindings (keysyms; letters are their lowercase codepoint).
///   Space / K   play/pause           ← →  5 s (hold: scrub)      J L  10 s
///   ↑ ↓         volume               M    mute                  F    fullscreen
///   , .         frame step           [ ]  speed                 Backspace  normal speed
///   U           unclocked: as fast as decoding (audio follows)
///   C           subtitles            A    audio track           S    screenshot
///   N / PgDn    next                 P / PgUp  previous          0–9  jump to 0–90%
///   Home End    start / end          D    debug overlay         Esc  leave fullscreen / menu
///   Q           quit
pub fn keymap(keysym: u32, repeat: bool) ?App.Action {
    return switch (keysym) {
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
        0xff1b => .exit_fullscreen, // Esc (closes a menu first, see act)
        'q' => .quit,
        else => null,
    };
}

test "keymap: repeats scrub, toggles don't repeat" {
    try std.testing.expectEqual(true, keymap(0xff53, true).?.seek_by.scrub);
    try std.testing.expectEqual(@as(?App.Action, null), keymap(' ', true));
    try std.testing.expectEqual(@as(f32, 0.3), keymap('3', false).?.seek_to.frac);
}
