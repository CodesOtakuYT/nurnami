//! The timeline strip (lib/ui): a session's clips side by side, width by length,
//! tiled with the file's thumbnails nearest each tile's source time (the last one
//! cut to fit; the clip colour shows while they load), a bar along each clip's
//! bottom telling neighbours apart, the selected clip outlined, the playhead.
//!
//! It reports the pointer; the host turns that into Session ops (select, scrub,
//! land) and passes back where a drag is, so the playhead stays under the pointer
//! while scrub landings (keyframes) catch up.
const std = @import("std");
const lui = @import("ui");
const Ui = lui.Ui;
const M = lui.Modifier;
const Session = @import("Session.zig");

pub const Result = struct {
    /// Pressed this frame: the clip under the pointer.
    began_on: ?usize = null,
    /// Held: timeline time under the pointer, and as a fraction.
    dragging: ?struct { t: i64, frac: f32 } = null,
    /// Released: where.
    released_at: ?i64 = null,
};

pub const Options = struct {
    height: f32 = 44,
    /// While a drag of this strip is on: where it is (fraction), shown as the
    /// playhead instead of the frame on screen.
    drag: ?f32 = null,
};

pub fn strip(u: *Ui, s: *const Session, m: M, o: Options) Result {
    const t = &s.tl;
    const box = u.box(m.fillMaxWidth().height(o.height).hoverable().withCursor(.pointer), .{});
    defer box.end();
    const dur = t.duration();
    const it = box.interaction;
    var r: Result = .{};
    if (dur > 0) {
        const at: i64 = @intFromFloat(it.fraction[0] * @as(f32, @floatFromInt(dur)));
        if (it.pressed) {
            if (it.began) if (t.locate(at)) |l| {
                r.began_on = l.clip;
            };
            r.dragging = .{ .t = at, .frac = it.fraction[0] };
        }
        if (it.released) r.released_at = at;
    }

    const fa = u.frameAllocator();
    const d = fa.create(Draw) catch return r;
    const fracs = fa.alloc([2]f32, t.clips.items.len) catch return r;
    var tiles: std.ArrayList(Draw.Tile) = .empty;
    const strip_w = it.rect.w; // last frame's layout (0 on the first: no tiles yet)
    const tile_h = o.height - 8;
    var start: i64 = 0;
    for (t.clips.items, fracs) |c, *f| {
        const fd: f32 = @floatFromInt(@max(dur, 1));
        f.* = .{ @as(f32, @floatFromInt(start)) / fd, @as(f32, @floatFromInt(start + c.len())) / fd };
        start += c.len();
        const th = s.thumbs orelse continue;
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
    if (s.thumbs) |th| if (!th.done()) {
        u.animating = true; // they arrive as they're made
    };
    const c = u.theme.colors.primary;
    d.* = .{
        .tiles = tiles.items,
        .clips = fracs,
        .selected = s.selected,
        .head = o.drag orelse (@as(f32, @floatFromInt(s.playhead())) / @as(f32, @floatFromInt(@max(dur, 1)))),
        .colors = .{ c, .{ c[0], c[1], c[2], 0.6 } },
        .outline = u.theme.colors.on_surface,
    };
    _ = u.canvas(M.init().fillMaxSize(), .{ .ctx = d, .draw = Draw.draw });
    return r;
}

const Draw = struct {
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
        const d: *const Draw = @ptrCast(@alignCast(ctx));
        for (d.clips, 0..) |f, i| {
            const x0 = r.x + r.w * f[0] + 1;
            const x1 = r.x + r.w * f[1] - 1;
            const cr: Ui.Rect = .{ .x = x0, .y = r.y + 4, .w = @max(1, x1 - x0), .h = r.h - 8 };
            if (d.selected == i) p.rect(.{ .x = cr.x - 2, .y = cr.y - 2, .w = cr.w + 4, .h = cr.h + 4 }, d.outline, 6);
            p.rect(cr, d.colors[i % 2], 5);
        }
        for (d.tiles) |tl| p.image(.{ .x = r.x + tl.x, .y = r.y + 4, .w = tl.w, .h = r.h - 8 }, tl.texture, .{ 0, 0, tl.u1, 1 }, 0);
        for (d.clips, 0..) |f, i| {
            const x0 = r.x + r.w * f[0] + 1;
            const x1 = r.x + r.w * f[1] - 1;
            p.rect(.{ .x = x0, .y = r.y + r.h - 8, .w = @max(1, x1 - x0), .h = 4 }, d.colors[i % 2], 2);
        }
        p.rect(.{ .x = r.x + r.w * d.head - 1, .y = r.y, .w = 2, .h = r.h }, .{ 1, 1, 1, 1 }, 1);
    }
};
