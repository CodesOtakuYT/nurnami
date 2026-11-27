//! Drawings on a video, per frame: the strokes (pen or mouse, with pressure), what
//! is drawn at a time (a vector.Scene for display or for burning in), and exporting
//! the video with them (media.smart_render: only the GOPs holding drawings are
//! re-encoded; everything else is copied).
//!
//! A stroke belongs to a span of presentation time — one frame, or a hold of
//! several — and lives in frame-relative coordinates (0…1 of the picture), so it
//! lands on the same spot at any display or export size.
const std = @import("std");
const gpu = @import("gpu");
const media = @import("media");
const vector = @import("vector");
const vk = gpu.vk;
pub const Tracker = @import("Tracker.zig");

pub const Point = struct {
    /// Fraction of the frame (0…1, x right, y down).
    at: [2]f32,
    /// 0…1 (1 for a mouse).
    pressure: f32 = 1,
};

pub const Brush = struct {
    /// sRGB, straight alpha.
    color: [4]f32,
    /// Full width at full pressure, as a fraction of the frame height.
    width: f32,
    /// Width follows pressure (a quarter at none).
    pressure: bool = true,
};

pub const Stroke = struct {
    /// Stable identity (the list reorders: undo, clear; a tracking job finishing
    /// later finds its stroke by it).
    id: u64 = 0,
    /// Shown on frames with t0 ≤ pts < t1 (ns).
    t0: i64,
    t1: i64,
    brush: Brush,
    points: []Point,
    /// Motion tracking: where the points are on later frames (Tracker).
    track: ?Track = null,

    pub fn deinit(s: Stroke, gpa: std.mem.Allocator) void {
        gpa.free(s.points);
        if (s.track) |t| t.deinit(gpa);
    }

    /// The points as drawn on the frame at `t`: moved along the track when there
    /// is one (its last frame at or before `t`; after its end, the last place).
    pub fn pointsAt(s: *const Stroke, t: i64, buf: []Point) []const Point {
        const f = s.trackFrame(t) orelse return s.points;
        const n = @min(buf.len, s.points.len);
        for (buf[0..n], s.points[0..n], s.track.?.at[f * s.points.len ..][0..n]) |*o, p, at| o.* = .{ .at = at, .pressure = p.pressure };
        return buf[0..n];
    }

    /// The track frame shown at `t` (null: the points as drawn).
    pub fn trackFrame(s: *const Stroke, t: i64) ?usize {
        const tr = s.track orelse return null;
        if (tr.frames.len == 0 or t < tr.frames[0]) return null;
        var f: usize = 0;
        while (f + 1 < tr.frames.len and tr.frames[f + 1] <= t) f += 1;
        return f;
    }

    /// Point `i` where it is on track frame `f` (`trackFrame`; no copy of the others).
    pub fn pointAt(s: *const Stroke, f: ?usize, i: usize) [2]f32 {
        return if (f) |k| s.track.?.at[k * s.points.len + i] else s.points[i].at;
    }
};

/// A stroke's points per frame: `at[f * points + i]` is point i on the frame
/// at `frames[f]` (frame-relative 0…1).
pub const Track = struct {
    frames: []i64,
    at: [][2]f32,

    pub fn deinit(t: Track, gpa: std.mem.Allocator) void {
        gpa.free(t.frames);
        gpa.free(t.at);
    }

    pub fn clone(t: Track, gpa: std.mem.Allocator) !Track {
        const frames = try gpa.dupe(i64, t.frames);
        errdefer gpa.free(frames);
        return .{ .frames = frames, .at = try gpa.dupe([2]f32, t.at) };
    }
};

/// One undoable edit: the strokes it put in (`in`), took out (`out`), and the
/// spans it shortened. Applied, the `out` strokes are held here; undone, the `in`
/// ones are. Undo and redo are the same swap.
const Edit = struct {
    in: std.ArrayList(u64) = .empty,
    out: std.ArrayList(u64) = .empty,
    trims: std.ArrayList(struct { id: u64, from: i64, to: i64 }) = .empty,
    held: std.ArrayList(Stroke) = .empty,
    applied: bool = true,

    fn deinit(e: *Edit, gpa: std.mem.Allocator) void {
        for (e.held.items) |s| s.deinit(gpa);
        e.held.deinit(gpa);
        e.in.deinit(gpa);
        e.out.deinit(gpa);
        e.trims.deinit(gpa);
    }

    fn empty(e: *const Edit) bool {
        return e.in.items.len == 0 and e.out.items.len == 0 and e.trims.items.len == 0;
    }
};

pub const Annotations = struct {
    gpa: std.mem.Allocator,
    /// Shown strokes, in drawing order (by id).
    strokes: std.ArrayList(Stroke) = .empty,
    /// Edits, most recent last; undone ones (a new edit clears them).
    history: std.ArrayList(Edit) = .empty,
    undone: std.ArrayList(Edit) = .empty,
    /// An eraser gesture in progress (`beginErase`): its removals are one edit.
    erasing: bool = false,
    /// The top of `history` is that gesture's edit.
    erase_open: bool = false,
    /// The stroke being drawn (not yet committed).
    current: ?struct { t0: i64, t1: i64, brush: Brush, points: std.ArrayList(Point) } = null,
    /// Bumped on every change: displays re-render when it moves.
    version: u64 = 1,
    /// Last stroke id given.
    next_id: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Annotations {
        return .{ .gpa = gpa };
    }

    pub fn deinit(a: *Annotations) void {
        for (a.strokes.items) |s| s.deinit(a.gpa);
        a.strokes.deinit(a.gpa);
        for (a.history.items) |*e| e.deinit(a.gpa);
        a.history.deinit(a.gpa);
        a.clearUndone();
        a.undone.deinit(a.gpa);
        if (a.current) |*c| c.points.deinit(a.gpa);
    }

    /// A new edit on top of the history (the undone ones go).
    fn record(a: *Annotations, e: Edit) !void {
        try a.history.append(a.gpa, e);
        a.erase_open = false;
        a.clearUndone();
    }

    fn indexOf(a: *const Annotations, id: u64) ?usize {
        for (a.strokes.items, 0..) |s, i| if (s.id == id) return i;
        return null;
    }

    /// Undo or redo `e`: what it put in comes out (held), what it holds goes back.
    fn swap(a: *Annotations, e: *Edit) !void {
        const take = if (e.applied) e.in.items else e.out.items;
        try a.strokes.ensureUnusedCapacity(a.gpa, e.held.items.len);
        var held: std.ArrayList(Stroke) = .empty;
        errdefer held.deinit(a.gpa);
        try held.ensureTotalCapacity(a.gpa, take.len);
        for (take) |id| if (a.indexOf(id)) |i| held.appendAssumeCapacity(a.strokes.orderedRemove(i));
        a.strokes.appendSliceAssumeCapacity(e.held.items);
        e.held.deinit(a.gpa);
        e.held = held;
        for (e.trims.items) |tr| if (a.indexOf(tr.id)) |i| {
            a.strokes.items[i].t1 = if (e.applied) tr.from else tr.to;
        };
        e.applied = !e.applied;
        std.mem.sort(Stroke, a.strokes.items, {}, struct {
            fn lt(_: void, x: Stroke, y: Stroke) bool {
                return x.id < y.id;
            }
        }.lt);
        a.version += 1;
    }

    /// Start a stroke shown on [t0, t1).
    pub fn begin(a: *Annotations, t0: i64, t1: i64, brush: Brush) void {
        a.cancel();
        a.current = .{ .t0 = t0, .t1 = t1, .brush = brush, .points = .empty };
    }

    pub fn add(a: *Annotations, points: []const Point) !void {
        const c = &(a.current orelse return);
        try c.points.appendSlice(a.gpa, points);
        if (points.len > 0) a.version += 1;
    }

    /// Commit the stroke in progress (an empty one is dropped).
    pub fn end(a: *Annotations) !void {
        var c = a.current orelse return;
        a.current = null;
        if (c.points.items.len == 0) {
            c.points.deinit(a.gpa);
            return;
        }
        const points = c.points.toOwnedSlice(a.gpa) catch |e| {
            c.points.deinit(a.gpa);
            return e;
        };
        errdefer a.gpa.free(points);
        var e: Edit = .{};
        errdefer e.deinit(a.gpa);
        try e.in.append(a.gpa, a.next_id + 1);
        try a.strokes.ensureUnusedCapacity(a.gpa, 1);
        try a.record(e);
        a.next_id += 1;
        a.strokes.appendAssumeCapacity(.{ .id = a.next_id, .t0 = c.t0, .t1 = c.t1, .brush = c.brush, .points = points });
        a.version += 1;
    }

    pub fn cancel(a: *Annotations) void {
        if (a.current) |*c| c.points.deinit(a.gpa);
        if (a.current != null) a.version += 1;
        a.current = null;
    }

    /// Take back the last edit (a stroke, an erase, a delete-from-here).
    pub fn undo(a: *Annotations) !bool {
        a.endErase();
        if (a.history.items.len == 0) return false;
        try a.undone.ensureUnusedCapacity(a.gpa, 1);
        const e = &a.history.items[a.history.items.len - 1];
        try a.swap(e);
        a.undone.appendAssumeCapacity(a.history.pop().?);
        return true;
    }

    pub fn redo(a: *Annotations) !bool {
        a.endErase();
        if (a.undone.items.len == 0) return false;
        try a.history.ensureUnusedCapacity(a.gpa, 1);
        const e = &a.undone.items[a.undone.items.len - 1];
        try a.swap(e);
        a.history.appendAssumeCapacity(a.undone.pop().?);
        return true;
    }

    /// Shown until deleted: a stroke's span with no end.
    pub const forever: i64 = std.math.maxInt(i64);

    /// Delete what is shown at `t` from `t` on: strokes that started earlier end
    /// here (earlier frames keep them); strokes that start at `t` go. Returns how
    /// many were affected.
    /// One undoable edit.
    pub fn clearAt(a: *Annotations, t: i64) !usize {
        a.endErase();
        var e: Edit = .{};
        errdefer e.deinit(a.gpa);
        // Decide everything first (allocations), then change the strokes.
        for (a.strokes.items) |s| if (s.t0 <= t and t < s.t1) {
            if (s.t0 < t) try e.trims.append(a.gpa, .{ .id = s.id, .from = s.t1, .to = t }) else try e.out.append(a.gpa, s.id);
        };
        const n = e.trims.items.len + e.out.items.len;
        if (n == 0) {
            e.deinit(a.gpa);
            return 0;
        }
        try e.held.ensureTotalCapacity(a.gpa, e.out.items.len);
        try a.history.ensureUnusedCapacity(a.gpa, 1);
        for (e.trims.items) |tr| a.strokes.items[a.indexOf(tr.id).?].t1 = tr.to;
        for (e.out.items) |id| e.held.appendAssumeCapacity(a.strokes.orderedRemove(a.indexOf(id).?));
        a.history.appendAssumeCapacity(e);
        a.clearUndone();
        a.version += 1;
        return n;
    }

    /// An eraser gesture starts: what it removes until `endErase` undoes as one.
    pub fn beginErase(a: *Annotations) void {
        a.endErase();
        a.erasing = true;
    }

    pub fn endErase(a: *Annotations) void {
        a.erasing = false;
        a.erase_open = false;
    }

    /// Remove strokes shown at `t` passing within `radius` (frame fraction of the
    /// height; `aspect` = width / height) of `at` — the pen's eraser end. Undoable
    /// (one edit per gesture, see `beginErase`, else per call).
    pub fn eraseNear(a: *Annotations, t: i64, at: [2]f32, radius: f32, aspect: f32) !usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < a.strokes.items.len) {
            const s = &a.strokes.items[i];
            // Where it is on this frame (tracked strokes move).
            const f = s.trackFrame(t);
            const hit = s.t0 <= t and t < s.t1 and for (0..s.points.len) |k| {
                const p = s.pointAt(f, k);
                const dx = (p[0] - at[0]) * aspect;
                const dy = p[1] - at[1];
                if (dx * dx + dy * dy <= radius * radius) break true;
            } else false;
            if (!hit) {
                i += 1;
                continue;
            }
            // Into the gesture's edit (made on its first removal).
            if (!a.erase_open) {
                try a.record(.{});
                a.erase_open = a.erasing;
            }
            const top = &a.history.items[a.history.items.len - 1];
            try top.out.ensureUnusedCapacity(a.gpa, 1);
            try top.held.ensureUnusedCapacity(a.gpa, 1);
            top.out.appendAssumeCapacity(s.id);
            top.held.appendAssumeCapacity(a.strokes.orderedRemove(i));
            n += 1;
        }
        if (n > 0) a.version += 1;
        return n;
    }

    /// The stroke last committed (to track it), if any.
    pub fn last(a: *const Annotations) ?*const Stroke {
        return if (a.strokes.items.len > 0) &a.strokes.items[a.strokes.items.len - 1] else null;
    }

    /// Attach a finished track to stroke `id` (ownership moves; dropped if the
    /// stroke is gone — undone or cleared meanwhile).
    pub fn setTrack(a: *Annotations, id: u64, track: Track) void {
        for (a.strokes.items) |*s| if (s.id == id) {
            if (s.track) |old| old.deinit(a.gpa);
            s.track = track;
            a.version += 1;
            return;
        };
        // Held by an edit (undone, or erased): it keeps the track for its return.
        for ([_][]Edit{ a.history.items, a.undone.items }) |edits| for (edits) |*e| for (e.held.items) |*s| if (s.id == id) {
            if (s.track) |old| old.deinit(a.gpa);
            s.track = track;
            return;
        };
        track.deinit(a.gpa);
    }

    /// Anything shown in [t0, t1]?
    pub fn drawnIn(a: *const Annotations, t0: i64, t1: i64) bool {
        for (a.strokes.items) |s| if (s.t0 <= t1 and t0 < s.t1) return true;
        return false;
    }

    /// What is drawn at `t` (committed strokes, then the one in progress) for a
    /// `size`-pixel frame.
    pub fn sceneAt(a: *const Annotations, gpa: std.mem.Allocator, t: i64, size: [2]f32) !vector.Scene {
        var sc = vector.Scene.init(gpa);
        errdefer sc.deinit();
        for (a.strokes.items) |*s| if (s.t0 <= t and t < s.t1) {
            const buf = try gpa.alloc(Point, s.points.len);
            defer gpa.free(buf);
            try addStroke(&sc, gpa, s.brush, s.pointsAt(t, buf), size);
        };
        if (a.current) |c| if (c.t0 <= t and t < c.t1) try addStroke(&sc, gpa, c.brush, c.points.items, size);
        return sc;
    }

    /// A copy of the committed strokes (for an export running on another thread).
    pub fn clone(a: *const Annotations, gpa: std.mem.Allocator) !Annotations {
        var b = Annotations.init(gpa);
        errdefer b.deinit();
        for (a.strokes.items) |st| {
            var copy = st;
            copy.points = try gpa.dupe(Point, st.points);
            copy.track = if (st.track) |t| t.clone(gpa) catch |e| {
                gpa.free(copy.points);
                return e;
            } else null;
            b.strokes.append(gpa, copy) catch |e| {
                copy.deinit(gpa);
                return e;
            };
        }
        return b;
    }

    fn clearUndone(a: *Annotations) void {
        for (a.undone.items) |*e| e.deinit(a.gpa);
        a.undone.clearRetainingCapacity();
    }
};

/// A stroke as filled outlines in pixels: its width follows pressure continuously
/// (each sample offset by its own half width, round caps of the local width). Samples
/// closer than ¾ px merge (a resting pen piles them up); pressure is smoothed. At
/// sharp turns the inner side of one outline would fold over itself (nonzero
/// fill would notch it), so the stroke splits there into pieces meeting on round
/// ends. Without pressure the width is constant.
fn addStroke(sc: *vector.Scene, gpa: std.mem.Allocator, b: Brush, pts: []const Point, size: [2]f32) !void {
    if (pts.len == 0) return;
    const full = b.width * size[1];
    const Sample = struct { p: [2]f32, r: f32 };
    var s: std.ArrayList(Sample) = .empty;
    defer s.deinit(gpa);
    var pr: f32 = pts[0].pressure;
    for (pts) |q| {
        pr = if (b.pressure) pr + 0.5 * (q.pressure - pr) else 1;
        const r = 0.5 * full * (if (b.pressure) 0.25 + 0.75 * std.math.clamp(pr, 0, 1) else 1);
        const p: [2]f32 = .{ q.at[0] * size[0], q.at[1] * size[1] };
        if (s.items.len > 0) {
            const l = &s.items[s.items.len - 1];
            if (dist(l.p, p) < 0.75) {
                l.r = @max(l.r, r);
                continue;
            }
        }
        try s.append(gpa, .{ .p = p, .r = r });
    }
    // Pieces: split where the direction turns by more than ~50°.
    var start: usize = 0;
    var i: usize = 1;
    while (i + 1 < s.items.len) : (i += 1) {
        const d0 = norm(sub(s.items[i].p, s.items[i - 1].p));
        const d1 = norm(sub(s.items[i + 1].p, s.items[i].p));
        if (d0[0] * d1[0] + d0[1] * d1[1] < 0.64) {
            try outline(sc, gpa, s.items[start .. i + 1], b.color);
            start = i;
        }
    }
    try outline(sc, gpa, s.items[start..], b.color);
}

fn outline(sc: *vector.Scene, gpa: std.mem.Allocator, s: anytype, color: [4]f32) !void {
    var poly: std.ArrayList([2]f32) = .empty;
    defer poly.deinit(gpa);
    if (s.len == 1) {
        try arc(&poly, gpa, s[0].p, s[0].r, .{ 1, 0 }, 2 * std.math.pi);
        return sc.fill(poly.items, color);
    }
    const n = s.len;
    // Per-sample normals from the neighbours (central differences).
    const normals = try gpa.alloc([2]f32, n);
    defer gpa.free(normals);
    for (0..n) |k| {
        const t = norm(sub(s[@min(k + 1, n - 1)].p, s[k -| 1].p));
        normals[k] = .{ -t[1], t[0] };
    }
    for (0..n) |k| try poly.append(gpa, add(s[k].p, scale(normals[k], s[k].r)));
    // End cap: from +n around the front to −n.
    try arc(&poly, gpa, s[n - 1].p, s[n - 1].r, normals[n - 1], -std.math.pi);
    var k = n;
    while (k > 0) {
        k -= 1;
        try poly.append(gpa, sub(s[k].p, scale(normals[k], s[k].r)));
    }
    // Start cap: from −n around the back to +n.
    try arc(&poly, gpa, s[0].p, s[0].r, scale(normals[0], -1), -std.math.pi);
    try sc.fill(poly.items, color);
}

/// Points along an arc around `c` of radius `r`, starting at direction `from`
/// (unit), sweeping `sweep` radians (the start point excluded), within ~¼ px.
fn arc(poly: *std.ArrayList([2]f32), gpa: std.mem.Allocator, c: [2]f32, r: f32, from: [2]f32, sweep: f32) !void {
    const step = 2 * std.math.acos(std.math.clamp(1 - 0.25 / @max(r, 0.3), -1, 1));
    const steps: usize = @intFromFloat(@min(64, @max(2, @ceil(@abs(sweep) / @max(step, 1e-3)))));
    for (1..steps + 1) |j| {
        const a = sweep * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(steps));
        const co = @cos(a);
        const si = @sin(a);
        try poly.append(gpa, .{ c[0] + r * (from[0] * co - from[1] * si), c[1] + r * (from[0] * si + from[1] * co) });
    }
}

fn sub(a: [2]f32, b: [2]f32) [2]f32 {
    return .{ a[0] - b[0], a[1] - b[1] };
}
fn add(a: [2]f32, b: [2]f32) [2]f32 {
    return .{ a[0] + b[0], a[1] + b[1] };
}
fn scale(a: [2]f32, k: f32) [2]f32 {
    return .{ a[0] * k, a[1] * k };
}
fn dist(a: [2]f32, b: [2]f32) f32 {
    const d = sub(a, b);
    return @sqrt(d[0] * d[0] + d[1] * d[1]);
}
fn norm(a: [2]f32) [2]f32 {
    const l = @sqrt(a[0] * a[0] + a[1] * a[1]);
    return if (l > 1e-6) .{ a[0] / l, a[1] / l } else .{ 1, 0 };
}

/// Burns annotations into frames for media.smart_render (the vector renderer
/// draws each frame's scene over the decoded picture).
pub const Exporter = struct {
    gpa: std.mem.Allocator,
    ctx: *const gpu.Context,
    renderer: *vector.Renderer,
    annotations: *const Annotations,

    pub fn overlay(e: *Exporter) media.smart_render.Overlay {
        return .{ .ctx = e, .drawnIn = drawnIn, .record = record };
    }

    fn drawnIn(ctx: *anyopaque, t0: i64, t1: i64) bool {
        const e: *Exporter = @ptrCast(@alignCast(ctx));
        return e.annotations.drawnIn(t0, t1);
    }

    fn record(ctx: *anyopaque, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, target: gpu.Heap.Index, size: [2]u32, pts_ns: i64) anyerror!void {
        const e: *Exporter = @ptrCast(@alignCast(ctx));
        const sz: [2]f32 = .{ @floatFromInt(size[0]), @floatFromInt(size[1]) };
        var sc = try e.annotations.sceneAt(e.gpa, pts_ns, sz);
        defer sc.deinit();
        try e.renderer.recordOver(e.ctx, rec, cmd, &sc, target, size, .{ .scale = .{ 1, 1 } });
    }
};

/// Write `in` to `out` with the annotations burned in.
pub fn exportVideo(gpa: std.mem.Allocator, dev: *media.Device, heap: *gpu.Heap, renderer: *vector.Renderer, a: *const Annotations, in: []const u8, out: []const u8, progress: ?media.smart_render.Progress) !media.smart_render.Stats {
    var e: Exporter = .{ .gpa = gpa, .ctx = dev.ctx, .renderer = renderer, .annotations = a };
    return media.smart_render.smartRender(gpa, dev, heap, in, out, .{ .overlay = e.overlay(), .progress = progress });
}

/// An export on its own thread, from a snapshot of the annotations: its own
/// FFmpeg device, vector renderer and recorders (the device's queues are
/// internally synchronized; the heap is locked). Poll `progress` / `done`; `join`
/// collects the result.
pub const ExportJob = struct {
    gpa: std.mem.Allocator,
    ctx: *const gpu.Context,
    heap: *gpu.Heap,
    snapshot: Annotations,
    in: []u8,
    out: []u8,
    thread: std.Thread = undefined,
    /// Video packets handled / total.
    handled: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),
    finished: std.atomic.Value(bool) = .init(false),
    result: anyerror!media.smart_render.Stats = error.NotFinished,

    pub fn start(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, a: *const Annotations, in: []const u8, out: []const u8) !*ExportJob {
        const j = try gpa.create(ExportJob);
        errdefer gpa.destroy(j);
        var snapshot = try a.clone(gpa);
        errdefer snapshot.deinit();
        const in_owned = try gpa.dupe(u8, in);
        errdefer gpa.free(in_owned);
        const out_owned = try gpa.dupe(u8, out);
        errdefer gpa.free(out_owned);
        j.* = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .snapshot = snapshot, .in = in_owned, .out = out_owned };
        j.thread = try std.Thread.spawn(.{}, run, .{j});
        return j;
    }

    /// 0 … 1.
    pub fn progress(j: *const ExportJob) f32 {
        const t = j.total.load(.acquire);
        return if (t == 0) 0 else @as(f32, @floatFromInt(j.handled.load(.acquire))) / @as(f32, @floatFromInt(t));
    }

    pub fn done(j: *const ExportJob) bool {
        return j.finished.load(.acquire);
    }

    /// Wait for it, free it; its result.
    pub fn join(j: *ExportJob) anyerror!media.smart_render.Stats {
        j.thread.join();
        const r = j.result;
        j.snapshot.deinit();
        j.gpa.free(j.in);
        j.gpa.free(j.out);
        j.gpa.destroy(j);
        return r;
    }

    fn run(j: *ExportJob) void {
        j.result = j.work();
        j.finished.store(true, .release);
    }

    fn work(j: *ExportJob) !media.smart_render.Stats {
        var dev = try media.Device.init(j.ctx);
        defer dev.deinit();
        var rd = try vector.Renderer.init(j.ctx);
        defer rd.deinit(j.ctx);
        const P = struct {
            fn f(ctx: *anyopaque, done_: u64, total: u64) void {
                const job: *ExportJob = @ptrCast(@alignCast(ctx));
                job.total.store(total, .release);
                job.handled.store(done_, .release);
            }
        };
        return exportVideo(j.gpa, &dev, j.heap, &rd, &j.snapshot, j.in, j.out, .{ .ctx = j, .f = P.f });
    }
};

test "strokes: per-frame spans, undo/redo, clear, erase" {
    const gpa = std.testing.allocator;
    var a = Annotations.init(gpa);
    defer a.deinit();
    const red: Brush = .{ .color = .{ 1, 0, 0, 1 }, .width = 0.01 };
    a.begin(100, 200, red);
    try a.add(&.{ .{ .at = .{ 0.1, 0.1 } }, .{ .at = .{ 0.2, 0.2 } } });
    try a.end();
    a.begin(300, 400, red);
    try a.add(&.{.{ .at = .{ 0.5, 0.5 } }});
    try a.end();
    try std.testing.expect(a.drawnIn(150, 150));
    try std.testing.expect(!a.drawnIn(200, 299)); // t1 is exclusive
    try std.testing.expect(a.drawnIn(250, 350));
    try std.testing.expect(try a.undo());
    try std.testing.expect(!a.drawnIn(300, 399));
    try std.testing.expect(try a.redo());
    try std.testing.expect(a.drawnIn(300, 399));
    try std.testing.expectEqual(@as(usize, 1), try a.eraseNear(350, .{ 0.51, 0.5 }, 0.02, 1));
    // Erasing undoes (the stroke comes back), and redoes.
    try std.testing.expect(!a.drawnIn(300, 399));
    try std.testing.expect(try a.undo());
    try std.testing.expect(a.drawnIn(300, 399));
    try std.testing.expect(try a.redo());
    try std.testing.expect(!a.drawnIn(300, 399));
    // Clearing mid-span ends the stroke there; earlier frames keep it.
    try std.testing.expectEqual(@as(usize, 1), try a.clearAt(150));
    try std.testing.expect(a.drawnIn(100, 149));
    try std.testing.expect(!a.drawnIn(150, 1000));
    // Undone: the whole span again.
    try std.testing.expect(try a.undo());
    try std.testing.expect(a.drawnIn(150, 199));
    try std.testing.expect(try a.redo());
    try std.testing.expect(!a.drawnIn(150, 1000));
    try std.testing.expectEqual(@as(usize, 1), try a.clearAt(100)); // at its first frame: gone
    try std.testing.expect(!a.drawnIn(0, 1000));
    try std.testing.expect(try a.undo());
    try std.testing.expect(a.drawnIn(100, 149));
    try std.testing.expect(try a.redo());
    // Until deleted.
    a.begin(500, Annotations.forever, red);
    try a.add(&.{.{ .at = .{ 0.5, 0.5 } }});
    try a.end();
    try std.testing.expect(a.drawnIn(1_000_000_000_000, 1_000_000_000_001));
    _ = try a.clearAt(700);
    try std.testing.expect(a.drawnIn(600, 600) and !a.drawnIn(700, 700));
    _ = try a.clearAt(500);
    // One eraser gesture over two strokes: one undo brings both back.
    for ([_]f32{ 0.3, 0.6 }) |x| {
        a.begin(0, 10, red);
        try a.add(&.{.{ .at = .{ x, 0.5 } }});
        try a.end();
    }
    a.beginErase();
    try std.testing.expectEqual(@as(usize, 1), try a.eraseNear(5, .{ 0.3, 0.5 }, 0.02, 1));
    try std.testing.expectEqual(@as(usize, 1), try a.eraseNear(5, .{ 0.6, 0.5 }, 0.02, 1));
    a.endErase();
    try std.testing.expect(!a.drawnIn(5, 5));
    try std.testing.expect(try a.undo());
    try std.testing.expectEqual(@as(usize, 2), a.strokes.items.len);
    try std.testing.expect(a.strokes.items[0].id < a.strokes.items[1].id); // drawing order kept
    try std.testing.expect(try a.undo()); // then the strokes themselves
    try std.testing.expect(try a.undo());
    try std.testing.expect(!a.drawnIn(5, 5));
    // Pressure: one filled outline for a smooth stroke, whatever the sample count;
    // a pen resting in place (repeated samples) adds nothing.
    a.begin(0, 10, red);
    try a.add(&.{ .{ .at = .{ 0, 0 }, .pressure = 0.2 }, .{ .at = .{ 0.5, 0 }, .pressure = 1 }, .{ .at = .{ 0.5, 0 }, .pressure = 1 }, .{ .at = .{ 0.5, 0 }, .pressure = 0.9 }, .{ .at = .{ 1, 0.01 }, .pressure = 1 } });
    var sc = try a.sceneAt(gpa, 5, .{ 100, 100 });
    defer sc.deinit();
    try std.testing.expectEqual(@as(usize, 1), sc.shapes.items.len);
    try std.testing.expect(sc.shapes.items[0].fill_paint != vector.none and sc.shapes.items[0].stroke_paint == vector.none);
    // A sharp turn splits it.
    a.cancel();
    a.begin(0, 10, red);
    try a.add(&.{ .{ .at = .{ 0, 0 } }, .{ .at = .{ 0.5, 0 } }, .{ .at = .{ 0, 0.1 } } });
    var sc2 = try a.sceneAt(gpa, 5, .{ 100, 100 });
    defer sc2.deinit();
    try std.testing.expectEqual(@as(usize, 2), sc2.shapes.items.len);
}

test "export: a red stroke burned into the frames it spans, nowhere else" {
    const gpa = std.testing.allocator;
    const c = @import("c");
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var dev = try media.Device.init(ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rd = try vector.Renderer.init(ctx);
    defer rd.deinit(ctx);

    // A thick red bar across the middle on frames 12–14 (0.40 … 0.50 s).
    var a = Annotations.init(gpa);
    defer a.deinit();
    a.begin(395 * std.time.ns_per_ms, 495 * std.time.ns_per_ms, .{ .color = .{ 1, 0, 0, 1 }, .width = 0.2, .pressure = false });
    try a.add(&.{ .{ .at = .{ 0.2, 0.5 } }, .{ .at = .{ 0.8, 0.5 } } });
    try a.end();

    var buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrintSentinel(&buf, "/tmp/nurnami-annotate-test-{d}.mkv", .{std.os.linux.getpid()}, 0);
    defer _ = std.os.linux.unlink(out.ptr);
    const st = try exportVideo(gpa, &dev, &heap, &rd, &a, @import("test_media").h264_gops, out, null);
    try std.testing.expectEqual(@as(u32, 1), st.reencoded_gops);

    // Decode the result; at the middle of each frame: red exactly on frames 12–14.
    const dec = try media.Decoder.open(gpa, &dev, out);
    defer dec.close();
    var conv = media.Converter.init(gpa, ctx);
    defer conv.deinit();
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var img_id: ?gpu.ImageId = null;
    defer if (img_id) |id| ctx.resources.destroy(ctx, .image, id);
    var slot: ?gpu.Heap.Index = null;
    defer if (slot) |s| heap.release(s);
    var n: u32 = 0;
    var red_frames: u32 = 0;
    while (try dec.next()) |f| {
        defer dec.release(f);
        if (img_id == null) {
            img_id = try ctx.resources.createImage(ctx, "test: decoded", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = f.width, .height = f.height }, .usage = .{ .storage = true } });
            slot = try heap.image(ctx, .storage, ctx.resources.get(.image, img_id.?).handle, .r8g8b8a8_unorm);
        }
        const img = ctx.resources.get(.image, img_id.?);
        const cmd = try rec.begin(ctx);
        if (n == 0) img.initBarrier(cmd, gpu.Scope.compute_write);
        heap.bind(cmd);
        const sync = try conv.record(cmd, &heap, f, slot.?);
        try rec.wait(ctx, try rec.submit(ctx, &.{sync.wait}, &.{sync.signal}));
        conv.submitted(f);
        const px = try gpa.alloc(u8, f.width * f.height * 4);
        defer gpa.free(px);
        try img.readback(ctx, px);
        const mid = (f.height / 2 * f.width + f.width / 2) * 4;
        const is_red = px[mid] > 200 and px[mid + 1] < 60 and px[mid + 2] < 60;
        const frame_ms = @divTrunc(f.pts_ns, std.time.ns_per_ms);
        const want = frame_ms >= 395 and frame_ms < 495;
        try std.testing.expectEqual(want, is_red);
        red_frames += @intFromBool(is_red);
        n += 1;
        _ = c;
    }
    try std.testing.expectEqual(@as(u32, 30), n);
    try std.testing.expectEqual(@as(u32, 3), red_frames);
}

test "a pressure ramp renders as a smoothly widening stroke (no beads)" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var rd = try vector.Renderer.init(ctx);
    defer rd.deinit(ctx);
    // 60 samples left to right, pressure 0 → 1, some repeated (a resting pen).
    var a = Annotations.init(gpa);
    defer a.deinit();
    a.begin(0, 10, .{ .color = .{ 1, 1, 1, 1 }, .width = 0.25 });
    var pts: [80]Point = undefined;
    var n: usize = 0;
    for (0..60) |k| {
        const f = @as(f32, @floatFromInt(k)) / 59;
        pts[n] = .{ .at = .{ 0.1 + 0.8 * f, 0.5 }, .pressure = f };
        n += 1;
        if (k % 3 == 0) {
            pts[n] = pts[n - 1];
            n += 1;
        }
    }
    try a.add(pts[0..n]);
    const W = 128;
    var sc = try a.sceneAt(gpa, 5, .{ W, W });
    defer sc.deinit();
    const img_id = try ctx.resources.createImage(ctx, "test: ink", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = W }, .usage = .{ .storage = true } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);
    const slot = try heap.image(ctx, .storage, img.handle, img.format);
    defer heap.release(slot);
    const cmd = try rec.begin(ctx);
    img.initBarrier(cmd, gpu.Scope.compute_write);
    heap.bind(cmd);
    try rd.record(ctx, &rec, cmd, &sc, slot, .{ W, W }, .{ .scale = .{ 1, 1 } }, null);
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    var half: [W * W * 4]f16 = undefined;
    try img.readback(ctx, std.mem.sliceAsBytes(&half));
    // Thickness (summed coverage) per column across the body of the stroke.
    var prev: f32 = 0;
    for (24..104) |x| {
        var t: f32 = 0;
        for (0..W) |y| t += @floatCast(half[(y * W + x) * 4 + 3]);
        try std.testing.expect(t > 0);
        try std.testing.expect(t >= prev - 0.05); // never thinner further along
        try std.testing.expect(t <= prev + 1.0 or x == 24); // no sudden bulge
        prev = t;
    }
}

test {
    std.testing.refAllDecls(@This());
}
