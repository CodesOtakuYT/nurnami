//! The multi-track timeline view (lib/ui): a ruler, then one lane per track — video
//! tracks top-down (the topmost is drawn over the others), then audio tracks —
//! with headers (name, mute). Video clips are tiled with their file's thumbnails.
//!
//! Pointer: on the ruler or empty space, scrub; on a clip, select it and drag it
//! (to another time, or another track of its kind — snapping to the playhead and
//! other clips' edges); on a clip's edge, trim it. While dragging, a ghost shows
//! the result; the edit (a ProjectSession.Op) is reported once, on release.
//! Wheel: zoom around the time under the mouse; horizontal wheel / touchpad
//! swipe: pan. The view follows the playhead while playing.
const std = @import("std");
const lui = @import("ui");
const Ui = lui.Ui;
const M = lui.Modifier;
const w = lui.widgets;
const Project = @import("timeline").Project;
const ProjectSession = @import("ProjectSession.zig");

/// Kept by the host across frames.
pub const View = struct {
    /// Timeline time at the lanes' left edge.
    start: i64 = 0,
    /// Zoom (ns per pixel); while `fit`, the project's length fills the width.
    ns_per_px: f64 = 1e7,
    fit: bool = true,
    drag: Drag = .none,
    /// The lanes' width last frame (logical units), for the scrollbar.
    width: f32 = 0,
    /// The scrollbar's grab: the pointer's offset into the thumb.
    grab: ?f32 = null,
};

/// A horizontal scrollbar for `view` (under the lanes, `header_w` in from the
/// left): the thumb is the visible span of the project; drag it, or press the
/// track to jump there.
pub fn scrollbar(u: *Ui, s: *const ProjectSession, view: *View, header_w: f32) void {
    const row = u.row(M.init().fillMaxWidth().height(12).padding(.{ .left = header_w, .right = 4, .top = 2, .bottom = 2 }), .{});
    defer row.end();
    const bar = u.box(M.init().weighted(1).fillMaxHeight().rounded(4).background(.{ 1, 1, 1, 0.008 }).clickable(), .{});
    defer bar.end();
    const dur: f64 = @floatFromInt(if (s.project.duration() > 0) s.project.duration() else std.time.ns_per_s);
    const bw = bar.interaction.rect.w;
    if (bw < 1 or view.width < 1) return;
    const span = @as(f64, view.width) * view.ns_per_px;
    const f0: f32 = @floatCast(std.math.clamp(@as(f64, @floatFromInt(view.start)) / dur, 0, 1));
    const fw: f32 = @floatCast(std.math.clamp(span / dur, 0.02, 1));
    const it = bar.interaction;
    if (it.began) {
        const x = it.pointer[0];
        // On the thumb: grab it there; elsewhere: centre it on the pointer.
        view.grab = if (x >= f0 * bw and x <= (f0 + fw) * bw) x - f0 * bw else fw * bw / 2;
    }
    if (!it.pressed) view.grab = null;
    if (view.grab) |g| {
        view.fit = false;
        const nf = std.math.clamp((it.pointer[0] - g) / bw, 0, 1 - fw);
        view.start = @intFromFloat(nf * dur);
    }
    const hot = it.hovered or it.pressed;
    u.spacer(M.init().width(fw * bw).fillMaxHeight().rounded(4).background(.{ 1, 1, 1, if (hot) 0.12 else 0.05 }).offsetBy(f0 * bw, 0).floatingOver());
}

pub const Drag = union(enum) {
    none,
    scrub,
    move: struct { clip: Project.ClipId, grab: i64 },
    trim_in: Project.ClipId,
    trim_out: Project.ClipId,
    /// A clip's fade node (top corners): dragged in from its edge.
    fade: struct { clip: Project.ClipId, out: bool },
};

/// Where a clip's fade nodes sit (x, relative to the lanes; y: its row's top).
fn fadeNodes(view: *const View, c: Project.Clip, xf: Project.Transform) [2]f32 {
    const x0: f32 = @floatCast(@as(f64, @floatFromInt(c.at - view.start)) / view.ns_per_px);
    const x1: f32 = @floatCast(@as(f64, @floatFromInt(c.end() - view.start)) / view.ns_per_px);
    const in_px: f32 = @floatCast(@as(f64, xf.fade_in) * 1e9 / view.ns_per_px);
    const out_px: f32 = @floatCast(@as(f64, xf.fade_out) * 1e9 / view.ns_per_px);
    return .{ x0 + in_px, x1 - out_px };
}

const node_y: f32 = 7; // below the row's top

pub const Result = struct {
    /// Scrubbing: timeline time under the pointer.
    scrub: ?i64 = null,
    /// Released after scrubbing: land there.
    land: ?i64 = null,
    /// Pressed on a clip (or on nothing: null inside).
    select: ??Project.ClipId = null,
    /// An edit to apply (a drag released, a header button).
    op: ?ProjectSession.Op = null,
};

pub const Options = struct {
    video_h: f32 = 66,
    audio_h: f32 = 48,
    ruler_h: f32 = 30,
    header_w: f32 = 92,
    /// The header's icons (the app's icon set).
    icons: struct { video: Ui.Icon, audio: Ui.Icon, shown: Ui.Icon, hidden: Ui.Icon, sound: Ui.Icon, muted: Ui.Icon, delete: Ui.Icon, split: Ui.Icon, cut: Ui.Icon, copy: Ui.Icon, paste: Ui.Icon, duplicate: Ui.Icon, key: Ui.Icon, marker: Ui.Icon, title: Ui.Icon, shape: Ui.Icon },
    /// Snap distance (px).
    snap_px: f32 = 8,
    /// Edge grab width (px).
    edge_px: f32 = 7,
};

/// The clips a drag of `id` moves (or trims): it, its links, and the selection
/// it's in — unless `alone`.
fn movingWith(fa: std.mem.Allocator, s: *const ProjectSession, id: Project.ClipId, alone: bool) []const Project.ClipId {
    var out: std.ArrayList(Project.ClipId) = .empty;
    out.append(fa, id) catch @panic("oom");
    if (alone) return out.items;
    const base: []const Project.ClipId = if (s.isSelected(id)) s.sel.items else &.{id};
    for (base) |b| {
        const g = s.project.group(fa, b) catch @panic("oom");
        for (g) |x| if (std.mem.indexOfScalar(Project.ClipId, out.items, x) == null) out.append(fa, x) catch @panic("oom");
    }
    return out.items;
}

/// Display rows: project track indices, top to bottom.
fn rows(fa: std.mem.Allocator, p: *const Project) []usize {
    var out: std.ArrayList(usize) = .empty;
    var i = p.tracks.items.len;
    while (i > 0) {
        i -= 1;
        if (p.tracks.items[i].kind == .video) out.append(fa, i) catch @panic("oom");
    }
    for (p.tracks.items, 0..) |t, j| if (t.kind == .audio) out.append(fa, j) catch @panic("oom");
    return out.items;
}

pub fn tracks(u: *Ui, s: *ProjectSession, view: *View, m: M, o: Options) Result {
    const p = &s.project;
    const fa = u.frameAllocator();
    const order = rows(fa, p);
    var r: Result = .{};
    const hs = fa.alloc(f32, order.len) catch return r;
    var total_h: f32 = o.ruler_h;
    for (order, hs) |ti, *h| {
        h.* = if (p.tracks.items[ti].kind == .video) o.video_h else o.audio_h;
        total_h += h.*;
    }

    const row = u.row(m.fillMaxWidth().height(total_h), .{});
    defer row.end();
    // Headers.
    {
        const col = u.column(M.init().width(o.header_w).fillMaxHeight(), .{});
        defer col.end();
        u.spacer(M.init().height(o.ruler_h));
        var nv: usize = 0;
        var na: usize = 0;
        for (p.tracks.items) |t| switch (t.kind) {
            .video => nv += 1,
            .audio => na += 1,
        };
        for (order, hs) |ti, h| {
            u.key(ti + 1);
            const t = p.tracks.items[ti];
            const cell = u.row(M.init().height(h).fillMaxWidth().padding(.{ .left = 8, .right = 4 }).background(.{ 1, 1, 1, 0.006 }).margin(.{ .bottom = 1 }), .{ .spacing = 6, .cross = .center });
            defer cell.end();
            // V1 is the bottom video track; A1 the first audio track.
            var k: usize = 0;
            for (p.tracks.items[0..ti]) |x| k += @intFromBool(x.kind == t.kind);
            _ = u.icon(.{}, if (t.kind == .video) o.icons.video else o.icons.audio, 14, u.theme.colors.on_surface_dim);
            u.textf(.{}, .{ .face = .label }, "{s}{d}", .{ if (t.kind == .video) "V" else "A", k + 1 });
            u.spacer(M.init().weighted(1));
            const on = t.muted;
            const ic = if (t.kind == .video) (if (on) o.icons.hidden else o.icons.shown) else (if (on) o.icons.muted else o.icons.sound);
            if (w.iconButton(u, ic, .{ .size = 26, .icon_size = 15, .tint = if (on) u.theme.colors.primary else u.theme.colors.on_surface_dim, .tooltip = if (t.kind == .video) (if (on) "Hidden — show" else "Hide this track") else (if (on) "Muted — unmute" else "Mute this track") }).clicked) r.op = .{ .toggle_mute = ti };
            // Its menu.
            const video = t.kind == .video;
            const empty = t.clips.items.len == 0;
            if (w.contextMenu(u, cell.interaction, 0x7EAD_0000 + ti, &.{
                .{ .label = if (video) (if (on) "Show track" else "Hide track") else (if (on) "Unmute track" else "Mute track"), .icon = ic },
                .{ .separator = true },
                .{ .label = "Add video track", .icon = o.icons.video },
                .{ .label = "Add audio track", .icon = o.icons.audio },
                .{ .separator = true },
                .{ .label = "Delete track", .icon = o.icons.delete, .enabled = empty, .hint = if (empty) "" else "not empty" },
            })) |pick| r.op = switch (pick) {
                0 => .{ .toggle_mute = ti },
                2 => .{ .add_track = .video },
                3 => .{ .add_track = .audio },
                5 => .{ .remove_track = ti },
                else => r.op,
            };
        }
    }

    const box = u.box(M.init().weighted(1).fillMaxHeight().hoverable().withCursor(.pointer).clipped(), .{});
    defer box.end();
    const it = box.interaction;
    // Last frame's layout (0 on the very first: nothing to fit to yet).
    const width = @max(1, it.rect.w);
    const resized = view.width != it.rect.w;
    view.width = it.rect.w;
    const dur = if (p.duration() > 0) p.duration() else std.time.ns_per_s;
    // Fitted: grows with the project, and re-fits when the panel is resized —
    // but a shorter project (a trim, a delete) doesn't zoom in under the hand.
    if (view.fit and it.rect.w > 1) {
        const want = @as(f64, @floatFromInt(dur)) * 1.02 / width;
        if (resized or want > view.ns_per_px) view.ns_per_px = want;
        view.start = 0;
    }
    const head = s.playhead();
    // Wheel: zoom keeping the time under the mouse where it is (the playhead if
    // the pointer isn't known).
    // Ctrl+wheel zooms (a plain wheel scrolls the tracks).
    if (it.scroll != 0 and u.wheel_mods.ctrl) {
        view.fit = false;
        const k: f64 = if (it.scroll > 0) 1.25 else 0.8;
        const mx: f64 = if (u.pointer) |pp| @max(0, pp[0] - it.rect.x) else @as(f64, @floatFromInt(head - view.start)) / view.ns_per_px;
        const anchor = view.start + @as(i64, @intFromFloat(mx * view.ns_per_px));
        view.ns_per_px = std.math.clamp(view.ns_per_px * k, 1e5, @as(f64, @floatFromInt(dur)) * 2 / width);
        view.start = @max(0, anchor - @as(i64, @intFromFloat(mx * view.ns_per_px)));
    }
    // Horizontal scroll pans (in pixels of the current zoom).
    if (it.scroll_x != 0) {
        view.fit = false;
        view.start = @max(0, view.start + @as(i64, @intFromFloat(it.scroll_x * 4 * view.ns_per_px)));
    }
    // Follow the playhead while playing (a page at a time).
    const span: i64 = @intFromFloat(width * view.ns_per_px);
    if (!view.fit and !s.player.paused() and view.drag == .none and (head < view.start or head > view.start + span)) view.start = head - @divTrunc(span, 10);
    view.start = std.math.clamp(view.start, 0, @max(0, dur - @divTrunc(span, 2)));

    const nspp = view.ns_per_px;
    const tOf = struct {
        fn f(v: *const View, x: f32) i64 {
            return v.start + @as(i64, @intFromFloat(@as(f64, x) * v.ns_per_px));
        }
    }.f;
    const xOf = struct {
        fn f(v: *const View, t: i64) f32 {
            return @floatCast(@as(f64, @floatFromInt(t - v.start)) / v.ns_per_px);
        }
    }.f;
    // The row under y (display index) and its top.
    const rowAt = struct {
        fn f(heights: []const f32, ruler: f32, y: f32) ?usize {
            var top = ruler;
            for (heights, 0..) |h, i| {
                if (y >= top and y < top + h) return i;
                top += h;
            }
            return null;
        }
    }.f;

    const px = it.pointer[0];
    const py = it.pointer[1];
    // Scrubbing near a marker (a few pixels) lands on it.
    const t_ptr = snapToMarker(p, view, tOf(view, px));
    // Snap a time to the playhead or a clip edge (other than `except`) within reach.
    const Snap = struct {
        /// The clips moving along (`moving`) are no snap targets: they move too.
        fn to(pr: *const Project, v: *const View, t: i64, hd: i64, moving: []const Project.ClipId, reach: f32) i64 {
            var best = t;
            var bd: f32 = reach;
            const cands = [_]i64{ hd, 0 };
            for (cands) |c| {
                const d = @abs(xOf(v, c) - xOf(v, t));
                if (d < bd) {
                    bd = d;
                    best = c;
                }
            }
            for (pr.tracks.items) |*tr| for (tr.clips.items) |c| {
                if (std.mem.indexOfScalar(Project.ClipId, moving, c.id) != null) continue;
                for ([_]i64{ c.at, c.end() }) |e| {
                    const d = @abs(xOf(v, e) - xOf(v, t));
                    if (d < bd) {
                        bd = d;
                        best = e;
                    }
                }
            };
            return best;
        }
    };

    // ── pointer ──
    // A press on a clip's fade node: drag the fade (nothing else).
    const on_node: ?Drag = if (it.began) blk: {
        const ri = rowAt(hs, o.ruler_h, py) orelse break :blk null;
        var row_top = o.ruler_h;
        for (hs[0..ri]) |h| row_top += h;
        if (@abs(py - (row_top + node_y)) > 8) break :blk null;
        for (p.tracks.items[order[ri]].clips.items) |c| {
            const nx = fadeNodes(view, c, s.shownTransform(c));
            if (@abs(px - nx[0]) <= 7) break :blk .{ .fade = .{ .clip = c.id, .out = false } };
            if (@abs(px - nx[1]) <= 7) break :blk .{ .fade = .{ .clip = c.id, .out = true } };
        }
        break :blk null;
    } else null;
    if (on_node) |d| view.drag = d;
    // The playhead moves from the ruler only (pressed there, then dragged);
    // presses on the tracks select and drag clips, or clear the selection.
    if (it.began and on_node == null) {
        view.drag = if (py < o.ruler_h) .scrub else .none;
        if (!u.mods.shift and py >= o.ruler_h) r.select = @as(?Project.ClipId, null);
        if (rowAt(hs, o.ruler_h, py)) |ri| {
            const tr = &p.tracks.items[order[ri]];
            if (tr.clipAt(t_ptr)) |ci| {
                const c = tr.clips.items[ci];
                // Shift: add / remove it; on a clip already in the selection: keep
                // the selection (the drag moves all of it); else select it alone.
                if (u.mods.shift) {
                    r.select = null;
                    r.op = .{ .toggle_select = c.id };
                    view.drag = .none;
                } else {
                    r.select = if (s.isSelected(c.id) and s.sel.items.len > 1) null else c.id;
                }
                if (!u.mods.shift) {
                    const x0 = xOf(view, c.at);
                    const x1 = xOf(view, c.end());
                    view.drag = if (px - x0 < o.edge_px) .{ .trim_in = c.id } else if (x1 - px < o.edge_px) .{ .trim_out = c.id } else .{ .move = .{ .clip = c.id, .grab = t_ptr - c.at } };
                }
            }
        }
    }
    // The context menu: on a clip (it's selected), or on empty space.
    const menu_on = u.remember(?Project.ClipId, null);
    if (u.secondary_click) |sp| if (it.rect.contains(sp[0], sp[1])) {
        menu_on.* = null;
        const lx = sp[0] - it.rect.x;
        const ly = sp[1] - it.rect.y;
        if (rowAt(hs, o.ruler_h, ly)) |ri| if (p.tracks.items[order[ri]].clipAt(tOf(view, lx))) |ci| {
            const c = p.tracks.items[order[ri]].clips.items[ci];
            menu_on.* = c.id;
            if (!s.isSelected(c.id)) r.select = c.id;
        };
    };
    if (menu_on.*) |_| {
        if (w.contextMenu(u, it, 0x71E1_0001, &.{
            .{ .label = "Split at the playhead", .icon = o.icons.split, .hint = "B" },
            .{ .label = "Cut", .icon = o.icons.cut, .hint = "Ctrl+X" },
            .{ .label = "Copy", .icon = o.icons.copy, .hint = "Ctrl+C" },
            .{ .label = "Duplicate", .icon = o.icons.duplicate, .hint = "Ctrl+D" },
            .{ .label = "Keyframe here", .icon = o.icons.key, .hint = "Shift+K" },
            .{ .separator = true },
            .{ .label = "Delete", .icon = o.icons.delete, .hint = "Del" },
            .{ .label = "Delete, leaving the gap", .icon = o.icons.delete, .hint = "Shift+Del" },
        })) |k| r.op = switch (k) {
            0 => .split,
            1 => .cut,
            2 => .copy,
            3 => .duplicate,
            4 => .{ .toggle_key = null },
            6 => .{ .remove = .{ .ripple = true } },
            7 => .{ .remove = .{ .ripple = false } },
            else => r.op,
        };
    } else if (w.contextMenu(u, it, 0x71E1_0002, &.{
        .{ .label = "Paste at the playhead", .icon = o.icons.paste, .hint = "Ctrl+V" },
        .{ .label = "Marker at the playhead", .icon = o.icons.marker, .hint = "M" },
        .{ .separator = true },
        .{ .label = "Title at the playhead", .icon = o.icons.title, .hint = "T" },
        .{ .label = "Rectangle at the playhead", .icon = o.icons.shape, .hint = "R" },
    })) |k| {
        r.op = switch (k) {
            0 => .paste,
            1 => .toggle_marker,
            3 => .{ .add_text = "Title" },
            4 => .{ .add_shape = .rect },
            else => r.op,
        };
    }
    // Hover: what a press would do here — the cursor says it, the timeline
    // shows it (a clip's outline, a trim edge, a fade node).
    var hover: ?Draw.Hover = null;
    if (it.hovered and view.drag == .none and py >= o.ruler_h) if (rowAt(hs, o.ruler_h, py)) |ri| {
        var row_top = o.ruler_h;
        for (hs[0..ri]) |h| row_top += h;
        for (p.tracks.items[order[ri]].clips.items) |c| {
            const x0 = xOf(view, c.at);
            const x1 = xOf(view, c.end());
            if (px < x0 - 7 or px > x1 + 7) continue;
            const nx = fadeNodes(view, c, s.shownTransform(c));
            const zone: Draw.Hover.Zone = if (@abs(py - (row_top + node_y)) <= 8 and (@abs(px - nx[0]) <= 7 or @abs(px - nx[1]) <= 7))
                (if (@abs(px - nx[0]) <= 7) .fade_in else .fade_out)
            else if (px < x0 or px > x1) continue else if (px - x0 < o.edge_px) .trim_in else if (x1 - px < o.edge_px) .trim_out else .body;
            hover = .{ .x0 = x0, .x1 = x1, .y = row_top, .h = hs[ri], .zone = zone, .node = if (zone == .fade_out) nx[1] else nx[0] };
            break;
        }
    };
    if (hover) |hv| u.setCursor(switch (hv.zone) {
        .body => .grab,
        else => .ew_resize,
    }) else if (it.hovered and view.drag == .none and py < o.ruler_h) u.setCursor(.pointer);
    switch (view.drag) {
        .move => u.setCursor(.grabbing),
        .trim_in, .trim_out, .fade => u.setCursor(.ew_resize),
        else => {},
    }
    // The ghost: where the dragged clip would be.
    var ghost: ?struct { row: usize, at: i64, len: i64 } = null;
    // A clip being trimmed: drawn at its new extent (the clip itself, no ghost).
    var trimmed: ?struct { clip: Project.ClipId, at: i64, end: i64 } = null;
    var commit: ?ProjectSession.Op = null;
    switch (view.drag) {
        .none => {},
        .scrub => if (it.pressed) {
            r.scrub = std.math.clamp(t_ptr, 0, dur - 1);
        } else if (it.released) {
            r.land = std.math.clamp(t_ptr, 0, dur - 1);
        },
        .fade => |fd| if (p.clip(fd.clip)) |c| {
            // Seconds from the clip's edge to the pointer, within the clip (the
            // other fade's room left).
            var xf = s.shownTransform(c);
            const len_s: f32 = @floatCast(@as(f64, @floatFromInt(c.len())) / 1e9);
            const ptr_s: f32 = @floatCast(@as(f64, @floatFromInt(t_ptr - c.at)) / 1e9);
            if (fd.out) xf.fade_out = std.math.clamp(len_s - ptr_s, 0, len_s - xf.fade_in) else xf.fade_in = std.math.clamp(ptr_s, 0, len_s - xf.fade_out);
            // Only the fades are previewed: the clip's animation plays on.
            if (it.pressed) s.previewFades(c.id, xf.fade_in, xf.fade_out);
            if (it.released) {
                commit = .{ .transform = .{ .clip = c.id, .xf = xf } };
            }
        },
        .move => |mv| if (p.clip(mv.clip)) |c| {
            const from_track = p.find(mv.clip).?.track;
            var to_row: usize = for (order, 0..) |ti, i| {
                if (ti == from_track) break i;
            } else 0;
            if (rowAt(hs, o.ruler_h, py)) |ri| if (p.tracks.items[order[ri]].kind == p.tracks.items[from_track].kind) {
                to_row = ri;
            };
            var at: i64 = @max(0, t_ptr - mv.grab);
            // Snap either edge (not to what moves with it: the selection, links).
            const reach: f32 = if (s.snap) o.snap_px else 0;
            const moving = movingWith(fa, s, c.id, u.mods.alt);
            const s0 = Snap.to(p, view, at, head, moving, reach);
            const s1 = Snap.to(p, view, at + c.len(), head, moving, reach);
            if (s0 != at) at = s0 else if (s1 != at + c.len()) at = s1 - c.len();
            // Shown only once it would land somewhere else (a click selects;
            // nothing lights up).
            const moved = order[to_row] != from_track or @max(0, at) != c.at;
            if (moved) ghost = .{ .row = to_row, .at = @max(0, at), .len = c.len() };
            if (it.released and moved) commit = .{ .move = .{ .clip = c.id, .track = order[to_row], .at = ghost.?.at, .alone = u.mods.alt } };
        },
        .trim_in => |id| if (p.clip(id)) |c| {
            // Snapped, then kept where it can go (no further left than the
            // footage or the timeline's start).
            const snapped = Snap.to(p, view, t_ptr, head, movingWith(fa, s, id, u.mods.alt), if (s.snap) o.snap_px else 0);
            const edge = std.math.clamp(snapped, @max(0, c.at - c.in), c.end() - Project.min_clip);
            trimmed = .{ .clip = id, .at = edge, .end = c.end() };
            if (it.released and edge != c.at) commit = .{ .set_in = .{ .clip = id, .in = c.in + (edge - c.at), .alone = u.mods.alt } };
        },
        .trim_out => |id| if (p.clip(id)) |c| {
            const src_left = p.sources.items[c.source].duration - c.out;
            const snapped = Snap.to(p, view, t_ptr, head, movingWith(fa, s, id, u.mods.alt), if (s.snap) o.snap_px else 0);
            const edge = std.math.clamp(snapped, c.at + Project.min_clip, c.end() + src_left);
            trimmed = .{ .clip = id, .at = c.at, .end = edge };
            if (it.released and edge != c.end()) commit = .{ .set_out = .{ .clip = id, .out = c.out + (edge - c.end()), .alone = u.mods.alt } };
        },
    }
    if (it.released) view.drag = .none;
    if (commit) |op| r.op = op;

    // ── drawing ──
    const d = fa.create(Draw) catch return r;
    var clips: std.ArrayList(Draw.Clip) = .empty;
    var tiles: std.ArrayList(Draw.Tile) = .empty;
    var lines: std.ArrayList(Draw.Line) = .empty;

    var top: f32 = o.ruler_h;
    var lanes: std.ArrayList(Draw.Lane) = .empty;
    var nodes: std.ArrayList(Draw.Node) = .empty;
    var ghost_draw: @FieldType(Draw, "ghost") = null;
    for (order, hs, 0..) |ti, h, ri| {
        const tr = &p.tracks.items[ti];
        lanes.append(fa, .{ .y = top, .h = h, .video = tr.kind == .video, .muted = tr.muted }) catch {};
        for (tr.clips.items) |c| {
            const tr_now = if (trimmed) |tm| (if (tm.clip == c.id) tm else null) else null;
            const x0 = xOf(view, if (tr_now) |tm| tm.at else c.at);
            const x1 = xOf(view, if (tr_now) |tm| tm.end else c.end());
            if (x1 < 0 or x0 > width) continue;
            const dragged = switch (view.drag) {
                .move => |mv| mv.clip == c.id and ghost != null,
                else => false,
            };
            // The fade nodes: on video and audio clips alike.
            {
                const nx = fadeNodes(view, c, s.shownTransform(c));
                nodes.append(fa, .{ .x = nx[0], .y = top + node_y }) catch {};
                nodes.append(fa, .{ .x = nx[1], .y = top + node_y }) catch {};
            }
            clips.append(fa, .{ .x0 = x0, .x1 = x1, .y = top, .h = h, .video = tr.kind == .video, .selected = s.isSelected(c.id), .dim = dragged }) catch {};
            // Fade ramps and a dissolve into the next clip (a bow-tie across the cut).
            const xf = s.shownTransform(c);
            const fpx = struct {
                fn f(sec: f32, nspp_: f64) f32 {
                    return @floatCast(@as(f64, sec) * 1e9 / nspp_);
                }
            }.f;
            const y0 = top + 4;
            const y1 = top + h - 5;
            if (xf.fade_in > 0) lines.append(fa, .{ .a = .{ x0, y1 }, .b = .{ x0 + fpx(xf.fade_in, nspp), y0 } }) catch {};
            if (xf.fade_out > 0) lines.append(fa, .{ .a = .{ x1 - fpx(xf.fade_out, nspp), y0 }, .b = .{ x1, y1 } }) catch {};
            // Keyframes: diamonds along the clip's bottom edge.
            for (c.keys.slice()) |key| {
                const kt = c.timelineAt(key.t);
                if (kt < c.at or kt >= c.end()) continue;
                const kx = x0 + @as(f32, @floatCast(@as(f64, @floatFromInt(kt - c.at)) / nspp));
                const ky = top + h - 8;
                lines.append(fa, .{ .a = .{ kx - 4, ky }, .b = .{ kx, ky - 4 }, .key = true }) catch {};
                lines.append(fa, .{ .a = .{ kx, ky - 4 }, .b = .{ kx + 4, ky }, .key = true }) catch {};
                lines.append(fa, .{ .a = .{ kx + 4, ky }, .b = .{ kx, ky + 4 }, .key = true }) catch {};
                lines.append(fa, .{ .a = .{ kx, ky + 4 }, .b = .{ kx - 4, ky }, .key = true }) catch {};
            }
            // The dissolve as built (it may be shorter than asked, or none).
            for (s.dissolves.items) |dv| if (dv.a == c.id) {
                const hw: f32 = @floatCast(@as(f64, @floatFromInt(dv.half)) / nspp);
                lines.append(fa, .{ .a = .{ x1 - hw, y0 }, .b = .{ x1 + hw, y1 } }) catch {};
                lines.append(fa, .{ .a = .{ x1 - hw, y1 }, .b = .{ x1 + hw, y0 } }) catch {};
            };
            if (tr.kind == .audio and s.waves.items[c.source] != null) {
                // The visible part's waveform, drawn on the GPU at its pixel size.
                const vx0 = @max(x0 + 2, 0);
                const vx1 = @min(x1 - 2, width);
                if (vx1 - vx0 >= 1) {
                    const k = u.scale;
                    const size: [2]u32 = .{ @intFromFloat(@ceil((vx1 - vx0) * k)), @intFromFloat(@ceil((h - 10) * k)) };
                    if (s.wantWave(.{ .clip = c.id, .source = c.source, .t0 = c.sourceAt(tOf(view, vx0)), .t1 = c.sourceAt(tOf(view, vx1)), .size = size })) |img| {
                        tiles.append(fa, .{ .x = vx0, .y = top + 5, .w = vx1 - vx0, .h = h - 10, .texture = img.sampled.slot(), .u1 = img.uv[0], .v1 = img.uv[1], .dim = dragged }) catch {};
                    }
                }
            }
            if (tr.kind == .video) if (s.thumbs.items[c.source]) |th| {
                // Thumbnails across the visible part, nearest each tile's middle.
                const th_h = h - 10;
                var x = @max(x0 + 1, 0);
                const end = @min(x1 - 1, width);
                while (x < end) {
                    const probe = th.nearest(c.in) orelse break;
                    const tw = th_h * @as(f32, @floatFromInt(probe.size[0])) / @as(f32, @floatFromInt(probe.size[1]));
                    const wd = @min(tw, end - x);
                    const src = c.sourceAt(tOf(view, x + wd / 2));
                    const pic = th.nearest(src) orelse break;
                    tiles.append(fa, .{ .x = x, .y = top + 5, .w = wd, .h = th_h, .texture = pic.sampled.slot(), .u1 = wd / tw, .v1 = 1, .dim = dragged }) catch break;
                    x += tw;
                }
            };
        }
        if (ghost) |g| if (g.row == ri) {
            ghost_draw = .{ .x0 = xOf(view, g.at), .x1 = xOf(view, g.at + g.len), .y = top, .h = h };
        };
        top += h;
    }
    for (s.thumbs.items) |th| if (th) |x| if (!x.done()) {
        u.animating = true;
    };
    for (s.waves.items) |wv| if (wv) |x| if (!x.done()) {
        u.animating = true; // waveforms fill in as audio decodes
    };
    const c = u.theme.colors.primary;
    d.* = .{
        .clips = clips.items,
        .tiles = tiles.items,
        .lines = lines.items,
        .markers = blk: {
            var ms: std.ArrayList(Draw.Mark) = .empty;
            for (s.project.markers.slice()) |mk| ms.append(fa, .{ .x = xOf(view, mk.t), .color = markerColor(mk.color) }) catch {};
            break :blk ms.items;
        },
        .camera_keys = blk: {
            var xs: std.ArrayList(f32) = .empty;
            for (s.project.camera.keys.slice()) |key| xs.append(fa, @floatCast(@as(f64, @floatFromInt(key.t - view.start)) / nspp)) catch {};
            break :blk xs.items;
        },
        .lanes = lanes.items,
        .nodes = nodes.items,
        .hover = hover,
        .ghost = ghost_draw,
        .ruler_h = o.ruler_h,
        .head_x = xOf(view, if (r.scrub) |t| t else head),
        .tick_ns = tickFor(nspp),
        .start = view.start,
        .nspp = nspp,
        .video = .{ 0.16, 0.18, 0.24, 1 },
        .audio = .{ 0.11, 0.30, 0.22, 1 },
        .outline = c,
        .head = .{ 1, 0.36, 0.32, 1 },
    };
    _ = u.canvas(M.init().fillMaxSize(), .{ .ctx = d, .draw = Draw.draw });
    // Clip names, at each clip's start (wide enough ones), on a dark chip.
    {
        var top2: f32 = o.ruler_h;
        var k: usize = 0;
        for (order, hs) |ti, h| {
            for (p.tracks.items[ti].clips.items) |cl| {
                const x0 = @max(0, xOf(view, cl.at)) + 6;
                const x1 = @min(width, xOf(view, cl.end())) - 6;
                if (x1 - x0 < 48) continue;
                u.key(20000 + k);
                k += 1;
                const lb = u.box(M.init().floatingOver().offsetBy(x0, top2 + 7).widthIn(0, x1 - x0).padding(.xy(5, 1)).rounded(4).background(.{ 0, 0, 0, 0.55 }).clipped(), .{});
                _ = u.text(.{}, std.fs.path.basename(p.sources.items[cl.source].path), .{ .face = .label });
                lb.end();
            }
            top2 += h;
        }
    }
    // Marker names, beside their flags on the ruler.
    for (p.markers.slice(), 0..) |mk, k| {
        const x = xOf(view, mk.t);
        if (x < -100 or x > width) continue;
        u.key(30000 + k);
        const lb = u.box(M.init().floatingOver().offsetBy(x + 6, o.ruler_h - 15).padding(.xy(4, 0)).rounded(3).background(.{ 0, 0, 0, 0.6 }), .{});
        _ = u.text(.{}, mk.name(), .{ .face = .label, .size = 11, .color = markerColor(mk.color) });
        lb.end();
    }
    // Time labels along the ruler, at each tick.
    {
        var t = view.start - @mod(view.start, d.tick_ns);
        var k: usize = 0;
        while (k < 64) : ({
            t += d.tick_ns;
            k += 1;
        }) {
            const x = xOf(view, t);
            if (x > width) break;
            if (x < -40 or t < 0) continue;
            u.key(9000 + k);
            const lb = u.box(M.init().floatingOver().offsetBy(x + 4, 3), .{});
            u.textf(.{}, .{ .face = .label, .color = u.theme.colors.on_surface_dim }, "{f}", .{Clock{ .ns = t, .fine = d.tick_ns < std.time.ns_per_s }});
            lb.end();
        }
    }
    return r;
}

/// The marker palette (Project.Marker.color indexes it).
pub fn markerColor(i: u8) [4]f32 {
    const palette = [ProjectSession.marker_colors][4]f32{
        .{ 0.98, 0.56, 0.12, 1 }, // orange
        .{ 0.40, 0.75, 1.00, 1 }, // blue
        .{ 0.45, 0.85, 0.45, 1 }, // green
        .{ 0.95, 0.40, 0.55, 1 }, // pink
        .{ 0.95, 0.85, 0.30, 1 }, // yellow
        .{ 0.70, 0.55, 0.95, 1 }, // violet
    };
    return palette[i % palette.len];
}

/// `t`, or a marker's time when one is within a few pixels of it.
fn snapToMarker(p: *const Project, view: *const View, t: i64) i64 {
    const at = struct {
        fn f(v: *const View, x: i64) f64 {
            return @as(f64, @floatFromInt(x - v.start)) / v.ns_per_px;
        }
    }.f;
    for (p.markers.slice()) |mk| if (@abs(at(view, mk.t) - at(view, t)) <= 6) return mk.t;
    return t;
}

/// A ruler label: m:ss, or m:ss.mmm when ticks are under a second apart.
const Clock = struct {
    ns: i64,
    fine: bool,
    pub fn format(c: Clock, wr: *std.Io.Writer) std.Io.Writer.Error!void {
        const ms: u64 = @intCast(@max(0, @divTrunc(c.ns, std.time.ns_per_ms)));
        if (c.fine) try wr.print("{d}:{d:0>2}.{d:0>3}", .{ ms / 60000, (ms / 1000) % 60, ms % 1000 }) else try wr.print("{d}:{d:0>2}", .{ ms / 60000, (ms / 1000) % 60 });
    }
};

/// A ruler tick spacing giving ~90 px between ticks (1 frame … minutes).
fn tickFor(nspp: f64) i64 {
    const steps = [_]i64{ 40, 100, 200, 500, 1000, 2000, 5000, 10_000, 15_000, 30_000, 60_000, 120_000, 300_000, 600_000 };
    for (steps) |ms| if (@as(f64, @floatFromInt(ms * std.time.ns_per_ms)) / nspp >= 90) return ms * std.time.ns_per_ms;
    return 600_000 * std.time.ns_per_ms;
}

const Draw = struct {
    const Clip = struct { x0: f32, x1: f32, y: f32, h: f32, video: bool, selected: bool, dim: bool };
    const Tile = struct { x: f32, y: f32, w: f32, h: f32, texture: u32, u1: f32, v1: f32, dim: bool };
    const Lane = struct { y: f32, h: f32, video: bool, muted: bool };
    const Line = struct { a: [2]f32, b: [2]f32, key: bool = false };
    const Mark = struct { x: f32, color: [4]f32 };
    const Node = struct { x: f32, y: f32 };
    const Hover = struct {
        x0: f32,
        x1: f32,
        y: f32,
        h: f32,
        zone: Zone,
        node: f32,
        const Zone = enum { body, trim_in, trim_out, fade_in, fade_out };
    };


    clips: []const Clip = &.{},
    tiles: []const Tile = &.{},
    lines: []const Line = &.{},
    /// The camera's keyframes on the ruler (x).
    camera_keys: []const f32 = &.{},
    /// The markers (x, colour): a flag on the ruler, a faint line down the tracks.
    markers: []const Mark = &.{},
    /// Fade nodes (clips' top corners).
    nodes: []const Node = &.{},
    /// What's under the pointer (shown lighter).
    hover: ?Hover = null,
    lanes: []const Lane = &.{},
    ghost: ?struct { x0: f32, x1: f32, y: f32, h: f32 } = null,
    ruler_h: f32 = 0,
    head_x: f32 = 0,
    tick_ns: i64 = 0,
    start: i64 = 0,
    nspp: f64 = 1,
    video: [4]f32 = .{ 0, 0, 0, 0 },
    audio: [4]f32 = .{ 0, 0, 0, 0 },
    outline: [4]f32 = .{ 0, 0, 0, 0 },
    head: [4]f32 = .{ 0, 0, 0, 0 },

    fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
        const d: *const Draw = @ptrCast(@alignCast(ctx));
        // Ruler: ticks.
        p.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = d.ruler_h }, .{ 1, 1, 1, 0.008 }, 0);
        var t = d.start - @mod(d.start, d.tick_ns);
        while (true) : (t += d.tick_ns) {
            const x = r.x + @as(f32, @floatCast(@as(f64, @floatFromInt(t - d.start)) / d.nspp));
            if (x > r.x + r.w) break;
            if (x >= r.x) {
                p.rect(.{ .x = x, .y = r.y + 2, .w = 1, .h = d.ruler_h - 2 }, .{ 1, 1, 1, 0.35 }, 0);
                // Minor ticks: quarters.
                for (1..4) |q| {
                    const mx = x + @as(f32, @floatCast(@as(f64, @floatFromInt(d.tick_ns)) * @as(f64, @floatFromInt(q)) / 4 / d.nspp));
                    if (mx < r.x + r.w) p.rect(.{ .x = mx, .y = r.y + d.ruler_h - 6, .w = 1, .h = 6 }, .{ 1, 1, 1, 0.2 }, 0);
                }
            }
        }
        for (d.lanes, 0..) |l, i| p.rect(.{ .x = r.x, .y = r.y + l.y, .w = r.w, .h = l.h - 1 }, if (l.muted) .{ 1, 1, 1, 0.001 } else if (i % 2 == 0) .{ 1, 1, 1, 0.004 } else .{ 1, 1, 1, 0.007 }, 0);
        for (d.clips) |c| {
            const cr: Ui.Rect = .{ .x = r.x + c.x0 + 1, .y = r.y + c.y + 3, .w = @max(2, c.x1 - c.x0 - 2), .h = c.h - 7 };
            // A border (the selection's colour when selected), then the body.
            p.rect(.{ .x = cr.x - 1, .y = cr.y - 1, .w = cr.w + 2, .h = cr.h + 2 }, if (c.selected) d.outline else .{ 1, 1, 1, 0.14 }, 6);
            if (c.selected) p.rect(.{ .x = cr.x - 2, .y = cr.y - 2, .w = cr.w + 4, .h = cr.h + 4 }, d.outline, 7);
            const col = if (c.video) d.video else d.audio;
            p.rect(cr, if (c.dim) .{ col[0], col[1], col[2], 0.35 } else col, 5);
        }
        for (d.tiles) |tl| p.image(.{ .x = r.x + tl.x, .y = r.y + tl.y, .w = tl.w, .h = tl.h }, tl.texture, .{ 0, 0, tl.u1, tl.v1 }, 0);
        for (d.camera_keys) |kx| {
            const cx = r.x + kx;
            const cy = r.y + d.ruler_h - 6;
            p.line(cx - 4, cy, cx, cy - 4, 2, .{ 0.4, 0.75, 1, 1 });
            p.line(cx, cy - 4, cx + 4, cy, 2, .{ 0.4, 0.75, 1, 1 });
            p.line(cx + 4, cy, cx, cy + 4, 2, .{ 0.4, 0.75, 1, 1 });
            p.line(cx, cy + 4, cx - 4, cy, 2, .{ 0.4, 0.75, 1, 1 });
        }
        for (d.markers) |mk| {
            const mx = r.x + mk.x;
            if (mx < r.x - 8 or mx > r.x + r.w + 8) continue;
            p.rect(.{ .x = mx, .y = r.y + d.ruler_h, .w = 1, .h = r.h - d.ruler_h }, .{ mk.color[0], mk.color[1], mk.color[2], 0.35 }, 0);
            p.rect(.{ .x = mx - 1, .y = r.y + 2, .w = 2, .h = d.ruler_h - 4 }, mk.color, 0);
            p.rect(.{ .x = mx, .y = r.y + 2, .w = 8, .h = 7 }, mk.color, 1);
        }
        for (d.lines) |l| p.line(r.x + l.a[0], r.y + l.a[1], r.x + l.b[0], r.y + l.b[1], if (l.key) 2.5 else 2, if (l.key) .{ 0.98, 0.75, 0.2, 1 } else .{ 1, 1, 1, 0.85 });
        if (d.hover) |hv| {
            const hr: Ui.Rect = .{ .x = r.x + hv.x0, .y = r.y + hv.y + 2, .w = @max(2, hv.x1 - hv.x0), .h = hv.h - 5 };
            switch (hv.zone) {
                // The clip itself: nothing drawn (a track, not a button) —
                // the cursor says it can be grabbed.
                .body => {},
                // A trim edge: a bright bar where it'd be dragged.
                .trim_in => p.rect(.{ .x = hr.x - 1, .y = hr.y, .w = 4, .h = hr.h }, .{ 1, 1, 1, 0.9 }, 2),
                .trim_out => p.rect(.{ .x = hr.x + hr.w - 3, .y = hr.y, .w = 4, .h = hr.h }, .{ 1, 1, 1, 0.9 }, 2),
                // A fade node: a ring around it.
                .fade_in, .fade_out => p.rect(.{ .x = r.x + hv.node - 8, .y = r.y + hv.y + node_y - 8, .w = 16, .h = 16 }, .{ 1, 1, 1, 0.35 }, 8),
            }
        }
        for (d.nodes) |nd| {
            p.rect(.{ .x = r.x + nd.x - 5, .y = r.y + nd.y - 5, .w = 10, .h = 10 }, .{ 0, 0, 0, 0.6 }, 5);
            p.rect(.{ .x = r.x + nd.x - 4, .y = r.y + nd.y - 4, .w = 8, .h = 8 }, .{ 1, 1, 1, 0.95 }, 4);
        }
        if (d.ghost) |g| {
            // Where it lands: a thin outline in the accent colour.
            const gr: Ui.Rect = .{ .x = r.x + g.x0, .y = r.y + g.y + 3, .w = @max(2, g.x1 - g.x0), .h = g.h - 7 };
            const o_ = d.outline;
            p.rect(.{ .x = gr.x - 1.5, .y = gr.y - 1.5, .w = gr.w + 3, .h = gr.h + 3 }, o_, 6);
            p.rect(gr, .{ 0.02, 0.02, 0.025, 1 }, 5);
            p.rect(gr, .{ o_[0], o_[1], o_[2], 0.12 }, 5);
        }
        // The playhead: a line through every track and a handle on the ruler.
        const hx = r.x + d.head_x;
        p.rect(.{ .x = hx - 1, .y = r.y, .w = 2, .h = r.h }, d.head, 1);
        // (kept inside the view at the very start)
        p.rect(.{ .x = @max(r.x, hx - 7), .y = r.y + 2, .w = 14, .h = d.ruler_h - 10 }, d.head, 3);
    }
};
