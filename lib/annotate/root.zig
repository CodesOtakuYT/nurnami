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
    /// Shown on frames with t0 ≤ pts < t1 (ns).
    t0: i64,
    t1: i64,
    brush: Brush,
    points: []Point,
};

pub const Annotations = struct {
    gpa: std.mem.Allocator,
    strokes: std.ArrayList(Stroke) = .empty,
    /// Undone strokes, most recent last (a new stroke clears it).
    undone: std.ArrayList(Stroke) = .empty,
    /// The stroke being drawn (not yet committed).
    current: ?struct { t0: i64, t1: i64, brush: Brush, points: std.ArrayList(Point) } = null,
    /// Bumped on every change: displays re-render when it moves.
    version: u64 = 1,

    pub fn init(gpa: std.mem.Allocator) Annotations {
        return .{ .gpa = gpa };
    }

    pub fn deinit(a: *Annotations) void {
        for (a.strokes.items) |s| a.gpa.free(s.points);
        for (a.undone.items) |s| a.gpa.free(s.points);
        a.strokes.deinit(a.gpa);
        a.undone.deinit(a.gpa);
        if (a.current) |*c| c.points.deinit(a.gpa);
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
        try a.strokes.append(a.gpa, .{ .t0 = c.t0, .t1 = c.t1, .brush = c.brush, .points = try c.points.toOwnedSlice(a.gpa) });
        a.clearUndone();
        a.version += 1;
    }

    pub fn cancel(a: *Annotations) void {
        if (a.current) |*c| c.points.deinit(a.gpa);
        if (a.current != null) a.version += 1;
        a.current = null;
    }

    pub fn undo(a: *Annotations) !bool {
        const s = a.strokes.pop() orelse return false;
        try a.undone.append(a.gpa, s);
        a.version += 1;
        return true;
    }

    pub fn redo(a: *Annotations) !bool {
        const s = a.undone.pop() orelse return false;
        try a.strokes.append(a.gpa, s);
        a.version += 1;
        return true;
    }

    /// Remove every stroke shown at `t` (returns how many).
    pub fn clearAt(a: *Annotations, t: i64) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < a.strokes.items.len) {
            const s = a.strokes.items[i];
            if (s.t0 <= t and t < s.t1) {
                a.gpa.free(s.points);
                _ = a.strokes.orderedRemove(i);
                n += 1;
            } else i += 1;
        }
        if (n > 0) a.version += 1;
        return n;
    }

    /// Remove strokes shown at `t` passing within `radius` (frame fraction of the
    /// height; `aspect` = width / height) of `at` — the pen's eraser end.
    pub fn eraseNear(a: *Annotations, t: i64, at: [2]f32, radius: f32, aspect: f32) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < a.strokes.items.len) {
            const s = a.strokes.items[i];
            const hit = s.t0 <= t and t < s.t1 and for (s.points) |p| {
                const dx = (p.at[0] - at[0]) * aspect;
                const dy = p.at[1] - at[1];
                if (dx * dx + dy * dy <= radius * radius) break true;
            } else false;
            if (hit) {
                a.gpa.free(s.points);
                _ = a.strokes.orderedRemove(i);
                n += 1;
            } else i += 1;
        }
        if (n > 0) a.version += 1;
        return n;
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
        for (a.strokes.items) |s| if (s.t0 <= t and t < s.t1) try addStroke(&sc, gpa, s.brush, s.points, size);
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
            b.strokes.append(gpa, copy) catch |e| {
                gpa.free(copy.points);
                return e;
            };
        }
        return b;
    }

    fn clearUndone(a: *Annotations) void {
        for (a.undone.items) |s| a.gpa.free(s.points);
        a.undone.clearRetainingCapacity();
    }
};

/// A stroke as vector shapes in pixels. With pressure, width varies along it:
/// consecutive samples become round-capped segments of their mean width (the caps
/// join them smoothly); without, one polyline.
fn addStroke(sc: *vector.Scene, gpa: std.mem.Allocator, b: Brush, pts: []const Point, size: [2]f32) !void {
    if (pts.len == 0) return;
    const full = b.width * size[1];
    const px = struct {
        fn f(p: Point, sz: [2]f32) [2]f32 {
            return .{ p.at[0] * sz[0], p.at[1] * sz[1] };
        }
    }.f;
    if (!b.pressure) {
        const line = try gpa.alloc([2]f32, pts.len);
        defer gpa.free(line);
        for (pts, line) |p, *q| q.* = px(p, size);
        return sc.stroke(line, .{ .width = full, .color = b.color });
    }
    const widthAt = struct {
        fn f(fw: f32, pr: f32) f32 {
            return fw * (0.25 + 0.75 * std.math.clamp(pr, 0, 1));
        }
    }.f;
    if (pts.len == 1) return sc.stroke(&.{px(pts[0], size)}, .{ .width = widthAt(full, pts[0].pressure), .color = b.color });
    for (pts[0 .. pts.len - 1], pts[1..]) |p, q| {
        try sc.stroke(&.{ px(p, size), px(q, size) }, .{ .width = widthAt(full, 0.5 * (p.pressure + q.pressure)), .color = b.color });
    }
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
        j.* = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .snapshot = try a.clone(gpa), .in = try gpa.dupe(u8, in), .out = try gpa.dupe(u8, out) };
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
    try std.testing.expectEqual(@as(usize, 1), a.eraseNear(350, .{ 0.51, 0.5 }, 0.02, 1));
    try std.testing.expectEqual(@as(usize, 1), a.clearAt(150));
    try std.testing.expect(!a.drawnIn(0, 1000));
    // Pressure: one round-capped segment per sample pair.
    a.begin(0, 10, red);
    try a.add(&.{ .{ .at = .{ 0, 0 }, .pressure = 0.2 }, .{ .at = .{ 0.5, 0 }, .pressure = 1 }, .{ .at = .{ 1, 0 }, .pressure = 1 } });
    var sc = try a.sceneAt(gpa, 5, .{ 100, 100 });
    defer sc.deinit();
    try std.testing.expectEqual(@as(usize, 2), sc.shapes.items.len);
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
