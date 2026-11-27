//! nurnami-edit's interface, described with lib/ui from the app's state every
//! frame: the title bar, the panel (transport, edit tools, the timeline strip,
//! the selected clip's details) and toasts, plus the key bindings.
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const scene = rtm.scene;
const sys = rtm.sys;
const vk = gpu.vk;
const lui = @import("ui");
const icons = @import("icons");
const editor = @import("editor");
const App = @import("App.zig");
const Ui = lui.Ui;
const M = lui.Modifier;
const w = lui.widgets;

pub const State = struct {
    /// The strip is being dragged: where (fraction) — shown as the playhead while
    /// scrub landings (keyframes) catch up.
    drag: ?f32 = null,
};

// ── host (scene view) ─────────────────────────────────────────────────────

pub fn prepare(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    const k = @as(f32, @floatFromInt(vt.scale120)) / 120.0;
    const size = .{ @as(f32, @floatFromInt(vt.area.extent.width)) / k, @as(f32, @floatFromInt(vt.area.extent.height)) / k };
    a.ui.begin(size, k, sys.time.monotonicNs());
    content(&a.ui, a);
    a.ui.end();
    a.dev.heap.bind(cmd);
    a.ui.renderPictures(&a.vectors, &a.dev.ctx, &a.dev.heap, vt.rec, cmd);
}

pub fn render(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    a.ui.draw(&a.quads, &a.atlas);
    a.quads.draw(cmd, vt.rec, vt.area) catch |e| std.log.err("ui draw: {t}", .{e});
}

pub fn input(ctx: *anyopaque, e: scene.Event) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    switch (e) {
        .pointer_motion => |m| a.ui.feed(.{ .motion = .{ m.tx, m.ty } }),
        .pointer_leave => a.ui.feed(.leave),
        .pointer_button => |b| if (b.button == 272) a.ui.feed(.{ .button = .{ .pressed = b.pressed } }),
        .pointer_axis => |ax| if (ax.axis == 0) a.ui.feed(.{ .scroll = ax.value }),
        .key => |k| if (k.pressed) a.ui.feed(.{ .key = .{ .keysym = k.keysym, .codepoint = k.codepoint, .repeat = k.repeat } }),
        else => {},
    }
}

/// Per frame: the cursor; frames while animating or playing (the panel's times
/// move).
pub fn update(a: *App) void {
    const v = &a.overlay.views.items[0];
    v.cursor = switch (a.ui.cursor()) {
        .default => .default,
        .pointer => .pointer,
        .text => .text,
        .grab => .grab,
        .grabbing => .grabbing,
        .ew_resize => .ew_resize,
        .crosshair => .crosshair,
    };
    const now = sys.time.monotonicNs();
    if (a.ui.animating or !a.player().paused() or now < a.toast.until) a.rt.loop.wakeAt(now + 16 * std.time.ns_per_ms);
}

// ── composition ───────────────────────────────────────────────────────────

fn content(u: *Ui, a: *App) void {
    const root = u.column(M.init().fillMaxSize(), .{});
    defer root.end();
    for (u.keys()) |k| if (keymap(k.keysym, k.repeat)) |act| a.act(act);
    u.spacer(M.init().weighted(1)); // the preview shows through
    panel(u, a);
    toast(u, a);
}

pub const Time = struct {
    ns: i64,
    pub fn format(t: Time, wr: *std.Io.Writer) std.Io.Writer.Error!void {
        const ms: u64 = @intCast(@max(0, @divTrunc(t.ns, std.time.ns_per_ms)));
        try wr.print("{d}:{d:0>2}.{d:0>3}", .{ ms / 60000, (ms / 1000) % 60, ms % 1000 });
    }
};

fn panel(u: *Ui, a: *App) void {
    const s = &a.session;
    const pr = &s.project;
    const p = a.player();
    const bar = u.column(M.init().fillMaxWidth().height(App.panel_h).background(u.theme.colors.surface).padding(.xy(14, 10)), .{ .spacing = 8 });
    defer bar.end();
    const o: w.IconButtonOptions = .{ .size = 34, .icon_size = 18 };
    {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 4, .cross = .center });
        defer row.end();
        if (w.iconButton(u, icons.@"chevron-left", tip(o, "Frame back (,)")).clicked) a.act(.{ .frame_step = -1 });
        if (w.iconButton(u, if (p.paused() or p.finished()) icons.play else icons.pause, tip(o, "Play / pause (Space)")).clicked) a.act(.toggle_pause);
        if (w.iconButton(u, icons.@"chevron-right", tip(o, "Frame forward (.)")).clicked) a.act(.{ .frame_step = 1 });
        if (w.iconButton(u, if (a.loop) icons.repeat else icons.@"repeat-off", .{ .size = 34, .icon_size = 18, .tint = if (a.loop) u.theme.colors.primary else null, .tooltip = "Loop (Shift+L)" }).clicked) a.act(.toggle_loop);
        const head = if (a.ui_state.drag) |f| @as(i64, @intFromFloat(f * @as(f32, @floatFromInt(p.duration())))) else s.playhead();
        u.textf(M.init().margin(.xy(12, 0)), .{}, "{f}  /  {f}", .{ Time{ .ns = head }, Time{ .ns = pr.duration() } });
        u.spacer(M.init().weighted(1));
        if (w.iconButton(u, icons.scissors, tip(o, "Split at the playhead: the selected clip, else all under it (B)")).clicked) a.act(.{ .edit = .split });
        if (w.iconButton(u, icons.@"arrow-right-to-line", tip(o, "Selected clip starts here (I)")).clicked) a.act(.{ .edit = .trim_in });
        if (w.iconButton(u, icons.@"arrow-left-to-line", tip(o, "Selected clip ends here (O)")).clicked) a.act(.{ .edit = .trim_out });
        if (w.iconButton(u, icons.trash, tip(o, "Remove the selected clip (Delete; Backspace: close the gap)")).clicked) a.act(.{ .edit = .{ .remove = .{} } });
        if (w.iconButton(u, icons.undo, tip(o, "Undo (Z)")).clicked) a.act(.{ .edit = .undo });
        if (w.iconButton(u, icons.redo, tip(o, "Redo (Y)")).clicked) a.act(.{ .edit = .redo });
        if (w.textButton(u, "Video track", .{ .icon = icons.plus, .tooltip = "Add a video track on top" }).clicked) a.act(.{ .edit = .{ .add_track = .video } });
        if (w.textButton(u, "Audio track", .{ .icon = icons.plus, .tooltip = "Add an audio track" }).clicked) a.act(.{ .edit = .{ .add_track = .audio } });
    }
    const r = editor.tracks.tracks(u, s, &a.view, M.init(), .{});
    if (r.select) |sel| a.act(.{ .edit = .{ .select = sel } });
    if (r.scrub) |t| {
        a.ui_state.drag = @as(f32, @floatFromInt(t)) / @as(f32, @floatFromInt(@max(1, p.duration())));
        a.act(.{ .edit = .{ .seek = .{ .t = t, .scrub = true } } });
    }
    if (r.land) |t| {
        a.ui_state.drag = null;
        a.act(.{ .edit = .{ .seek = .{ .t = t } } });
    }
    if (r.op) |op| a.act(.{ .edit = op });
    clipInfo(u, a);
}

/// The selected clip: its file, where it sits, what of the file it is.
fn clipInfo(u: *Ui, a: *App) void {
    const s = &a.session;
    const pr = &s.project;
    const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 18, .cross = .center });
    defer row.end();
    var n: usize = 0;
    for (pr.tracks.items) |t| n += t.clips.items.len;
    u.textf(.{}, .{ .color = u.theme.colors.on_surface_dim }, "{d} tracks · {d} clips", .{ pr.tracks.items.len, n });
    const id = s.selected orelse return;
    const c = pr.clip(id) orelse return;
    u.textf(.{}, .{}, "{s}", .{std.fs.path.basename(pr.sources.items[c.source].path)});
    u.textf(.{}, .{ .color = u.theme.colors.on_surface_dim }, "at {f}", .{Time{ .ns = c.at }});
    u.textf(.{}, .{ .color = u.theme.colors.on_surface_dim }, "source {f} – {f}", .{ Time{ .ns = c.in }, Time{ .ns = c.out } });
    u.textf(.{}, .{ .color = u.theme.colors.on_surface_dim }, "length {f}", .{Time{ .ns = c.len() }});
}

fn tip(o: w.IconButtonOptions, t: []const u8) w.IconButtonOptions {
    var x = o;
    x.tooltip = t;
    return x;
}

fn toast(u: *Ui, a: *App) void {
    const now = sys.time.monotonicNs();
    const shown = now < a.toast.until;
    const t = u.animate(if (shown) 1 else 0, 160);
    if (t < 0.01) return;
    const dock = u.box(M.init().fillMaxSize().padding(.{ .top = 18 }).floatingOver(), .{ .content_align = .{ .center, .start } });
    defer dock.end();
    const chip = u.row(M.init().background(u.theme.colors.surface).rounded(10).padding(.xy(14, 8)).shadow(8).alphaOf(t), .{ .spacing = 10, .cross = .center });
    defer chip.end();
    _ = u.icon(.{}, a.toast.icon, 18, u.theme.colors.primary);
    _ = u.text(.{}, a.toast.buf[0..a.toast.len], .{});
}

pub fn keymap(keysym: u32, repeat: bool) ?App.Action {
    return switch (keysym) {
        ' ', 'k' => if (repeat) null else .toggle_pause,
        ',' => .{ .frame_step = -1 },
        '.' => .{ .frame_step = 1 },
        0xff51 => .{ .seek_by_s = -1 }, // Left
        0xff53 => .{ .seek_by_s = 1 }, // Right
        'j' => .{ .seek_by_s = -5 },
        'l' => .{ .seek_by_s = 5 },
        0xff50 => .{ .seek_to = 0 }, // Home
        0xff57 => .{ .seek_to = 0.9999 }, // End
        'L' => if (repeat) null else .toggle_loop, // Shift+L
        'b' => if (repeat) null else .{ .edit = .split },
        'i' => if (repeat) null else .{ .edit = .trim_in },
        'o' => if (repeat) null else .{ .edit = .trim_out },
        0xffff => if (repeat) null else .{ .edit = .{ .remove = .{} } }, // Delete
        0xff08 => if (repeat) null else .{ .edit = .{ .remove = .{ .ripple = true } } }, // BackSpace: close the gap
        'z' => .{ .edit = .undo },
        'y' => .{ .edit = .redo },
        0xff1b => .{ .edit = .{ .select = null } }, // Esc
        'q' => .quit,
        else => null,
    };
}

test "keymap: edits don't repeat; frame steps do" {
    try std.testing.expectEqual(@as(?App.Action, null), keymap('b', true));
    try std.testing.expectEqual(App.Action{ .frame_step = 1 }, keymap('.', true).?);
    try std.testing.expectEqual(App.Action{ .edit = .undo }, keymap('z', false).?);
}
