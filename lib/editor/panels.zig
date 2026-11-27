//! The editor workspace's panels, described with lib/ui from its state every
//! frame — media bin, source and program monitors, inspector, timeline — and
//! its key bindings.
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const scene = rtm.scene;
const sys = rtm.sys;
const vk = gpu.vk;
const lui = @import("ui");
const icons = @import("icons");
const editor = @import("root.zig");
const App = @import("Workspace.zig");
const Ui = lui.Ui;
const M = lui.Modifier;
const w = lui.widgets;

/// The monitors' control bars' height (their pictures' cells sit above it).
pub const monitor_bar_h: f32 = 44;

/// One range per property, shared by its on-picture handle and its slider.
pub const ranges = struct {
    pub const scale: [2]f32 = .{ 0.05, 4 };
    pub const zoom: [2]f32 = .{ 0.25, 4 };
};

pub const State = struct {
    /// The strip is being dragged: where (fraction) — shown as the playhead while
    /// scrub landings (keyframes) catch up.
    drag: ?f32 = null,
};

// ── composition ───────────────────────────────────────────────────────────

/// Each frame before the panels: the keys, to the focused panel's bindings first.
pub fn frame(ctx: *anyopaque, u: *Ui) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    // A modal question (a dialog, unsaved changes, a menu) takes the keys.
    if (!a.modal()) for (u.keys()) |k| if ((if (a.shell.focus == .source) sourceKeymap(k) else null) orelse keymap(k)) |act| a.act(act);
}

pub fn panelLabel(p: App.Panel) []const u8 {
    return switch (p) {
        .media => "Media",
        .source => "Source",
        .preview => "Program",
        .inspector => "Inspector",
        .timeline => "Timeline",
    };
}

pub fn content(ctx: *anyopaque, u: *Ui, p: App.Panel) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    switch (p) {
        .media => bin(u, a),
        .source => sourceMonitor(u, a),
        .preview => preview(u, a),
        .inspector => inspector(u, a),
        .timeline => panel(u, a),
    }
}

// ── media bin ─────────────────────────────────────────────────────────────

fn bin(u: *Ui, a: *App) void {
    const s = &a.session;
    const pr = &s.project;
    const col = u.column(M.init().fillMaxSize().background(u.theme.colors.surface).padding(.xy(8, 8)), .{ .spacing = 4 });
    defer col.end();
    if (w.textButton(u, "Import", .{ .icon = icons.plus, .tooltip = "Add video and audio files (Ctrl+I) — or drop them here" }).clicked) a.act(.import);
    if (pr.sources.items.len == 0) {
        const msg = u.box(M.init().fillMaxSize(), .{ .content_align = .{ .center, .center } });
        defer msg.end();
        _ = u.text(.{}, "Drop media files here", .{ .color = u.theme.colors.on_surface_dim });
        return;
    }
    const list = u.scrollColumn(M.init().fillMaxWidth().weighted(1), .{ .spacing = 2 });
    defer list.end();
    for (pr.sources.items, 0..) |src, i| {
        if (src.drawn() or src.removed) continue; // titles and shapes live on the timeline
        u.key(i + 1);
        const on = if (a.bin_selected) |b| b == i else false;
        const item = u.row(M.init().fillMaxWidth().padding(.xy(6, 6)).rounded(8).background(if (on) u.theme.colors.selection else .{ 0, 0, 0, 0 }).clickable(), .{ .spacing = 10, .cross = .center });
        // The thumbnail at the file's middle, its length as a badge.
        const Thumb = struct {
            tex: ?u32,
            fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
                const t: *const @This() = @ptrCast(@alignCast(ctx));
                p.rect(r, .{ 1, 1, 1, 0.06 }, 5);
                if (t.tex) |x| p.image(r, x, .{ 0, 0, 1, 1 }, 5);
            }
        };
        const th = u.frameAllocator().create(Thumb) catch break;
        th.* = .{ .tex = if (s.thumbs.items[i]) |t| if (t.nearest(@divTrunc(src.duration, 2))) |pic| pic.sampled.slot() else null else null };
        {
            const tb = u.box(M.init().size(88, 50), .{ .content_align = .{ .end, .end } });
            defer tb.end();
            _ = u.canvas(M.init().fillMaxSize().floatingOver(), .{ .ctx = th, .draw = Thumb.draw });
            if (!src.has_video) {
                const ic = u.box(M.init().fillMaxSize().floatingOver(), .{ .content_align = .{ .center, .center } });
                _ = u.icon(.{}, icons.music, 20, u.theme.colors.on_surface_dim);
                ic.end();
            }
            const badge = u.box(M.init().margin(.all(3)).padding(.xy(4, 1)).rounded(4).background(.{ 0, 0, 0, 0.7 }), .{});
            u.textf(.{}, .{ .face = .label }, "{f}", .{Clock{ .ns = src.duration }});
            badge.end();
        }
        {
            const info = u.column(M.init().weighted(1), .{ .spacing = 3 });
            defer info.end();
            _ = u.text(.{}, std.fs.path.basename(src.path), .{});
            const kinds = u.row(.{}, .{ .spacing = 6, .cross = .center });
            defer kinds.end();
            if (src.has_video) {
                _ = u.icon(.{}, icons.video, 14, u.theme.colors.on_surface_dim);
                const sz = s.sizes.items[i];
                u.textf(.{}, .{ .face = .label, .color = u.theme.colors.on_surface_dim }, "{d}×{d}", .{ sz[0], sz[1] });
            }
            if (src.has_audio) _ = u.icon(.{}, icons.@"audio-lines", 14, u.theme.colors.on_surface_dim);
        }
        if (w.iconButton(u, icons.plus, .{ .size = 28, .icon_size = 16, .tooltip = "Place at the playhead (double-click)" }).clicked) a.act(.{ .edit = .{ .place = .{ .source = @intCast(i), .at = s.playhead() } } });
        if (w.iconButton(u, icons.trash, .{ .size = 28, .icon_size = 15, .tooltip = "Remove from the project, with its clips (Ctrl+Z undoes)" }).clicked) {
            if (on) a.act(.{ .bin_select = null });
            a.act(.{ .edit = .{ .remove_source = @intCast(i) } });
        }
        if (w.contextMenu(u, item.interaction, item.interaction.id, &.{
            .{ .label = "Place at the playhead", .icon = icons.plus },
            .{ .label = "Show in the source monitor", .icon = icons.eye },
            .{ .separator = true },
            .{ .label = "Remove from the project", .icon = icons.trash },
        })) |k| switch (k) {
            0 => a.act(.{ .edit = .{ .place = .{ .source = @intCast(i), .at = s.playhead() } } }),
            1 => {
                a.act(.{ .bin_select = @intCast(i) });
                a.act(.{ .source_open = @intCast(i) });
            },
            3 => {
                if (on) a.act(.{ .bin_select = null });
                a.act(.{ .edit = .{ .remove_source = @intCast(i) } });
            },
            else => {},
        };
        if (item.interaction.clicked) {
            a.act(.{ .bin_select = @intCast(i) });
            a.act(.{ .source_open = @intCast(i) }); // shown in the source monitor
        }
        if (item.interaction.double_clicked) a.act(.{ .edit = .{ .place = .{ .source = @intCast(i), .at = s.playhead() } } });
        item.end();
    }
}

/// A timecode: m:ss.mmm.
pub const Time = struct {
    ns: i64,
    pub fn format(t: Time, wr: *std.Io.Writer) std.Io.Writer.Error!void {
        const ms: u64 = @intCast(@max(0, @divTrunc(t.ns, std.time.ns_per_ms)));
        try wr.print("{d}:{d:0>2}.{d:0>3}", .{ ms / 60000, (ms / 1000) % 60, ms % 1000 });
    }
};

/// A short clock: m:ss.
const Clock = struct {
    ns: i64,
    pub fn format(c: Clock, wr: *std.Io.Writer) std.Io.Writer.Error!void {
        const sec: u64 = @intCast(@max(0, @divTrunc(c.ns + std.time.ns_per_s / 2, std.time.ns_per_s)));
        try wr.print("{d}:{d:0>2}", .{ sec / 60, sec % 60 });
    }
};

/// A thin vertical divider between toolbar groups.
fn sep(u: *Ui) void {
    u.spacer(M.init().size(1, 22).margin(.xy(6, 0)).background(u.theme.colors.divider));
}

// ── program monitor: handles over the picture, transport below ───────────────────────────────────────────────────────

/// The selected video clip's outline over the preview, as composited: drag
/// inside to move it, a corner to scale it, the knob above it to rotate it. Shown
/// live (the compositor redraws each vsync); one edit when the drag ends.
fn preview(u: *Ui, a: *App) void {
    const col = u.column(M.init().fillMaxSize(), .{});
    defer col.end();
    pictureArea(u, a);
    programBar(u, a);
}

/// The program monitor's transport: steps, play, the playhead's timecode, loop.
fn programBar(u: *Ui, a: *App) void {
    const s = &a.session;
    const p = a.player();
    const bar = u.row(M.init().fillMaxWidth().height(monitor_bar_h).background(u.theme.colors.surface).padding(.xy(8, 4)), .{ .spacing = 2, .cross = .center });
    defer bar.end();
    const o: w.IconButtonOptions = .{ .size = 30, .icon_size = 16 };
    if (w.iconButton(u, icons.@"chevron-left", tip(o, "Frame back (← or ,)")).clicked) a.act(.{ .frame_step = -1 });
    if (w.iconButton(u, if (p.paused() or p.finished()) icons.play else icons.pause, tip(o, "Play / pause (Space)")).clicked) a.act(.toggle_pause);
    if (w.iconButton(u, icons.@"chevron-right", tip(o, "Frame forward (→ or .)")).clicked) a.act(.{ .frame_step = 1 });
    u.spacer(M.init().weighted(1));
    // The playhead as the player publishes it (a scrub's target while it lands).
    const head = p.status().playhead;
    if (a.timecode_edit) |*te| {
        // Typing a time: Enter goes there; Esc (or clicking away) leaves it.
        if (!te.focused) u.focusNextInput();
        const r = w.textField(u, M.init().width(170), &te.buf, "1:23.5");
        if (r.interaction.focused) te.focused = true;
        if (r.interaction.escaped or (te.focused and !r.interaction.focused and !r.submitted)) {
            a.act(.timecode_end);
        } else if (r.submitted) {
            if (editor.timecode.parse(te.buf.text(), s.project.settings.fps, head)) |t| {
                a.act(.{ .edit = .{ .seek = .{ .t = std.math.clamp(t, 0, @max(0, s.project.duration() - 1)) } } });
                a.act(.timecode_end);
            } else a.toastf(icons.@"circle-alert", "Not a time: try 1:23.5, 83.2 or 0:01:23:12", .{});
        }
    } else {
        const tc = u.box(M.init().clickable().padding(.xy(6, 0)).rounded(6), .{});
        u.textf(.{}, .{ .face = .title }, "{f}", .{Time{ .ns = head }});
        tc.end();
        if (tc.interaction.clicked) a.act(.timecode_begin);
    }
    u.textf(M.init().margin(.{ .left = 8 }), .{ .color = u.theme.colors.on_surface_dim }, "/ {f}", .{Time{ .ns = s.project.duration() }});
    u.spacer(M.init().weighted(1));
    if (w.iconButton(u, icons.video, .{ .size = 30, .icon_size = 16, .tint = if (s.camera_view) u.theme.colors.primary else null, .tooltip = if (s.camera_view) "Camera mode: the whole scene, the camera's frame on it — drag it to aim (Shift+C)" else "Camera mode: aim the camera on the scene (Shift+C)" }).clicked) a.act(.toggle_camera_view);
    if (w.iconButton(u, icons.maximize, tip(o, "Fit the frame (Shift+F) · Ctrl+wheel zooms; wheel, Shift+wheel or middle-drag pans")).clicked) a.act(.fit_view);
    if (w.iconButton(u, if (a.loop) icons.repeat else icons.@"repeat-off", .{ .size = 30, .icon_size = 16, .tint = if (a.loop) u.theme.colors.primary else null, .tooltip = "Loop (Shift+L)" }).clicked) a.act(.toggle_loop);
}

/// The picture: the selected clip's handles, presses that select and drag.
fn pictureArea(u: *Ui, a: *App) void {
    const s = &a.session;
    // Hoverable: the UI keeps an interactive element's rect (the handles are
    // placed relative to it).
    // Clipped: the handles of a clip bigger than the monitor stay in it.
    const area = u.box(M.init().fillMaxWidth().weighted(1).hoverable().clipped(), .{});
    defer area.end();
    // A press on the picture (not on the selected clip's handles): select the
    // topmost visible video clip there, as composited at the playhead — and
    // start moving it in the same press (no click first).
    const area_ptr: [2]f32 = .{ area.interaction.rect.x + area.interaction.pointer[0], area.interaction.rect.y + area.interaction.pointer[1] };
    // A drag on the picture ends with the button (wherever the pointer is, and
    // whatever was selected, removed or left meanwhile: Workspace ends it).
    if ((a.handle != null or a.camera_drag != null) and !u.down) a.act(.drag_end);
    // The infinite canvas: the wheel zooms toward the pointer; dragging where no
    // clip is pans the view.
    // The wheel anywhere over the picture (the selected clip's handles too: they
    // sit on it) zooms; the middle button drags the view. The left button is for
    // the content. Not under a dialog (the pointer is over the dialog then).
    const over = !a.modal() and if (u.hover) |hv| u.contains(area.interaction.id, hv) else false;
    // Ctrl+wheel zooms toward the pointer; the wheel pans (Shift: sideways).
    if (over and u.scroll != 0 and u.wheel_mods.ctrl) if (u.pointer) |ptr| a.player().zoomAt(ptr, if (u.scroll < 0) 1.2 else 1.0 / 1.2);
    if (over and !u.wheel_mods.ctrl and (u.scroll != 0 or u.scroll_x != 0)) a.player().pan(.{ -u.scroll_x * 4, -u.scroll * 4 });
    const panning = u.remember(?[2]f32, null);
    // A pan starts with a middle press over the picture and follows the pointer
    // until the button goes up (wherever the pointer goes meanwhile).
    const was_down = u.remember(bool, false);
    defer was_down.* = u.middle;
    if (!u.middle) {
        panning.* = null;
    } else if (u.pointer) |ptr| {
        if (panning.*) |last| {
            a.player().pan(.{ ptr[0] - last[0], ptr[1] - last[1] });
            panning.* = ptr;
        } else if (over and !was_down.*) panning.* = ptr; // pressed here, just now
    }
    // Its menu.
    if (w.contextMenu(u, area.interaction, area.interaction.id, &.{
        .{ .label = if (s.camera_view) "Leave camera mode" else "Camera mode", .icon = icons.video, .hint = "Shift+C" },
        .{ .label = "Fit the frame", .icon = icons.maximize, .hint = "Shift+F" },
        .{ .separator = true },
        .{ .label = "Title", .icon = icons.type, .hint = "T" },
        .{ .label = "Rectangle", .icon = icons.square, .hint = "R" },
        .{ .label = "Ellipse", .icon = icons.circle },
        .{ .label = "Arrow", .icon = icons.@"move-right" },
    })) |k| switch (k) {
        0 => a.act(.toggle_camera_view),
        1 => a.act(.fit_view),
        3 => a.act(.{ .edit = .{ .add_text = "Title" } }),
        4 => a.act(.{ .edit = .{ .add_shape = .rect } }),
        5 => a.act(.{ .edit = .{ .add_shape = .ellipse } }),
        6 => a.act(.{ .edit = .{ .add_shape = .arrow } }),
        else => {},
    };
    // Camera mode: the camera's frame is what's edited here (clips: through
    // the timeline and inspector).
    if (s.camera_view) return cameraHandles(u, a, area);
    if (area.interaction.began) if (a.player().placement()) |place| {
        const hit = clipUnder(s, place, area_ptr);
        if (u.mods.shift) {
            if (hit) |h| a.act(.{ .edit = .{ .toggle_select = h } });
        } else {
            a.act(.{ .edit = .{ .select = hit } });
            if (hit) |h| if (s.project.clip(h)) |hc| {
                a.act(.{ .handle_begin = .{ .clip = h, .mode = .move, .start_xf = s.shownTransform(hc), .start_ptr = area_ptr, .area = .{ 0, 0, 0, 0 }, .from_area = true } });
            };
        }
    };
    const id = s.selected orelse return;
    const c = s.project.clip(id) orelse return;
    if (s.project.tracks.items[s.project.find(id).?.track].kind != .video) return;
    const pl = a.player().placement() orelse return;
    const origin = area.interaction.rect; // this area's place last frame
    if (origin.w < 1) return;
    const xf = s.shownTransform(c);
    // Clip canvas pixels → window: the compositor's own maps (clip, camera,
    // monitor placement), so handles and hit tests sit exactly on the picture.
    const shape0 = s.project.sources.items[c.source].shape;
    const box0 = s.shownBox(c);
    const to_win = s.windowFromScene(pl).mul(s.clipMatrix(xf));
    var pts: [4][2]f32 = undefined;
    for ([_][2]f32{ .{ box0[0], box0[1] }, .{ box0[0] + box0[2], box0[1] }, .{ box0[0] + box0[2], box0[1] + box0[3] }, .{ box0[0], box0[1] + box0[3] } }, &pts) |q, *o| o.* = to_win.apply(q);
    // A shape's sides (top, right, bottom, left middles): stretch one way.
    var sides: [4][2]f32 = undefined;
    for (0..4) |i| sides[i] = .{ (pts[i][0] + pts[(i + 1) % 4][0]) / 2, (pts[i][1] + pts[(i + 1) % 4][1]) / 2 };
    const centre: [2]f32 = .{ (pts[0][0] + pts[2][0]) / 2, (pts[0][1] + pts[2][1]) / 2 };
    // The rotate knob: 28 px out from the top edge's middle, along the clip's up.
    const top_mid: [2]f32 = .{ (pts[0][0] + pts[1][0]) / 2, (pts[0][1] + pts[1][1]) / 2 };
    const up = norm(.{ top_mid[0] - centre[0], top_mid[1] - centre[1] });
    const knob: [2]f32 = .{ top_mid[0] + up[0] * 28, top_mid[1] + up[1] * 28 };
    // The grab area: the clip's bounding box and the knob, fixed while dragging.
    var bb: [4]f32 = .{ knob[0] - 12, knob[1] - 12, knob[0] + 12, knob[1] + 12 };
    for (pts) |q| bb = .{ @min(bb[0], q[0] - 10), @min(bb[1], q[1] - 10), @max(bb[2], q[0] + 10), @max(bb[3], q[1] + 10) };
    const grab: [4]f32 = if (a.handle) |h| (if (h.from_area) .{ bb[0], bb[1], bb[2] - bb[0], bb[3] - bb[1] } else h.area) else .{ bb[0], bb[1], bb[2] - bb[0], bb[3] - bb[1] };
    const hb = u.box(M.init().floatingOver().offsetBy(grab[0] - origin.x, grab[1] - origin.y).size(@max(8, grab[2]), @max(8, grab[3])).hoverable().withCursor(.grab), .{});
    const it = hb.interaction;
    // The drag is tracked by whichever element it began on: the handles, or the
    // picture (a press on an unselected clip).
    const via_area = if (a.handle) |h| h.from_area else false;
    const pressed = if (via_area) area.interaction.pressed else it.pressed;
    const released = if (via_area) area.interaction.released else it.released;
    // In window coordinates: the pointer is relative to the element's rect as hit
    // (clipped by the panel when the clip reaches past its edge), not to `grab`.
    const ptr: [2]f32 = if (via_area) area_ptr else .{ it.rect.x + it.pointer[0], it.rect.y + it.pointer[1] };
    if (it.began and !via_area) {
        const near = struct {
            fn f(p: [2]f32, q: [2]f32, r: f32) bool {
                return @abs(p[0] - q[0]) < r and @abs(p[1] - q[1]) < r;
            }
        }.f;
        // Corners as (−1|1, −1|1), sides as one axis, in the clip's own frame.
        const corner_e = [4][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
        const side_e = [4][2]f32{ .{ 0, -1 }, .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 } };
        var edge: [2]f32 = .{ 0, 0 };
        var mode: ?@TypeOf(a.handle.?.mode) = null;
        if (near(ptr, knob, 14)) mode = .rotate;
        if (mode == null) for (pts, 0..) |q, i| if (near(ptr, q, 14)) {
            mode = if (shape0 != null) .corner else .scale;
            edge = corner_e[i];
            break;
        };
        if (mode == null and shape0 != null) for (sides, 0..) |q, i| if (near(ptr, q, 12)) {
            mode = .side;
            edge = side_e[i];
            break;
        };
        // Moving: only from inside the picture as rotated (hit test in its own
        // frame, not the bounding box).
        if (mode == null) {
            const l = to_win.invert().apply(ptr);
            if (l[0] >= box0[0] and l[0] <= box0[0] + box0[2] and l[1] >= box0[1] and l[1] <= box0[1] + box0[3]) mode = .move;
        }
        if (mode) |m| a.act(.{ .handle_begin = .{ .clip = id, .mode = m, .start_xf = xf, .start_ptr = ptr, .area = grab, .edge = edge } }) else {
            // Not on this clip (only in its bounding box): whatever is under
            // the pointer is picked, as a press on the picture would.
            const hit = clipUnder(s, pl, ptr);
            if (u.mods.shift) {
                if (hit) |h| a.act(.{ .edit = .{ .toggle_select = h } });
            } else {
                a.act(.{ .edit = .{ .select = hit } });
                if (hit) |h| if (s.project.clip(h)) |hc| {
                    a.act(.{ .handle_begin = .{ .clip = h, .mode = .move, .start_xf = s.shownTransform(hc), .start_ptr = ptr, .area = grab } });
                };
            }
        }
    }
    // A press only moves things once the pointer has travelled a few pixels (a
    // click selects, and changes nothing).
    if (a.handle) |h| if (pressed and h.clip == id and (s.live.xf != null or dist(ptr, h.start_ptr) > 3)) {
        var n = h.start_xf;
        switch (h.mode) {
            .move => {
                // The pointer's travel in the scene (back through the monitor
                // and the camera: the compositor's map, inverted).
                const back = s.windowFromScene(pl).invert();
                const a0 = back.apply(h.start_ptr);
                const a1 = back.apply(ptr);
                n.x = h.start_xf.x + (a1[0] - a0[0]) / @as(f32, @floatFromInt(s.canvas[0]));
                n.y = h.start_xf.y + (a1[1] - a0[1]) / @as(f32, @floatFromInt(s.canvas[1]));
            },
            .scale => {
                const d0 = @max(1, dist(h.start_ptr, centre));
                n.scale = std.math.clamp(h.start_xf.scale * dist(ptr, centre) / d0, ranges.scale[0], ranges.scale[1]);
            },
            .rotate => {
                const a0 = std.math.atan2(h.start_ptr[1] - centre[1], h.start_ptr[0] - centre[0]);
                const a1 = std.math.atan2(ptr[1] - centre[1], ptr[0] - centre[0]);
                var deg = h.start_xf.rotation + (a1 - a0) * 180 / std.math.pi;
                // Snap to 15° steps within 2°.
                const snapped = @round(deg / 15) * 15;
                if (@abs(deg - snapped) < 2) deg = snapped;
                n.rotation = deg;
            },
            .side, .corner => {
                // The pointer's travel in the shape's own frame (unrotated,
                // unscaled canvas pixels): the dragged edges follow it, the
                // opposite ones stay put.
                // In the shape's own frame (unrotated, unstretched canvas
                // pixels: its box is the canvas there) the dragged edges follow
                // the pointer and the opposite ones stay put: a stretch — its
                // size, animatable, keyed like position — and the centre moved
                // by half the growth.
                const inv = s.windowFromScene(pl).mul(s.clipMatrix(h.start_xf)).invert();
                const p0 = inv.apply(h.start_ptr);
                const p1 = inv.apply(ptr);
                const cs: [2]f32 = .{ @floatFromInt(s.canvas[0]), @floatFromInt(s.canvas[1]) };
                const w0 = cs[0];
                const h0 = cs[1];
                // New size over old along each dragged axis (opposite edge fixed).
                var fx = if (h.edge[0] == 0) 1 else @max(0.02, (w0 + h.edge[0] * (p1[0] - p0[0])) / w0);
                var fy = if (h.edge[1] == 0) 1 else @max(0.02, (h0 + h.edge[1] * (p1[1] - p0[1])) / h0);
                // Shift on a corner: keep the proportions.
                if (h.mode == .corner and u.mods.shift) {
                    const f = @max(fx, fy);
                    fx = f;
                    fy = f;
                }
                // The centre moves half the growth, toward the dragged side.
                const shift: [2]f32 = .{ h.edge[0] * w0 * (fx - 1) / 2, h.edge[1] * h0 * (fy - 1) / 2 };
                n.stretch_x = h.start_xf.stretch_x * fx;
                n.stretch_y = h.start_xf.stretch_y * fy;
                // The new centre: the start's, plus the shift in the start frame.
                const lm = s.clipMatrix(h.start_xf);
                const c0 = lm.apply(.{ cs[0] / 2, cs[1] / 2 });
                const c1 = lm.apply(.{ cs[0] / 2 + shift[0], cs[1] / 2 + shift[1] });
                n.x = h.start_xf.x + (c1[0] - c0[0]) / cs[0];
                n.y = h.start_xf.y + (c1[1] - c0[1]) / cs[1];
            },
        }
        s.preview(id, n);
    };
    _ = released; // (the drag ends with the button: see the top)
    // Double-click a title: edit its words right there.
    if ((it.double_clicked or area.interaction.double_clicked) and a.title_edit == null and s.project.sources.items[c.source].text != null) a.act(.{ .title = .{ .begin = id } });
    hb.end();
    // A title being typed: in place — the title itself shows the words as
    // they're typed; a caret on it; Enter (or a click elsewhere) keeps them,
    // Escape puts them back (Workspace.TitleEdit).
    var caret: ?[2][2]f32 = null;
    if (a.title_edit) |*te| if (te.clip == id) {
        var lo: [2]f32 = pts[0];
        var hi = lo;
        for (pts) |q| {
            lo = .{ @min(lo[0], q[0]), @min(lo[1], q[1]) };
            hi = .{ @max(hi[0], q[0]), @max(hi[1], q[1]) };
        }
        if (!te.focused) u.focusNextInput();
        // Its focus ring is an outline around the words (they stay visible).
        const box = u.box(M.init().floatingOver().offsetBy(lo[0] - origin.x, lo[1] - origin.y).size(@max(8, hi[0] - lo[0]), @max(8, hi[1] - lo[1])).textInput().withCursor(.text), .{});
        const focused = box.interaction.focused;
        var changed = false;
        var submitted = false;
        if (focused) for (u.textKeys()) |tk| {
            if (tk.keysym == 0xff0d) submitted = true else if (te.buf.key(tk)) changed = true;
        };
        box.end();
        if (focused) te.focused = true;
        if (changed) a.act(.{ .title = .typed });
        if (box.interaction.escaped) {
            a.act(.{ .title = .cancel });
        } else if (submitted or (te.focused and !focused)) {
            a.act(.{ .title = .commit });
        } else if (s.project.sources.items[c.source].text) |st| {
            // The caret where the cursor is in the words as laid out, blinking.
            u.animating = true;
            if (@mod(@divTrunc(u.now, 530 * std.time.ns_per_ms), 2) == 0) if (s.vectors.caret(te.buf.text(), te.buf.cursor, st, s.canvas)) |cr| {
                const m = s.windowFromScene(pl).mul(s.clipMatrix(xf));
                caret = .{ m.apply(cr[0]), m.apply(cr[1]) };
            } else |_| {};
        }
    };
    const Outline = struct {
        pts: [4][2]f32,
        knob: [2]f32,
        top_mid: [2]f32,
        sides: ?[4][2]f32,
        caret: ?[2][2]f32,
        accent: [4]f32,
        fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
            _ = r;
            const o: *const @This() = @ptrCast(@alignCast(ctx));
            const col: [4]f32 = .{ 1, 1, 1, 0.95 };
            for (0..4) |i| {
                const q0 = o.pts[i];
                const q1 = o.pts[(i + 1) % 4];
                p.line(q0[0], q0[1], q1[0], q1[1], 2, col);
            }
            p.line(o.top_mid[0], o.top_mid[1], o.knob[0], o.knob[1], 2, col);
            for (o.pts) |q| p.rect(.{ .x = q[0] - 6, .y = q[1] - 6, .w = 12, .h = 12 }, col, 3);
            p.rect(.{ .x = o.knob[0] - 7, .y = o.knob[1] - 7, .w = 14, .h = 14 }, col, 7);
            if (o.sides) |sd| for (sd) |q| p.rect(.{ .x = q[0] - 5, .y = q[1] - 5, .w = 10, .h = 10 }, col, 2);
            if (o.caret) |cr| p.line(cr[0][0], cr[0][1], cr[1][0], cr[1][1], 2, o.accent);
        }
    };
    const ol = u.frameAllocator().create(Outline) catch return;
    ol.* = .{ .pts = pts, .knob = knob, .top_mid = top_mid, .sides = if (shape0 != null) sides else null, .caret = caret, .accent = u.theme.colors.primary };
    _ = u.canvas(M.init().fillMaxSize().floatingOver(), .{ .ctx = ol, .draw = Outline.draw });
}

/// Camera mode: the camera's frame on the scene, with handles — drag inside to
/// look elsewhere, a corner to zoom, the knob to roll. Live while dragging, one
/// edit at the end (a key at the playhead when the camera has keys).
fn cameraHandles(u: *Ui, a: *App, area: Ui.Scope) void {
    const s = &a.session;
    const pl = a.player().placement() orelse return;
    const origin = area.interaction.rect;
    if (origin.w < 1) return;
    const cs: [2]f32 = .{ @floatFromInt(s.canvas[0]), @floatFromInt(s.canvas[1]) };
    const k = pl[2] / cs[0]; // screen px per canvas px
    // The scene → the window (no camera in camera mode: the monitor's placement).
    const to_win = s.windowFromScene(pl);
    var pts = s.cameraFrame();
    for (&pts) |*q| q.* = to_win.apply(q.*);
    const centre: [2]f32 = .{ (pts[0][0] + pts[2][0]) / 2, (pts[0][1] + pts[2][1]) / 2 };
    const top_mid: [2]f32 = .{ (pts[0][0] + pts[1][0]) / 2, (pts[0][1] + pts[1][1]) / 2 };
    const up = norm(.{ top_mid[0] - centre[0], top_mid[1] - centre[1] });
    const knob: [2]f32 = .{ top_mid[0] + up[0] * 28, top_mid[1] + up[1] * 28 };
    const ptr: [2]f32 = .{ origin.x + area.interaction.pointer[0], origin.y + area.interaction.pointer[1] };
    if (area.interaction.began) {
        const near = struct {
            fn f(p: [2]f32, q: [2]f32, r: f32) bool {
                return @abs(p[0] - q[0]) < r and @abs(p[1] - q[1]) < r;
            }
        }.f;
        const mode: @TypeOf(a.camera_drag.?.mode) = if (near(ptr, knob, 14)) .roll else for (pts) |q| {
            if (near(ptr, q, 14)) break .zoom;
        } else .move;
        a.act(.{ .camera_drag_begin = .{ .mode = mode, .start = s.cameraXf(s.playhead()), .start_ptr = ptr } });
    }
    if (a.camera_drag) |d| if (area.interaction.pressed and (s.live.camera != null or dist(ptr, d.start_ptr) > 3)) {
        var n = d.start;
        switch (d.mode) {
            // The frame follows the pointer across the scene.
            .move => {
                n.x = d.start.x + (ptr[0] - d.start_ptr[0]) / k / cs[0];
                n.y = d.start.y + (ptr[1] - d.start_ptr[1]) / k / cs[1];
            },
            // A bigger frame shows more: zoom is the inverse of its size.
            .zoom => {
                const d0 = @max(1, dist(d.start_ptr, centre));
                n.scale = std.math.clamp(d.start.scale * d0 / @max(1, dist(ptr, centre)), ranges.zoom[0], ranges.zoom[1]);
            },
            .roll => {
                const a0 = std.math.atan2(d.start_ptr[1] - centre[1], d.start_ptr[0] - centre[0]);
                const a1 = std.math.atan2(ptr[1] - centre[1], ptr[0] - centre[0]);
                var deg = d.start.rotation + (a1 - a0) * 180 / std.math.pi;
                const snapped = @round(deg / 15) * 15;
                if (@abs(deg - snapped) < 2) deg = snapped;
                n.rotation = deg;
            },
        }
        s.previewCamera(n);
    };
    const Frame = struct {
        pts: [4][2]f32,
        knob: [2]f32,
        top_mid: [2]f32,
        col: [4]f32,
        fn draw(ctx: *const anyopaque, p: Ui.Painter, _: Ui.Rect) void {
            const o: *const @This() = @ptrCast(@alignCast(ctx));
            const col = o.col;
            for (0..4) |i| {
                const q0 = o.pts[i];
                const q1 = o.pts[(i + 1) % 4];
                p.line(q0[0], q0[1], q1[0], q1[1], 2.5, col);
            }
            // Thirds: where a framing usually puts things.
            for ([_]f32{ 1.0 / 3.0, 2.0 / 3.0 }) |f| {
                const a0 = lerp(o.pts[0], o.pts[1], f);
                const b0 = lerp(o.pts[3], o.pts[2], f);
                p.line(a0[0], a0[1], b0[0], b0[1], 1, .{ 1, 1, 1, 0.3 });
                const a1 = lerp(o.pts[0], o.pts[3], f);
                const b1 = lerp(o.pts[1], o.pts[2], f);
                p.line(a1[0], a1[1], b1[0], b1[1], 1, .{ 1, 1, 1, 0.3 });
            }
            p.line(o.top_mid[0], o.top_mid[1], o.knob[0], o.knob[1], 2, col);
            for (o.pts) |q| p.rect(.{ .x = q[0] - 6, .y = q[1] - 6, .w = 12, .h = 12 }, col, 3);
            p.rect(.{ .x = o.knob[0] - 7, .y = o.knob[1] - 7, .w = 14, .h = 14 }, col, 7);
        }
        fn lerp(a_: [2]f32, b: [2]f32, f: f32) [2]f32 {
            return .{ a_[0] + (b[0] - a_[0]) * f, a_[1] + (b[1] - a_[1]) * f };
        }
    };
    const fr = u.frameAllocator().create(Frame) catch return;
    fr.* = .{ .pts = pts, .knob = knob, .top_mid = top_mid, .col = u.theme.colors.primary };
    _ = u.canvas(M.init().fillMaxSize().floatingOver(), .{ .ctx = fr, .draw = Frame.draw });
    // Its name on it.
    const lb = u.box(M.init().floatingOver().offsetBy(pts[0][0] - origin.x + 6, pts[0][1] - origin.y + 6).padding(.xy(6, 2)).rounded(4).background(u.theme.colors.primary), .{});
    _ = u.text(.{}, "Camera", .{ .face = .label, .color = u.theme.colors.on_primary });
    lb.end();
}

/// The topmost video clip whose composited picture contains window point `at`
/// (on a shown track, at the playhead).
fn clipUnder(s: *editor.ProjectSession, place: [4]f32, at: [2]f32) ?u64 {
    const pr = &s.project;
    const head = s.playhead();
    const win = s.windowFromScene(place);
    var i = pr.tracks.items.len;
    while (i > 0) {
        i -= 1;
        const tr = &pr.tracks.items[i];
        if (tr.kind != .video or tr.muted) continue;
        const ci = tr.clipAt(head) orelse continue;
        const c = tr.clips.items[ci];
        // The pointer in the clip's own frame (back through every map), tested
        // against its unrotated box.
        const l = win.mul(s.clipMatrix(s.shownTransform(c))).invert().apply(at);
        const b = s.shownBox(c);
        if (l[0] >= b[0] and l[0] <= b[0] + b[2] and l[1] >= b[1] and l[1] <= b[1] + b[3]) return c.id;
    }
    return null;
}

fn dist(p: [2]f32, q: [2]f32) f32 {
    return @sqrt((p[0] - q[0]) * (p[0] - q[0]) + (p[1] - q[1]) * (p[1] - q[1]));
}

fn norm(v: [2]f32) [2]f32 {
    const l = @max(1e-3, @sqrt(v[0] * v[0] + v[1] * v[1]));
    return .{ v[0] / l, v[1] / l };
}

// ── inspector ─────────────────────────────────────────────────────────────

fn inspector(u: *Ui, a: *App) void {
    const s = &a.session;
    const pr = &s.project;
    const col = u.scrollColumn(M.init().fillMaxSize().background(u.theme.colors.surface).padding(.xy(10, 10)), .{ .spacing = 10 });
    defer col.end();
    markerCard(u, a);
    const id = s.selected orelse {
        {
            const msg = u.box(M.init().fillMaxWidth().height(48), .{ .content_align = .{ .center, .center } });
            defer msg.end();
            _ = u.text(.{}, "Select a clip to edit it", .{ .color = u.theme.colors.on_surface_dim });
        }
        cameraCard(u, a);
        return;
    };
    const c = pr.clip(id) orelse return;
    const ti = pr.find(id).?.track;
    const tr = &pr.tracks.items[ti];
    {
        const card = section(u, "Clip");
        defer card.end();
        _ = u.text(.{}, std.fs.path.basename(pr.sources.items[c.source].path), .{});
        field(u, "Start", "{f}", .{Time{ .ns = c.at }});
        field(u, "End", "{f}", .{Time{ .ns = c.end() }});
        field(u, "Length", "{f}", .{Time{ .ns = c.len() }});
        field(u, "From file", "{f} – {f}", .{ Time{ .ns = c.in }, Time{ .ns = c.out } });
        if (s.sel.items.len > 1) field(u, "Selected", "{d} clips", .{s.sel.items.len});
    }
    if (pr.sources.items[c.source].text != null) titleCard(u, a, id, c);
    if (pr.sources.items[c.source].shape) |sh| shapeCard(u, a, id, sh);
    if (tr.kind == .video) keysCard(u, a, id, c);
    switch (tr.kind) {
        .video => {
            const card = section(u, "Transform");
            const xf = s.shownTransform(c);
            var n = xf;
            var changed = false;
            var done = false;
            // A shape's Width / Height are its size (canvas fractions).
            const shape = pr.sources.items[c.source].shape != null;
            inline for (.{
                .{ "Position X", "x", -1.0, 1.0, "{d:.3}" },
                .{ "Position Y", "y", -1.0, 1.0, "{d:.3}" },
                .{ "Scale", "scale", ranges.scale[0], ranges.scale[1], "{d:.2}×" },
                .{ "Width", "stretch_x", 0.01, 4.0, "{d:.2}×" },
                .{ "Height", "stretch_y", 0.01, 4.0, "{d:.2}×" },
                .{ "Rotation", "rotation", -180.0, 180.0, "{d:.1}°" },
                .{ "Opacity", "opacity", 0.0, 1.0, "{d:.2}" },
            }, 0..) |f, i| {
                u.key(100 + i);
                const lo: f32 = f[2];
                const hi: f32 = f[3];
                const v = @field(xf, f[1]);
                animRow(u, a, id, c.keys, c.sourceAt(c.clampIn(s.playhead())), f[0], f[1], f[4], v);
                const sl = w.slider(u, M.init().fillMaxWidth(), (v - lo) / (hi - lo), .{ .thumb = 12 });
                if (sl.dragged) |fr| {
                    @field(n, f[1]) = lo + fr * (hi - lo);
                    changed = true;
                } else if (sl.interaction.released and s.live.xf == null) {
                    // A click on the track (pressed and let go at once).
                    @field(n, f[1]) = lo + sl.interaction.fraction[0] * (hi - lo);
                    a.act(.{ .edit = .{ .transform = .{ .clip = id, .xf = n } } });
                }
                if (sl.interaction.released) done = true;
            }
            if (changed) s.preview(id, n); // live: composited each vsync
            if (done) if (s.live.xf) |l| a.act(.{ .edit = .{ .transform = .{ .clip = l.clip, .xf = l.xf } } });
            if (w.textButton(u, "Reset", .{ .icon = icons.@"rotate-ccw", .tooltip = "Fitted, centred, upright, opaque" }).clicked) {
                var r = c.xf;
                r.x = 0;
                r.y = 0;
                r.scale = 1;
                if (!shape) {
                    r.stretch_x = 1;
                    r.stretch_y = 1;
                }
                r.rotation = 0;
                r.opacity = 1;
                a.act(.{ .edit = .{ .transform = .{ .clip = id, .xf = r } } });
            }
            card.end();
            sliders(u, a, id, c, "Effects", 200, &.{
                .{ .label = "Brightness", .field = "brightness", .lo = -2, .hi = 2, .fmt = "{d:.2} st" },
                .{ .label = "Contrast", .field = "contrast", .lo = 0, .hi = 2, .fmt = "{d:.2}" },
                .{ .label = "Saturation", .field = "saturation", .lo = 0, .hi = 2, .fmt = "{d:.2}" },
                .{ .label = "Temperature", .field = "temperature", .lo = -1, .hi = 1, .fmt = "{d:.2}" },
                .{ .label = "Blur", .field = "blur", .lo = 0, .hi = 0.05, .fmt = "{d:.3}" },
            }, true);
            focusCard(u, a, id, c);
            timing(u, a, id, c);
            return;
        },
        .audio => {
            timing(u, a, id, c);
            const card = section(u, "Track");
            defer card.end();
            // The value under the thumb while dragged; applied on release (the
            // mix changes then: one edit).
            const gain_now = u.remember(?f32, null);
            field(u, "Gain", "{d:.2}×", .{gain_now.* orelse tr.gain});
            const sl = w.slider(u, M.init().fillMaxWidth(), (gain_now.* orelse tr.gain) / 2, .{ .thumb = 12 });
            if (sl.dragged) |fr| gain_now.* = fr * 2;
            if (sl.interaction.released) {
                a.act(.{ .edit = .{ .gain = .{ .track = ti, .gain = gain_now.* orelse (sl.interaction.fraction[0] * 2) } } });
                gain_now.* = null;
            }
        },
    }
}

const Slider = struct { label: []const u8, field: []const u8, lo: f32, hi: f32, fmt: []const u8 };

/// A card of transform sliders: shown live while dragged, one edit on release;
/// `reset` adds a button setting them back to their defaults.
/// A property's row: its stopwatch (animate it, or not), its name, its key at
/// the playhead (a diamond: filled when there is one; click to add / remove),
/// its value. `clip` null: the camera. Properties that can't be animated
/// (fades, dissolve): just the name and value.
fn animRow(u: *Ui, a: *App, clip: ?u64, keys: @import("timeline").Project.Keys, key_t: i64, label: []const u8, comptime name: []const u8, comptime fmt: []const u8, v: f32) void {
    const P = @import("timeline").Project;
    const animatable = comptime for (P.animated) |x| {
        if (std.mem.eql(u8, x, name)) break true;
    } else false;
    if (!animatable) return field(u, label, fmt, .{v});
    const fi = comptime P.fieldIndex(name);
    const on = keys.animates(fi);
    const here = keys.fieldKey(fi, key_t, editor.ProjectSession.key_tol) != null;
    const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 4, .cross = .center });
    defer row.end();
    const acc = u.theme.colors.primary;
    if (w.iconButton(u, icons.timer, .{ .size = 22, .icon_size = 14, .tint = if (on) acc else u.theme.colors.on_surface_dim, .tooltip = if (on) "Animated: click to stop (it keeps its value here)" else "Animate this (a key here with its value)" }).clicked)
        a.act(.{ .edit = .{ .toggle_anim = .{ .clip = clip, .field = @intCast(fi) } } });
    _ = u.text(M.init().weighted(1), label, .{ .face = .label, .color = u.theme.colors.on_surface_dim });
    if (on) if (w.iconButton(u, if (here) icons.diamond else icons.@"diamond-plus", .{ .size = 22, .icon_size = 14, .tint = if (here) acc else u.theme.colors.on_surface_dim, .tooltip = if (here) "A key here: click to remove it" else "Add a key here" }).clicked)
        a.act(.{ .edit = .{ .key_field = .{ .clip = clip, .field = @intCast(fi) } } });
    u.textf(.{}, .{ .face = .label }, fmt, .{v});
}

/// A shape clip's look: fill, stroke, corners (its size is the Transform card's
/// Width / Height). Live while a slider is dragged; applied when it's let go
/// (or a colour picked).
fn shapeCard(u: *Ui, a: *App, id: u64, sh: @import("timeline").Project.ShapeStyle) void {
    const card = section(u, "Shape");
    defer card.end();
    // As shown (live while a slider is dragged); `sh` is as saved.
    var n = a.session.shownStyle(id, sh);
    var apply = false;
    var dragging = false;
    const closed = sh.kind == .rect or sh.kind == .ellipse;
    const Row = struct { label: []const u8, ptr: *f32, lo: f32, hi: f32, fmt: []const u8 };
    var rows: [2]Row = undefined;
    var nr: usize = 0;
    rows[nr] = .{ .label = if (closed) "Outline" else "Thickness", .ptr = &n.stroke_w, .lo = 0, .hi = 0.05, .fmt = "{d:.3}" };
    nr += 1;
    if (sh.kind == .rect) {
        rows[nr] = .{ .label = "Corners", .ptr = &n.radius, .lo = 0, .hi = 0.5, .fmt = "{d:.2}" };
        nr += 1;
    }
    for (rows[0..nr], 0..) |r, i| {
        u.key(700 + i);
        field(u, r.label, "{d:.3}", .{r.ptr.*});
        const sl = w.slider(u, M.init().fillMaxWidth(), (r.ptr.* - r.lo) / (r.hi - r.lo), .{ .thumb = 12 });
        // Live while dragged (drawn as it goes); one edit on release.
        if (sl.dragged) |fr| {
            r.ptr.* = r.lo + fr * (r.hi - r.lo);
            dragging = true;
        } else if (sl.interaction.released and a.session.live.style == null) r.ptr.* = r.lo + sl.interaction.fraction[0] * (r.hi - r.lo);
        if (sl.interaction.released) apply = true;
    }
    // Colours: the fill (closed shapes) and the outline / line.
    const palette = [_][4]f32{ .{ 1, 1, 1, 1 }, .{ 0.05, 0.05, 0.06, 1 }, .{ 0.98, 0.56, 0.12, 1 }, .{ 0.40, 0.75, 1, 1 }, .{ 0.45, 0.85, 0.45, 1 }, .{ 0.95, 0.40, 0.55, 1 }, .{ 0.95, 0.85, 0.30, 1 }, .{ 0, 0, 0, 0 } };
    inline for (.{ "fill", "stroke" }, 0..) |which, wi| {
        const show = !(std.mem.eql(u8, which, "fill") and !closed);
        if (show) {
            _ = u.text(.{}, if (wi == 0) "Fill" else if (closed) "Outline colour" else "Colour", .{ .face = .label, .color = u.theme.colors.on_surface_dim });
            const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 5, .cross = .center });
            for (palette, 0..) |col, ci| {
                u.key(800 + wi * 16 + ci);
                const cur = @field(sh, which);
                const sw = u.box(M.init().size(22, 22).rounded(11).clickable().background(if (col[3] == 0) .{ 1, 1, 1, 0.08 } else col), .{ .content_align = .{ .center, .center } });
                if (col[3] == 0) _ = u.icon(.{}, icons.slash, 13, u.theme.colors.on_surface_dim); // none
                if (std.meta.eql(cur, col)) _ = u.icon(.{}, icons.check, 13, if (col[0] + col[1] + col[2] > 1.5) .{ 0.05, 0.05, 0.05, 1 } else .{ 1, 1, 1, 1 });
                sw.end();
                if (sw.interaction.clicked) {
                    @field(n, which) = col;
                    if (comptime std.mem.eql(u8, which, "stroke")) if (n.stroke_w == 0 and col[3] > 0) {
                        n.stroke_w = 0.006;
                    };
                    apply = true;
                }
            }
            row.end();
        }
    }
    if (dragging) a.session.previewStyle(id, n);
    if (apply) {
        if (!std.meta.eql(n, sh)) a.act(.{ .edit = .{ .set_shape = .{ .clip = id, .style = n } } }) else a.session.previewStyle(null, n);
    }
}

/// The marker the playhead is on: its name, its colour, removing it.
fn markerCard(u: *Ui, a: *App) void {
    const s = &a.session;
    const st = u.remember(struct { focused: bool = false }, .{});
    const i = s.markerHere() orelse {
        a.marker_name.index = null;
        return;
    };
    const m = s.project.markers.items[i];
    const card = section(u, "Marker");
    defer card.end();
    const nm = &a.marker_name;
    // The field shows the marker's name whenever it isn't being typed in
    // (another marker, an undo, a rename from elsewhere: as it is now).
    if (nm.index != i or (!st.focused and !std.mem.eql(u8, nm.buf.text(), m.name()))) {
        nm.index = i;
        nm.buf.set(m.name());
        nm.buf.cursor = nm.buf.len;
    }
    const r = w.textField(u, M.init().fillMaxWidth(), &nm.buf, "Name");
    const typed = nm.buf.text();
    // Kept on Enter or when the field is left; Escape puts the name back.
    const left = st.focused and !r.interaction.focused and !r.interaction.escaped;
    st.focused = r.interaction.focused;
    if (r.interaction.escaped) {
        nm.buf.set(m.name());
        nm.buf.cursor = nm.buf.len;
    } else if ((r.submitted or left) and typed.len > 0 and !std.mem.eql(u8, typed, m.name()))
        a.act(.{ .edit = .{ .set_marker = .{ .index = i, .label = typed, .color = m.color } } });
    const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 6, .cross = .center });
    defer row.end();
    for (0..editor.ProjectSession.marker_colors) |ci| {
        const c: u8 = @intCast(ci);
        const sw = u.box(M.init().size(22, 22).rounded(11).clickable().background(editor.tracks.markerColor(c)), .{ .content_align = .{ .center, .center } });
        if (c == m.color) _ = u.icon(.{}, icons.check, 14, .{ 0.05, 0.05, 0.05, 1 });
        sw.end();
        if (sw.interaction.clicked) a.act(.{ .edit = .{ .set_marker = .{ .index = i, .label = m.name(), .color = c } } });
    }
    u.spacer(M.init().weighted(1));
    if (w.iconButton(u, icons.trash, .{ .size = 28, .icon_size = 15, .tooltip = "Remove this marker (M)" }).clicked) a.act(.{ .edit = .toggle_marker });
}

fn sliders(u: *Ui, a: *App, id: u64, c: @import("timeline").Project.Clip, title: []const u8, key0: usize, comptime list: []const Slider, comptime reset: bool) void {
    const s = &a.session;
    const card = section(u, title);
    defer card.end();
    const xf = s.shownTransform(c);
    var n = xf;
    var changed = false;
    var done = false;
    inline for (list, 0..) |f, i| {
        u.key(key0 + i);
        const v = @field(xf, f.field);
        animRow(u, a, id, c.keys, c.sourceAt(c.clampIn(s.playhead())), f.label, f.field, f.fmt, v);
        const sl = w.slider(u, M.init().fillMaxWidth(), (v - f.lo) / (f.hi - f.lo), .{ .thumb = 12 });
        if (sl.dragged) |fr| {
            @field(n, f.field) = f.lo + fr * (f.hi - f.lo);
            changed = true;
        } else if (sl.interaction.released and s.live.xf == null) {
            // A click on the track (pressed and let go at once).
            @field(n, f.field) = f.lo + sl.interaction.fraction[0] * (f.hi - f.lo);
            a.act(.{ .edit = .{ .transform = .{ .clip = id, .xf = n } } });
        }
        if (sl.interaction.released) done = true;
    }
    if (changed) s.preview(id, n);
    if (done) if (s.live.xf) |l| a.act(.{ .edit = .{ .transform = .{ .clip = l.clip, .xf = l.xf } } });
    if (reset) if (w.textButton(u, "Reset", .{ .icon = icons.@"rotate-ccw" }).clicked) {
        var r = c.xf;
        inline for (list) |f| @field(r, f.field) = @field(@import("timeline").Project.Transform{}, f.field);
        a.act(.{ .edit = .{ .transform = .{ .clip = id, .xf = r } } });
    };
}

/// The virtual camera over the whole picture: where it looks, zoom, roll; keyed
/// like a clip (with keys, changes set the key at the playhead).
fn cameraCard(u: *Ui, a: *App) void {
    const s = &a.session;
    const card = section(u, "Camera");
    defer card.end();
    const head = s.playhead();
    const xf = s.cameraXf(head);
    const Sl = struct { label: []const u8, field: []const u8, lo: f32, hi: f32, fmt: []const u8 };
    const list = [_]Sl{
        .{ .label = "Look X", .field = "x", .lo = -1, .hi = 1, .fmt = "{d:.3}" },
        .{ .label = "Look Y", .field = "y", .lo = -1, .hi = 1, .fmt = "{d:.3}" },
        .{ .label = "Zoom", .field = "scale", .lo = ranges.zoom[0], .hi = ranges.zoom[1], .fmt = "{d:.2}×" },
        .{ .label = "Roll", .field = "rotation", .lo = -180, .hi = 180, .fmt = "{d:.1}°" },
    };
    var n = xf;
    var changed = false;
    var done = false;
    inline for (list, 0..) |f, i| {
        u.key(600 + i);
        const v = @field(xf, f.field);
        animRow(u, a, null, s.project.camera.keys, head, f.label, f.field, f.fmt, v);
        const sl = w.slider(u, M.init().fillMaxWidth(), (v - f.lo) / (f.hi - f.lo), .{ .thumb = 12 });
        if (sl.dragged) |fr| {
            @field(n, f.field) = f.lo + fr * (f.hi - f.lo);
            changed = true;
        } else if (sl.interaction.released and s.live.camera == null) {
            @field(n, f.field) = f.lo + sl.interaction.fraction[0] * (f.hi - f.lo);
            a.act(.{ .edit = .{ .camera = n } });
        }
        if (sl.interaction.released) done = true;
    }
    if (changed) s.previewCamera(n);
    if (done) if (s.live.camera) |l| a.act(.{ .edit = .{ .camera = l } });
    const cam = s.project.camera;
    const here = cam.keys.find(head, editor.ProjectSession.key_tol) != null;
    field(u, "Keys", "{d}{s}", .{ cam.keys.n, if (here) " · one here" else "" });
    const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 4 });
    defer row.end();
    if (w.textButton(u, if (here) "Remove key" else "Add key", .{ .icon = if (here) icons.minus else icons.plus, .tooltip = "Camera keyframe at the playhead" }).clicked) a.act(.{ .edit = .toggle_camera_key });
    if (w.textButton(u, "Reset", .{ .icon = icons.@"rotate-ccw", .tooltip = "Looking at the whole frame" }).clicked) a.act(.{ .edit = .{ .camera = .{} } });
}

/// Keyframes: one at the playhead (add / remove), the previous / next, and how
/// the key here (or the one before) goes on — spline, linear, hold. With any,
/// changing the picture sets the key at the playhead.
fn keysCard(u: *Ui, a: *App, id: u64, c: @import("timeline").Project.Clip) void {
    const P = @import("timeline").Project;
    const s = &a.session;
    const card = section(u, "Keyframes");
    defer card.end();
    const here = s.keyHere(c);
    field(u, "Keys", "{d}{s}", .{ c.keys.n, if (here != null) " · one here" else "" });
    if (c.keys.n > 0) _ = u.text(.{}, "Changes set the key at the playhead", .{ .face = .label, .color = u.theme.colors.on_surface_dim });
    {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 4, .cross = .center });
        defer row.end();
        const o: w.IconButtonOptions = .{ .size = 30, .icon_size = 16 };
        if (w.iconButton(u, icons.@"chevron-left", tip(o, "Previous keyframe ([)")).clicked) a.act(.{ .edit = .{ .jump_key = -1 } });
        if (w.textButton(u, if (here != null) "Remove key" else "Add key", .{ .icon = if (here != null) icons.minus else icons.plus, .tooltip = "Keyframe at the playhead (Shift+K)" }).clicked) a.act(.{ .edit = .{ .toggle_key = id } });
        if (w.iconButton(u, icons.@"chevron-right", tip(o, "Next keyframe (])")).clicked) a.act(.{ .edit = .{ .jump_key = 1 } });
    }
    // The key whose segment the playhead is in (or on).
    const st = c.in + (s.playhead() - c.at);
    var seg: ?usize = null;
    for (c.keys.slice(), 0..) |k, i| if (k.t <= st + editor.ProjectSession.key_tol) {
        seg = i;
    };
    if (seg) |i| if (i + 1 < c.keys.n or here != null) {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 4 });
        defer row.end();
        inline for (.{ P.Ease.spline, P.Ease.linear, P.Ease.hold }, .{ "Spline", "Linear", "Hold" }) |e, label| {
            const on = c.keys.items[i].ease == e;
            const chip = w.chip(u, label, if (on) u.theme.colors.primary else u.theme.colors.selection, if (on) u.theme.colors.on_primary else u.theme.colors.on_surface, M.init().clickable());
            if (chip.clicked and !on) a.act(.{ .edit = .{ .key_ease = .{ .clip = id, .index = i, .ease = e } } });
        }
    };
}

/// A title's words (Enter applies them), size, colour and backing box.
fn titleCard(u: *Ui, a: *App, id: u64, c: @import("timeline").Project.Clip) void {
    const src = a.session.project.sources.items[c.source];
    const style = src.text.?;
    const card = section(u, "Title");
    defer card.end();
    // The field's text, reloaded when another clip (or another text) shows.
    const St = struct { buf: w.TextBuffer = .{}, for_source: u32 = std.math.maxInt(u32) };
    const st = u.remember(St, .{});
    if (st.for_source != c.source) {
        st.buf.set(src.path);
        st.buf.cursor = st.buf.len;
        st.for_source = c.source;
    }
    const r = w.textField(u, M.init().fillMaxWidth(), &st.buf, "Words");
    if (r.submitted and st.buf.len > 0 and !std.mem.eql(u8, st.buf.text(), src.path))
        a.act(.{ .edit = .{ .set_text = .{ .clip = id, .words = st.buf.text(), .style = style } } });
    _ = u.text(.{}, "Enter applies", .{ .face = .label, .color = u.theme.colors.on_surface_dim });
    // Its size: live while dragged (drawn as it goes, nothing saved), one edit
    // on release.
    const shown = a.session.shownTextStyle(c);
    field(u, "Size", "{d:.0}% of height", .{shown.size * 100});
    const sl = w.slider(u, M.init().fillMaxWidth(), (shown.size - 0.02) / 0.3, .{ .thumb = 12 });
    if (sl.dragged) |fr| {
        var n = style;
        n.size = 0.02 + fr * 0.3;
        a.session.previewTextStyle(id, n);
    }
    if (sl.interaction.released) {
        var n = style;
        n.size = if (a.session.live.text_style) |l| l.style.size else 0.02 + sl.interaction.fraction[0] * 0.3;
        a.session.previewTextStyle(null, n);
        a.act(.{ .edit = .{ .set_text = .{ .clip = id, .words = src.path, .style = n } } });
    }
    {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 6 });
        defer row.end();
        const swatches = [_][4]f32{ .{ 1, 1, 1, 1 }, .{ 0.05, 0.05, 0.05, 1 }, .{ 0.98, 0.8, 0.2, 1 }, .{ 0.95, 0.3, 0.25, 1 }, .{ 0.3, 0.7, 1, 1 } };
        for (swatches, 0..) |col, k| {
            u.key(k + 900);
            const on = std.meta.eql(col, style.color);
            const sw = u.box(M.init().size(24, 24).rounded(12).background(col).bordered(if (on) 2 else 1, if (on) u.theme.colors.primary else .{ 1, 1, 1, 0.3 }).clickable(), .{});
            sw.end();
            if (sw.interaction.clicked and !on) {
                var n = style;
                n.color = col;
                a.act(.{ .edit = .{ .set_text = .{ .clip = id, .words = src.path, .style = n } } });
            }
        }
    }
    if (w.checkbox(u, style.box > 0, "Dark box behind", icons.check)) |on| {
        var n = style;
        n.box = if (on) 0.75 else 0;
        a.act(.{ .edit = .{ .set_text = .{ .clip = id, .words = src.path, .style = n } } });
    }
}

/// A focus region: inside stays sharp, outside is blurred and darkened.
fn focusCard(u: *Ui, a: *App, id: u64, c: @import("timeline").Project.Clip) void {
    if (a.session.shownTransform(c).focus_w > 0) return sliders(u, a, id, c, "Focus region", 400, &.{
        .{ .label = "Centre X", .field = "focus_x", .lo = -0.5, .hi = 0.5, .fmt = "{d:.2}" },
        .{ .label = "Centre Y", .field = "focus_y", .lo = -0.5, .hi = 0.5, .fmt = "{d:.2}" },
        .{ .label = "Width", .field = "focus_w", .lo = 0.001, .hi = 1.5, .fmt = "{d:.2}" },
        .{ .label = "Height", .field = "focus_h", .lo = 0.001, .hi = 1.5, .fmt = "{d:.2}" },
        .{ .label = "Roundness", .field = "focus_round", .lo = 0, .hi = 1, .fmt = "{d:.2}" },
        .{ .label = "Soft edge", .field = "focus_feather", .lo = 0, .hi = 0.3, .fmt = "{d:.2}" },
        .{ .label = "Darken outside", .field = "focus_dim", .lo = 0, .hi = 1, .fmt = "{d:.2}" },
        .{ .label = "Blur outside", .field = "focus_blur", .lo = 0, .hi = 0.05, .fmt = "{d:.3}" },
    }, true);
    const card = section(u, "Focus region");
    defer card.end();
    _ = u.text(.{}, "Keep one area sharp and bright; blur and darken the rest", .{ .face = .label, .color = u.theme.colors.on_surface_dim });
    if (w.textButton(u, "Add focus region", .{ .icon = icons.plus }).clicked) {
        var n = c.xf;
        n.focus_w = 0.4;
        n.focus_h = 0.4;
        a.act(.{ .edit = .{ .transform = .{ .clip = id, .xf = n } } });
    }
}

/// Fades in / out and the dissolve into the next clip (they apply to linked
/// clips too, and change what plays: applied on release).
fn timing(u: *Ui, a: *App, id: u64, c: @import("timeline").Project.Clip) void {
    sliders(u, a, id, c, "Fades", 300, &.{
        .{ .label = "Fade in", .field = "fade_in", .lo = 0, .hi = 3, .fmt = "{d:.2} s" },
        .{ .label = "Fade out", .field = "fade_out", .lo = 0, .hi = 3, .fmt = "{d:.2} s" },
    }, false);
    const card = section(u, "Transition");
    defer card.end();
    _ = u.text(.{}, "Cross-dissolve into the next clip", .{ .face = .label, .color = u.theme.colors.on_surface_dim });
    const xf = a.session.shownTransform(c);
    field(u, "Length", "{d:.2} s", .{xf.dissolve});
    const sl = w.slider(u, M.init().fillMaxWidth(), xf.dissolve / 3, .{ .thumb = 12 });
    if (sl.dragged) |fr| {
        var n = xf;
        n.dissolve = fr * 3;
        a.session.preview(id, n);
    } else if (sl.interaction.released and a.session.live.xf == null) {
        var n = c.xf;
        n.dissolve = sl.interaction.fraction[0] * 3;
        a.act(.{ .edit = .{ .transform = .{ .clip = id, .xf = n } } });
    }
    if (sl.interaction.released) if (a.session.live.xf) |l| a.act(.{ .edit = .{ .transform = .{ .clip = l.clip, .xf = l.xf } } });
    {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 6 });
        defer row.end();
        if (w.textButton(u, "Dip to black", .{ .tooltip = "Fade out here and the next clip in (0.5 s each)" }).clicked) a.act(.{ .edit = .{ .dip_to_black = id } });
        if (w.textButton(u, "None", .{}).clicked) {
            var n = c.xf;
            n.dissolve = 0;
            a.act(.{ .edit = .{ .transform = .{ .clip = id, .xf = n } } });
        }
    }
}

/// An inspector card with a title; end() it.
fn section(u: *Ui, title: []const u8) Ui.Scope {
    const card = u.column(M.init().fillMaxWidth().background(u.theme.colors.raised).rounded(10).padding(.xy(12, 10)), .{ .spacing = 6 });
    _ = u.text(M.init().margin(.{ .bottom = 2 }), title, .{ .face = .label, .color = u.theme.colors.primary });
    return card;
}

/// A label on the left, its value on the right.
fn field(u: *Ui, label: []const u8, comptime f: []const u8, args: anytype) void {
    const r = u.row(M.init().fillMaxWidth(), .{ .cross = .center });
    defer r.end();
    _ = u.text(.{}, label, .{ .face = .label, .color = u.theme.colors.on_surface_dim });
    u.spacer(M.init().weighted(1));
    u.textf(.{}, .{ .face = .label }, f, args);
}

fn panel(u: *Ui, a: *App) void {
    const s = &a.session;
    const pr = &s.project;
    const p = a.player();
    const bar = u.column(M.init().fillMaxSize().background(u.theme.colors.surface).padding(.xy(10, 6)), .{ .spacing = 6 });
    defer bar.end();
    const o: w.IconButtonOptions = .{ .size = 32, .icon_size = 17 };
    {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 2, .cross = .center });
        defer row.end();
        if (w.iconButton(u, icons.@"file-plus", tip(o, "New project (Ctrl+N)")).clicked) a.act(.doc_new);
        if (w.iconButton(u, icons.@"folder-open", tip(o, "Open a project (Ctrl+O)")).clicked) a.act(.doc_open);
        if (w.iconButton(u, icons.save, .{ .size = 32, .icon_size = 17, .tint = if (a.doc.dirty()) u.theme.colors.primary else null, .tooltip = "Save the project (Ctrl+S; Ctrl+Shift+S: elsewhere)" }).clicked) a.act(.doc_save);
        if (w.iconButton(u, icons.settings, tip(o, "Project settings: canvas, frame rate")).clicked) a.act(.{ .show = .project_settings });
        sep(u);
        if (w.iconButton(u, icons.magnet, .{ .size = 32, .icon_size = 17, .tint = if (s.snap) u.theme.colors.primary else null, .tooltip = if (s.snap) "Snapping: on (S)" else "Snapping: off (S)" }).clicked) a.act(.{ .edit = .toggle_snap });
        sep(u);
        if (w.iconButton(u, icons.scissors, tip(o, "Split at the playhead: the selection, else all under it (B)")).clicked) a.act(.{ .edit = .split });
        if (w.iconButton(u, icons.@"arrow-right-to-line", tip(o, "Selected clip starts at the playhead (I)")).clicked) a.act(.{ .edit = .trim_in });
        if (w.iconButton(u, icons.@"arrow-left-to-line", tip(o, "Selected clip ends at the playhead (O)")).clicked) a.act(.{ .edit = .trim_out });
        sep(u);
        if (w.iconButton(u, icons.copy, tip(o, "Copy (Ctrl+C)")).clicked) a.act(.{ .edit = .copy });
        if (w.iconButton(u, icons.@"clipboard-copy", tip(o, "Cut (Ctrl+X)")).clicked) a.act(.{ .edit = .cut });
        if (w.iconButton(u, icons.@"clipboard-paste", tip(o, "Paste at the playhead (Ctrl+V)")).clicked) a.act(.{ .edit = .paste });
        if (w.iconButton(u, icons.@"copy-plus", tip(o, "Duplicate after itself (Ctrl+D)")).clicked) a.act(.{ .edit = .duplicate });
        if (w.iconButton(u, icons.trash, tip(o, "Delete the selection; what follows slides back (Delete; Shift+Delete leaves the gap)")).clicked) a.act(.{ .edit = .{ .remove = .{ .ripple = true } } });
        sep(u);
        if (w.iconButton(u, icons.undo, tip(o, "Undo (Ctrl+Z)")).clicked) a.act(.{ .edit = .undo });
        if (w.iconButton(u, icons.redo, tip(o, "Redo (Ctrl+Shift+Z)")).clicked) a.act(.{ .edit = .redo });
        u.spacer(M.init().weighted(1));
        var n: usize = 0;
        for (pr.tracks.items) |t| n += t.clips.items.len;
        u.textf(M.init().margin(.xy(10, 0)), .{ .face = .label, .color = u.theme.colors.on_surface_dim }, "{d} clips · {d} selected", .{ n, s.sel.items.len });
        if (w.textButton(u, "Video", .{ .icon = icons.plus, .tooltip = "Add a video track on top" }).clicked) a.act(.{ .edit = .{ .add_track = .video } });
        if (w.textButton(u, "Audio", .{ .icon = icons.plus, .tooltip = "Add an audio track" }).clicked) a.act(.{ .edit = .{ .add_track = .audio } });
        if (w.textButton(u, "Title", .{ .icon = icons.type, .tooltip = "Add a title at the playhead (T)" }).clicked) a.act(.{ .edit = .{ .add_text = "Title" } });
        // Shapes (vectors: sharp at any size), at the playhead.
        const so: w.IconButtonOptions = .{ .size = 30, .icon_size = 16 };
        if (w.iconButton(u, icons.square, tip(so, "Add a rectangle (R)")).clicked) a.act(.{ .edit = .{ .add_shape = .rect } });
        if (w.iconButton(u, icons.circle, tip(so, "Add an ellipse")).clicked) a.act(.{ .edit = .{ .add_shape = .ellipse } });
        if (w.iconButton(u, icons.minus, tip(so, "Add a line")).clicked) a.act(.{ .edit = .{ .add_shape = .line } });
        if (w.iconButton(u, icons.@"move-right", tip(so, "Add an arrow")).clicked) a.act(.{ .edit = .{ .add_shape = .arrow } });
        if (s.exportProgress()) |f| {
            u.textf(M.init().margin(.xy(8, 0)), .{ .face = .label, .color = u.theme.colors.primary }, "Exporting {d:.0}%", .{f * 100});
            u.animating = true; // keep the percentage moving
        } else if (w.textButton(u, "Export", .{ .icon = icons.@"file-video", .tooltip = "Export the project to a video file (Ctrl+E)" }).clicked) a.act(.{ .show = .export_project });
        if (w.textButton(u, "Camera", .{ .icon = icons.webcam, .tooltip = "Record from the camera (into the media bin)" }).clicked) a.act(.camera_open);
    }
    const topts: editor.tracks.Options = .{ .icons = .{ .video = icons.film, .audio = icons.@"audio-lines", .shown = icons.eye, .hidden = icons.@"eye-off", .sound = icons.@"volume-2", .muted = icons.@"volume-x", .delete = icons.trash, .split = icons.scissors, .cut = icons.@"clipboard-copy", .copy = icons.copy, .paste = icons.@"clipboard-paste", .duplicate = icons.@"copy-plus", .key = icons.diamond, .marker = icons.flag, .title = icons.type, .shape = icons.square } };
    // More tracks than fit: they scroll (the panel keeps its size — the ruler
    // and the toolbar never overlap).
    const lanes = u.scrollColumn(M.init().fillMaxWidth().weighted(1), .{});
    const r = editor.tracks.tracks(u, s, &a.view, M.init(), topts);
    lanes.end();
    editor.tracks.scrollbar(u, s, &a.view, topts.header_w);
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
}

fn tip(o: w.IconButtonOptions, t: []const u8) w.IconButtonOptions {
    var x = o;
    x.tooltip = t;
    return x;
}

// ── source monitor ────────────────────────────────────────────────────────

/// The camera open in the source monitor: its live picture, Record / Stop (the
/// take goes into the media bin), Close.
fn cameraMonitor(u: *Ui, a: *App, cam: *editor.CameraRecorder) void {
    u.animating = true; // live
    {
        const pic = u.box(M.init().fillMaxWidth().weighted(1).background(.{ 0, 0, 0, 1 }), .{ .content_align = .{ .center, .center } });
        defer pic.end();
        if (cam.preview()) |pv| {
            const Pv = struct {
                tex: u32,
                aspect: f32,
                fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
                    const v: *const @This() = @ptrCast(@alignCast(ctx));
                    const w_ = @min(r.w, r.h * v.aspect);
                    const h_ = w_ / v.aspect;
                    p.image(.{ .x = r.x + (r.w - w_) / 2, .y = r.y + (r.h - h_) / 2, .w = w_, .h = h_ }, v.tex, .{ 0, 0, 1, 1 }, 0);
                }
            };
            const v = u.frameAllocator().create(Pv) catch return;
            v.* = .{ .tex = pv.tex, .aspect = @as(f32, @floatFromInt(pv.size[0])) / @as(f32, @floatFromInt(@max(1, pv.size[1]))) };
            _ = u.canvas(M.init().fillMaxSize(), .{ .ctx = v, .draw = Pv.draw });
        } else _ = u.text(.{}, "Waiting for the camera…", .{ .color = u.theme.colors.on_surface_dim });
    }
    const bar = u.row(M.init().fillMaxWidth().height(monitor_bar_h).background(u.theme.colors.surface).padding(.xy(8, 4)), .{ .spacing = 8, .cross = .center });
    defer bar.end();
    const recording = cam.state() == .recording;
    if (recording) {
        if (w.textButton(u, "Stop", .{ .icon = icons.square, .tooltip = "Stop: the take goes into the media bin" }).clicked) a.act(.camera_stop);
        u.spacer(M.init().size(10, 10).circle().background(u.theme.colors.danger));
        const sec = cam.recorded();
        u.textf(.{}, .{ .face = .title }, "{d}:{d:0>2}", .{ @as(u64, @intFromFloat(sec)) / 60, @as(u64, @intFromFloat(sec)) % 60 });
    } else if (w.textButton(u, "Record", .{ .icon = icons.circle, .tooltip = "Record the camera and the microphone" }).clicked) a.act(.camera_record);
    u.spacer(M.init().weighted(1));
    if (cam.preview()) |pv| u.textf(.{}, .{ .face = .label, .color = u.theme.colors.on_surface_dim }, "{d}×{d}", .{ pv.size[0], pv.size[1] });
    if (w.textButton(u, "Close", .{ .icon = icons.x, .tooltip = "Close the camera" }).clicked) a.act(.camera_close);
}

/// The bin file chosen, playing in its own player above these controls: play,
/// step, a scrub bar with the marked span, mark in / out, insert / overwrite.
fn sourceMonitor(u: *Ui, a: *App) void {
    const col = u.column(M.init().fillMaxSize(), .{});
    defer col.end();
    if (a.camera) |cam| return cameraMonitor(u, a, cam);
    const src = a.source orelse {
        const msg = u.box(M.init().fillMaxSize(), .{ .content_align = .{ .center, .center } });
        defer msg.end();
        _ = u.text(.{}, "Click a file in Media to view it here", .{ .color = u.theme.colors.on_surface_dim });
        return;
    };
    // The picture shows through (its cell is above the controls); an audio-only
    // file's waveform is drawn there instead.
    {
        const pic = u.box(M.init().fillMaxWidth().weighted(1).hoverable(), .{});
        defer pic.end();
        const file = a.session.project.sources.items[src.file];
        if (!file.has_video and pic.interaction.rect.w > 1) {
            const r = pic.interaction.rect;
            const size: [2]u32 = .{ @intFromFloat(@ceil(r.w * u.scale)), @intFromFloat(@ceil(r.h * 0.6 * u.scale)) };
            // A clip id of its own for the waveform cache (no timeline clip has it).
            const wid: u64 = (@as(u64, 1) << 62) + src.file;
            if (a.session.wantWave(.{ .clip = wid, .source = src.file, .t0 = 0, .t1 = file.duration, .size = size })) |img| {
                const Wave = struct {
                    tex: u32,
                    uv: [2]f32,
                    fn draw(ctx: *const anyopaque, p: Ui.Painter, rr: Ui.Rect) void {
                        const wv: *const @This() = @ptrCast(@alignCast(ctx));
                        p.image(.{ .x = rr.x, .y = rr.y + rr.h * 0.2, .w = rr.w, .h = rr.h * 0.6 }, wv.tex, .{ 0, 0, wv.uv[0], wv.uv[1] }, 0);
                    }
                };
                const wv = u.frameAllocator().create(Wave) catch return;
                wv.* = .{ .tex = img.sampled.slot(), .uv = img.uv };
                _ = u.canvas(M.init().fillMaxSize(), .{ .ctx = wv, .draw = Wave.draw });
            }
        }
    }
    const bar = u.row(M.init().fillMaxWidth().height(monitor_bar_h).background(u.theme.colors.surface).padding(.xy(6, 4)), .{ .spacing = 2, .cross = .center });
    defer bar.end();
    const sp = src.player;
    const o: w.IconButtonOptions = .{ .size = 30, .icon_size = 16 };
    if (w.iconButton(u, icons.@"chevron-left", tip(o, "Frame back (←)")).clicked) a.act(.{ .source_step = -1 });
    if (w.iconButton(u, if (sp.paused() or sp.finished()) icons.play else icons.pause, tip(o, "Play / pause (Space)")).clicked) a.act(.source_toggle);
    if (w.iconButton(u, icons.@"chevron-right", tip(o, "Frame forward (→)")).clicked) a.act(.{ .source_step = 1 });
    // Scrub bar with the marked span drawn under it.
    const dur = @max(1, sp.duration());
    {
        const holder = u.box(M.init().weighted(1).height(28), .{});
        defer holder.end();
        const Marks = struct {
            in: ?f32,
            out: ?f32,
            col: [4]f32,
            fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
                const m: *const @This() = @ptrCast(@alignCast(ctx));
                const x0 = r.x + r.w * (m.in orelse 0);
                const x1 = r.x + r.w * (m.out orelse 1);
                if (m.in != null or m.out != null) p.rect(.{ .x = x0, .y = r.y + 2, .w = @max(2, x1 - x0), .h = r.h - 4 }, m.col, 4);
            }
        };
        const mk = u.frameAllocator().create(Marks) catch return;
        const pc = u.theme.colors.primary;
        mk.* = .{ .in = if (src.in) |x| @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(dur)) else null, .out = if (src.out) |x| @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(dur)) else null, .col = .{ pc[0], pc[1], pc[2], 0.3 } };
        _ = u.canvas(M.init().fillMaxSize().floatingOver(), .{ .ctx = mk, .draw = Marks.draw });
        const frac = @as(f32, @floatFromInt(sp.position())) / @as(f32, @floatFromInt(dur));
        const sl = w.slider(u, M.init().fillMaxWidth(), frac, .{ .thumb = 12 });
        if (sl.dragged) |f| a.act(.{ .source_seek = .{ .frac = f, .scrub = true } });
        if (sl.interaction.released) a.act(.{ .source_seek = .{ .frac = sl.interaction.fraction[0] } });
    }
    u.textf(M.init().margin(.xy(6, 0)), .{ .face = .label }, "{f}", .{Time{ .ns = sp.position() }});
    if (w.iconButton(u, icons.@"arrow-right-to-line", tip(o, "Mark in (I)")).clicked) a.act(.source_mark_in);
    if (w.iconButton(u, icons.@"arrow-left-to-line", tip(o, "Mark out (O)")).clicked) a.act(.source_mark_out);
    if (w.iconButton(u, icons.@"between-horizontal-start", tip(o, "Insert at the playhead: later clips move over (V)")).clicked) a.act(.source_insert);
    if (w.iconButton(u, icons.replace, tip(o, "Overwrite at the playhead (B)")).clicked) a.act(.source_overwrite);
}

/// Keys while the source monitor has focus (others fall through to keymap).
pub fn sourceKeymap(k: Ui.Key) ?App.Action {
    if (k.ctrl or k.alt) return null;
    return switch (k.keysym) {
        ' ', 'k' => if (k.repeat) null else .source_toggle,
        0xff51, ',' => .{ .source_step = -1 },
        0xff53, '.' => .{ .source_step = 1 },
        'i' => if (k.repeat) null else .source_mark_in,
        'o' => if (k.repeat) null else .source_mark_out,
        'v' => if (k.repeat) null else .source_insert,
        'b' => if (k.repeat) null else .source_overwrite,
        else => null,
    };
}

/// Keys: Space play · , . or ←/→ frame · Shift+←/→ 1 s · J/L 5 s · Home/End ·
/// B split · I/O trim · Delete remove (Shift: close the gap) · Ctrl+C/X/V copy,
/// cut, paste · Ctrl+D duplicate · Ctrl+A select all · Esc deselect · Alt+←/→
/// nudge a frame · Ctrl+Z / Ctrl+Shift+Z / Ctrl+Y undo, redo · Ctrl+= / Ctrl+− /
/// Ctrl+0 zoom · S snapping · Shift+L loop · Q quit.
pub fn keymap(k: Ui.Key) ?App.Action {
    const rep = k.repeat;
    if (k.ctrl) return switch (k.keysym) {
        'c', 'C' => if (rep) null else .{ .edit = .copy },
        'e', 'E' => if (rep) null else .{ .show = .export_project },
        's' => if (rep) null else .doc_save,
        'S' => if (rep) null else .doc_save_as, // Ctrl+Shift+S
        'o', 'O' => if (rep) null else .doc_open,
        'n', 'N' => if (rep) null else .doc_new,
        'i', 'I' => if (rep) null else .import,
        'x', 'X' => if (rep) null else .{ .edit = .cut },
        'v', 'V' => if (rep) null else .{ .edit = .paste },
        'd', 'D' => if (rep) null else .{ .edit = .duplicate },
        'a', 'A' => if (rep) null else .{ .edit = .select_all },
        'z' => .{ .edit = .undo },
        'Z' => .{ .edit = .redo }, // Ctrl+Shift+Z
        'M' => .{ .edit = .{ .jump_marker = -1 } }, // Ctrl+Shift+M: previous marker
        'y', 'Y' => .{ .edit = .redo },
        '=', '+' => .{ .zoom = 1.5 },
        '-', '_' => .{ .zoom = 1.0 / 1.5 },
        '0' => if (rep) null else .{ .zoom = 0 },
        else => null,
    };
    if (k.alt) return switch (k.keysym) {
        0xff51 => .{ .edit = .{ .nudge = -1 } }, // Left
        0xff53 => .{ .edit = .{ .nudge = 1 } }, // Right
        else => null,
    };
    return switch (k.keysym) {
        ' ', 'k' => if (rep) null else .toggle_pause,
        ',' => .{ .frame_step = -1 },
        '.' => .{ .frame_step = 1 },
        0xff51 => if (k.shift) .{ .seek_by_s = -1 } else .{ .frame_step = -1 }, // Left
        0xff53 => if (k.shift) .{ .seek_by_s = 1 } else .{ .frame_step = 1 }, // Right
        'j' => .{ .seek_by_s = -5 },
        'l' => .{ .seek_by_s = 5 },
        0xff50 => .{ .seek_to = 0 }, // Home
        0xff57 => .{ .seek_to = 0.9999 }, // End
        'L' => if (rep) null else .toggle_loop, // Shift+L
        'F' => if (rep) null else .fit_view, // Shift+F
        't' => if (rep) null else .{ .edit = .{ .add_text = "Title" } },
        'K' => if (rep) null else .{ .edit = .{ .toggle_key = null } }, // Shift+K
        'm' => if (rep) null else .{ .edit = .toggle_marker }, // a marker here (or off)
        'r' => if (rep) null else .{ .edit = .{ .add_shape = .rect } }, // a rectangle here
        'C' => if (rep) null else .toggle_camera_view, // Shift+C: camera mode
        'M' => .{ .edit = .{ .jump_marker = 1 } }, // Shift+M: next marker
        '[' => .{ .edit = .{ .jump_key = -1 } },
        ']' => .{ .edit = .{ .jump_key = 1 } },
        'b' => if (rep) null else .{ .edit = .split },
        'i' => if (rep) null else .{ .edit = .trim_in },
        'o' => if (rep) null else .{ .edit = .trim_out },
        's' => if (rep) null else .{ .edit = .toggle_snap },
        0xffff => if (rep) null else .{ .edit = .{ .remove = .{ .ripple = !k.shift } } }, // Delete: what follows slides back; Shift: leave the gap
        0xff08 => if (rep) null else .{ .edit = .{ .remove = .{ .ripple = true } } }, // BackSpace: close the gap
        0xff1b => .{ .edit = .{ .select = null } }, // Esc
        'q' => .quit,
        else => null,
    };
}

test "keymap: modifiers pick the editing commands" {
    const key = struct {
        fn f(sym: u32, m: struct { ctrl: bool = false, shift: bool = false, alt: bool = false, rep: bool = false }) Ui.Key {
            return .{ .keysym = sym, .codepoint = 0, .repeat = m.rep, .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt };
        }
    }.f;
    try std.testing.expectEqual(App.Action{ .edit = .copy }, keymap(key('c', .{ .ctrl = true })).?);
    try std.testing.expectEqual(App.Action{ .edit = .paste }, keymap(key('v', .{ .ctrl = true })).?);
    try std.testing.expectEqual(App.Action{ .edit = .redo }, keymap(key('Z', .{ .ctrl = true, .shift = true })).?);
    try std.testing.expectEqual(App.Action{ .edit = .{ .nudge = 1 } }, keymap(key(0xff53, .{ .alt = true })).?);
    try std.testing.expectEqual(App.Action{ .frame_step = 1 }, keymap(key(0xff53, .{})).?);
    try std.testing.expectEqual(App.Action{ .edit = .{ .remove = .{ .ripple = false } } }, keymap(key(0xffff, .{ .shift = true })).?);
    try std.testing.expectEqual(App.Action{ .edit = .{ .remove = .{ .ripple = true } } }, keymap(key(0xffff, .{})).?);
    try std.testing.expectEqual(@as(?App.Action, null), keymap(key('c', .{ .ctrl = true, .rep = true })));
}

/// Work a crash would have lost, found at start: restore it or let it go.
fn recoveryBanner(u: *Ui, a: *App) void {
    if (a.doc.recovered == null) return;
    const area = u.box(M.init().fillMaxSize().padding(.{ .top = 60 }).floatingOver(), .{ .content_align = .{ .center, .start } });
    defer area.end();
    const card = u.row(M.init().background(u.theme.colors.surface).rounded(10).padding(.xy(14, 8)).shadow(8), .{ .spacing = 10, .cross = .center });
    defer card.end();
    _ = u.icon(.{}, icons.@"life-buoy", 18, u.theme.colors.primary);
    _ = u.text(.{}, "Unsaved work from last time was recovered", .{});
    if (w.textButton(u, "Restore", .{ .icon = icons.@"rotate-ccw" }).clicked) a.act(.doc_restore);
    if (w.textButton(u, "Discard", .{ .icon = icons.x }).clicked) a.act(.doc_discard);
}

// ── dialogs ───────────────────────────────────────────────────────────────

/// Above the panels: the dialog shown, if any.
pub fn overlay(ctx: *anyopaque, u: *Ui) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    recoveryBanner(u, a);
    exportCard(u, a);
    if (a.doc.asking) |act| return unsavedDialog(u, a, act);
    switch (a.dialog) {
        .none => {},
        .export_project => exportDialog(u, a),
        .project_settings => settingsDialog(u, a),
    }
}

/// Unsaved changes, before a new project, another one, or quitting: save them,
/// drop them, or stay.
fn unsavedDialog(u: *Ui, a: *App, act: @import("runtime").store.Document.Action) void {
    const d = w.dialog(u, "Unsaved changes", 440);
    defer d.end();
    if (d.closed) return a.act(.{ .doc_answer = .cancel });
    _ = u.text(M.init().fillMaxWidth(), switch (act) {
        .new => "Save the changes to this project before starting a new one?",
        .open => "Save the changes to this project before opening another?",
        .quit => "Save the changes to this project before quitting?",
    }, .{ .wrap = true });
    const row = u.row(M.init().fillMaxWidth().margin(.{ .top = 12 }), .{ .spacing = 8 });
    defer row.end();
    if (w.textButton(u, "Don't save", .{}).clicked) a.act(.{ .doc_answer = .discard });
    u.spacer(M.init().weighted(1));
    if (w.textButton(u, "Cancel", .{}).clicked) a.act(.{ .doc_answer = .cancel });
    if (w.textButton(u, "Save", .{ .icon = icons.save }).clicked) a.act(.{ .doc_answer = .save });
}

const sizes = [_]struct { label: []const u8, size: ?[2]u32 }{
    .{ .label = "Project", .size = null },
    .{ .label = "2160p", .size = .{ 3840, 2160 } },
    .{ .label = "1080p", .size = .{ 1920, 1080 } },
    .{ .label = "720p", .size = .{ 1280, 720 } },
};
const qualities = [_]struct { label: []const u8, qp: ?u8 }{
    .{ .label = "High", .qp = 18 },
    .{ .label = "Good", .qp = 23 },
    .{ .label = "Small", .qp = 30 },
};

/// Export: smart (copy what's untouched) or a full render — then its format.
fn exportDialog(u: *Ui, a: *App) void {
    const st = &a.export_settings;
    const d = w.dialog(u, "Export", 460);
    defer d.end();
    if (d.closed) a.act(.{ .show = .none });
    {
        const r = w.formRow(u, "Mode");
        defer r.end();
        if (w.choice(u, &.{ "Smart", "Full render" }, @backingInt(st.mode))) |i| st.mode = @fromBackingInt(@intCast(i));
    }
    _ = u.text(.{}, if (st.mode == .smart)
        "Untouched footage is copied as is (lossless, fast); only edited stretches — effects, titles, transitions, layers — are re-encoded. MKV."
    else
        "Every frame rendered and encoded at the format below. MP4.", .{ .face = .label, .color = u.theme.colors.on_surface_dim, .wrap = true });
    if (st.mode == .full) {
        {
            const r = w.formRow(u, "Codec");
            defer r.end();
            if (w.choice(u, &.{ "H.264", "HEVC" }, @backingInt(st.codec))) |i| st.codec = @fromBackingInt(@intCast(i));
        }
        {
            const r = w.formRow(u, "Size");
            defer r.end();
            var cur: usize = 0;
            for (sizes, 0..) |x, i| if (std.meta.eql(x.size, st.size)) {
                cur = i;
            };
            var labels: [sizes.len][]const u8 = undefined;
            for (&labels, sizes) |*l, x| l.* = x.label;
            if (w.choice(u, &labels, cur)) |i| st.size = sizes[i].size;
        }
        {
            const r = w.formRow(u, "Quality");
            defer r.end();
            var cur: usize = 0;
            for (qualities, 0..) |x, i| if (x.qp == st.qp) {
                cur = i;
            };
            var labels: [qualities.len][]const u8 = undefined;
            for (&labels, qualities) |*l, x| l.* = x.label;
            if (w.choice(u, &labels, cur)) |i| st.qp = qualities[i].qp;
        }
    }
    field(u, "Frame rate", "{d} fps (project)", .{a.session.project.settings.fps});
    const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 8 });
    defer row.end();
    u.spacer(M.init().weighted(1));
    if (w.textButton(u, "Cancel", .{}).clicked) a.act(.{ .show = .none });
    if (w.textButton(u, "Export", .{ .icon = icons.@"file-video" }).clicked) {
        a.act(.{ .show = .none });
        a.act(.{ .edit = .{ .export_project = st.* } });
    }
}

const canvases = [_]struct { label: []const u8, size: [2]u32 }{
    .{ .label = "1920×1080", .size = .{ 1920, 1080 } },
    .{ .label = "3840×2160", .size = .{ 3840, 2160 } },
    .{ .label = "1280×720", .size = .{ 1280, 720 } },
    .{ .label = "1080×1920", .size = .{ 1080, 1920 } },
    .{ .label = "1080×1080", .size = .{ 1080, 1080 } },
};
const rates = [_]u32{ 24, 25, 30, 50, 60 };

/// The project's canvas and frame rate.
fn settingsDialog(u: *Ui, a: *App) void {
    const dr = &a.settings_draft;
    const d = w.dialog(u, "Project settings", 460);
    defer d.end();
    if (d.closed) a.act(.{ .show = .none });
    {
        const r = w.formRow(u, "Canvas");
        defer r.end();
        const col = u.column(M.init(), .{ .spacing = 4 });
        defer col.end();
        var cur: usize = canvases.len;
        for (canvases, 0..) |x, i| if (std.meta.eql(x.size, dr.canvas)) {
            cur = i;
        };
        var labels: [canvases.len][]const u8 = undefined;
        for (&labels, canvases) |*l, x| l.* = x.label;
        if (w.choice(u, labels[0..3], if (cur < 3) cur else 99)) |i| dr.canvas = canvases[i].size;
        u.key(50);
        if (w.choice(u, labels[3..], if (cur >= 3 and cur < canvases.len) cur - 3 else 99)) |i| dr.canvas = canvases[3 + i].size;
        if (cur == canvases.len) u.textf(.{}, .{ .face = .label, .color = u.theme.colors.on_surface_dim }, "now {d}×{d}", .{ dr.canvas[0], dr.canvas[1] });
    }
    {
        const r = w.formRow(u, "Frame rate");
        defer r.end();
        var cur: usize = 99;
        for (rates, 0..) |x, i| if (x == dr.fps) {
            cur = i;
        };
        if (w.choice(u, &.{ "24", "25", "30", "50", "60" }, cur)) |i| dr.fps = rates[i];
    }
    const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 8 });
    defer row.end();
    u.spacer(M.init().weighted(1));
    if (w.textButton(u, "Cancel", .{}).clicked) a.act(.{ .show = .none });
    if (w.textButton(u, "Apply", .{ .icon = icons.check }).clicked) {
        a.act(.{ .show = .none });
        a.act(.{ .edit = .{ .settings = dr.* } });
    }
}

/// While exporting: what it has done, as the export publishes it — its stage,
/// how far it got, and the stretches written so far (copied green, re-encoded
/// orange; a full render is all re-encoded) — and Cancel.
fn exportCard(u: *Ui, a: *App) void {
    const s = &a.session;
    const e = s.exporting orelse return;
    u.animating = true; // it moves
    const area = u.box(M.init().fillMaxSize().padding(.{ .right = 16, .bottom = 16 }).floatingOver(), .{ .content_align = .{ .end, .end } });
    defer area.end();
    const card = u.column(M.init().width(380).background(u.theme.colors.surface).rounded(12).shadow(12).padding(.all(14)), .{ .spacing = 8 });
    defer card.end();
    const stage = e.stage.load(.acquire);
    const frac = e.progress();
    const total = @max(1, e.job.duration);
    const t = e.done_ns.load(.acquire);
    const full = e.job.settings.mode == .full;
    const done = e.actualSoFar(u.frameAllocator());
    {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 8, .cross = .center });
        defer row.end();
        _ = u.icon(.{}, icons.@"file-video", 16, u.theme.colors.primary);
        u.textf(M.init().weighted(1), .{ .face = .label }, "Exporting {s}", .{std.fs.path.basename(e.job.out)});
        u.textf(.{}, .{ .face = .label, .color = u.theme.colors.primary }, "{d:.0}%", .{frac * 100});
    }
    {
        const col = u.column(M.init().fillMaxWidth(), .{ .spacing = 3 });
        defer col.end();
        _ = u.text(.{}, switch (stage) {
            .planning => "Planning what to copy…",
            .copying => if (e.audio_copied) "Copying (video and sound untouched)" else "Copying untouched footage",
            .drawing => if (full) "Rendering every frame" else "Re-encoding an edited stretch",
            .audio => "Mixing and encoding the sound",
            .muxing, .finishing => "Finishing the file",
        }, .{ .face = .label });
        // What's written so far, by how it was written.
        var copied: i64 = 0;
        var reenc: i64 = 0;
        for (done) |d| {
            if (d.reencoded) reenc += d.t1 - d.t0 else copied += d.t1 - d.t0;
        }
        if (full) {
            _ = u.text(.{}, "Full render: every frame encoded", .{ .face = .label, .color = u.theme.colors.on_surface_dim });
        } else u.textf(.{}, .{ .face = .label, .color = u.theme.colors.on_surface_dim }, "So far: {f} copied · {f} re-encoded", .{ Clock{ .ns = copied }, Clock{ .ns = reenc } });
        u.textf(.{}, .{ .face = .label, .color = u.theme.colors.on_surface_dim }, "{f} of {f}", .{ Clock{ .ns = t }, Clock{ .ns = total } });
    }
    // The output so far, and the position.
    const Bar = struct {
        done: []const editor.Export.Actual,
        total: i64,
        at: f32,
        full: bool,
        copied: [4]f32,
        reencoded: [4]f32,
        fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
            const v: *const @This() = @ptrCast(@alignCast(ctx));
            p.rect(r, .{ 1, 1, 1, 0.06 }, 4);
            const tot: f32 = @floatFromInt(v.total);
            if (v.full) p.rect(.{ .x = r.x, .y = r.y, .w = r.w * v.at, .h = r.h }, v.reencoded, 4);
            for (v.done) |d| {
                const x0 = r.w * @as(f32, @floatFromInt(d.t0)) / tot;
                const x1 = r.w * @as(f32, @floatFromInt(d.t1)) / tot;
                p.rect(.{ .x = r.x + x0, .y = r.y, .w = @max(1, x1 - x0), .h = r.h }, if (d.reencoded) v.reencoded else v.copied, 0);
            }
            const at = r.w * v.at;
            p.rect(.{ .x = r.x + at - 1, .y = r.y - 2, .w = 2, .h = r.h + 4 }, .{ 1, 1, 1, 1 }, 0);
        }
    };
    const green: [4]f32 = .{ 0.25, 0.75, 0.45, 0.85 };
    const bar = u.frameAllocator().create(Bar) catch return;
    bar.* = .{ .done = done, .total = total, .at = frac, .full = full, .copied = green, .reencoded = u.theme.colors.primary };
    _ = u.canvas(M.init().fillMaxWidth().height(12), .{ .ctx = bar, .draw = Bar.draw });
    {
        const row = u.row(M.init().fillMaxWidth(), .{ .spacing = 10, .cross = .center });
        defer row.end();
        const sw = u.box(M.init().size(10, 10).rounded(2).background(green), .{});
        sw.end();
        _ = u.text(.{}, "copied", .{ .face = .label, .color = u.theme.colors.on_surface_dim });
        const sw2 = u.box(M.init().size(10, 10).rounded(2).background(u.theme.colors.primary), .{});
        sw2.end();
        _ = u.text(.{}, "re-encoded", .{ .face = .label, .color = u.theme.colors.on_surface_dim });
        u.spacer(M.init().weighted(1));
        if (w.textButton(u, "Cancel", .{ .icon = icons.x }).clicked) a.act(.{ .edit = .cancel_export });
    }
}
