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
    if (a.ui.animating or !a.player.paused() or now < a.toast.until) a.rt.loop.wakeAt(now + 16 * std.time.ns_per_ms);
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
    const t = &s.tl;
    const p = a.player;
    const bar = u.column(M.init().fillMaxWidth().height(App.panel_h).background(u.theme.colors.surface).padding(.xy(14, 10)), .{ .spacing = 8 });
    defer bar.end();
    const o: w.IconButtonOptions = .{ .size = 34, .icon_size = 18 };
    {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 4, .cross = .center });
        defer row.end();
        _ = u.icon(.{}, icons.film, 18, u.theme.colors.on_surface_dim);
        _ = u.text(M.init().margin(.{ .right = 12 }), std.fs.path.basename(p.path), .{});
        if (w.iconButton(u, icons.@"chevron-left", tip(o, "Frame back (,)")).clicked) a.act(.{ .frame_step = -1 });
        if (w.iconButton(u, if (p.paused() or p.finished()) icons.play else icons.pause, tip(o, "Play / pause (Space)")).clicked) a.act(.toggle_pause);
        if (w.iconButton(u, icons.@"chevron-right", tip(o, "Frame forward (.)")).clicked) a.act(.{ .frame_step = 1 });
        if (w.iconButton(u, if (a.loop) icons.repeat else icons.@"repeat-off", .{ .size = 34, .icon_size = 18, .tint = if (a.loop) u.theme.colors.primary else null, .tooltip = "Loop (Shift+L)" }).clicked) a.act(.toggle_loop);
        const head = if (a.ui_state.drag) |f| @as(i64, @intFromFloat(f * @as(f32, @floatFromInt(t.duration())))) else s.playhead();
        u.textf(M.init().margin(.xy(12, 0)), .{}, "{f}  /  {f}", .{ Time{ .ns = head }, Time{ .ns = t.duration() } });
        u.spacer(M.init().weighted(1));
        if (w.iconButton(u, icons.scissors, tip(o, "Split at this frame (B)")).clicked) a.act(.{ .edit = .split });
        if (w.iconButton(u, icons.@"arrow-right-to-line", tip(o, "Clip starts here (I)")).clicked) a.act(.{ .edit = .trim_in });
        if (w.iconButton(u, icons.@"arrow-left-to-line", tip(o, "Clip ends here (O)")).clicked) a.act(.{ .edit = .trim_out });
        if (w.iconButton(u, icons.@"chevron-left", tip(o, "Move clip earlier (−)")).clicked) a.act(.{ .edit = .{ .move = -1 } });
        if (w.iconButton(u, icons.@"chevron-right", tip(o, "Move clip later (=)")).clicked) a.act(.{ .edit = .{ .move = 1 } });
        if (w.iconButton(u, icons.trash, tip(o, "Remove clip (Delete)")).clicked) a.act(.{ .edit = .remove });
        if (w.iconButton(u, icons.undo, tip(o, "Undo (Z)")).clicked) a.act(.{ .edit = .undo });
        if (w.iconButton(u, icons.redo, tip(o, "Redo (Y)")).clicked) a.act(.{ .edit = .redo });
        if (s.job) |j| {
            _ = u.icon(.{}, icons.hourglass, 18, u.theme.colors.primary);
            w.meter(u, M.init().size(90, 6), j.progress(), u.theme.colors.primary, .{ 1, 1, 1, 0.15 });
            u.animating = true;
        } else if (w.textButton(u, "Export", .{ .icon = icons.@"file-video", .tooltip = "Export the cut (X)" }).clicked) a.act(.{ .edit = .export_cut });
    }
    const r = editor.strip.strip(u, s, M.init(), .{ .height = 96, .drag = a.ui_state.drag });
    if (r.began_on) |c| a.act(.{ .edit = .{ .select = c } });
    if (r.dragging) |d| {
        a.ui_state.drag = d.frac;
        a.act(.{ .edit = .{ .seek = .{ .t = d.t, .scrub = true } } });
    }
    if (r.released_at) |at| {
        a.ui_state.drag = null;
        a.act(.{ .edit = .{ .seek = .{ .t = at } } });
    }
    clipInfo(u, a);
}

/// The selected (else current) clip: where it sits and what of the source it is.
fn clipInfo(u: *Ui, a: *App) void {
    const s = &a.session;
    const t = &s.tl;
    const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 18, .cross = .center });
    defer row.end();
    u.textf(.{}, .{ .color = u.theme.colors.on_surface_dim }, "{d} clip{s}", .{ t.clips.items.len, if (t.clips.items.len == 1) "" else "s" });
    const i = s.selected orelse s.clipAtPlayhead() orelse return;
    const c = t.clips.items[i];
    u.textf(.{}, .{}, "{s} clip {d}", .{ if (s.selected != null) "Selected:" else "Current:", i + 1 });
    u.textf(.{}, .{ .color = u.theme.colors.on_surface_dim }, "at {f}", .{Time{ .ns = t.clipStart(i) }});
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
        0xffff, 0xff08 => if (repeat) null else .{ .edit = .remove }, // Delete, BackSpace
        '-' => .{ .edit = .{ .move = -1 } },
        '=' => .{ .edit = .{ .move = 1 } },
        'z' => .{ .edit = .undo },
        'y' => .{ .edit = .redo },
        'x' => if (repeat) null else .{ .edit = .export_cut },
        'q' => .quit,
        else => null,
    };
}

test "keymap: edits don't repeat; frame steps do" {
    try std.testing.expectEqual(@as(?App.Action, null), keymap('b', true));
    try std.testing.expectEqual(App.Action{ .frame_step = 1 }, keymap('.', true).?);
    try std.testing.expectEqual(App.Action{ .edit = .undo }, keymap('z', false).?);
}
