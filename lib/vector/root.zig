//! L2 — vector graphics: SVG and Lottie documents drawn by our GPU path renderer.
//!
//!   Doc       a loaded document (ThorVG's scene model and animation evaluator,
//!             through tvg_glue): size, frames, `setFrame`.
//!   Scene     one frame as GPU-ready arrays: shapes (transform, paints, stroke),
//!             their points and curves, paints and gradient stops. Built by walking
//!             the document — parsing/marshaling only; no geometry math on the CPU.
//!   Renderer  records the frame into a storage image (linear, premultiplied):
//!             bounds (per shape), flatten (per curve), measure (per shape: arc
//!             lengths for trims), raster (per 16×16 tile: segments culled through
//!             shared memory — crossing ones listed, left ones folded into a
//!             per-row winding backdrop — then per pixel: exact area coverage for
//!             fills, distance coverage for strokes, gradients, "over" in
//!             registers). See shaders/.
//!
//! Not yet: clip paths / masks / mattes, blend modes, dashes, exact stroke joins
//! and caps (strokes are distance-based: round joins and caps).
const std = @import("std");
const gpu = @import("gpu");
const c = @import("c");
const spirv = @import("spirv");
const vk = gpu.vk;

pub const Doc = struct {
    handle: *c.nvv_doc,

    pub const Kind = enum { svg, lottie };

    /// Parse `bytes` (copied).
    pub fn load(bytes: []const u8, kind: Kind) !Doc {
        const h = c.nvv_load(bytes.ptr, bytes.len, switch (kind) {
            .svg => "svg",
            .lottie => "lottie",
        }) orelse return error.InvalidDocument;
        return .{ .handle = h };
    }

    pub fn deinit(d: Doc) void {
        c.nvv_free(d.handle);
    }

    /// Intrinsic size (document units).
    pub fn size(d: Doc) [2]f32 {
        var w: f32 = 0;
        var h: f32 = 0;
        c.nvv_size(d.handle, &w, &h);
        return .{ w, h };
    }

    /// Frames (Lottie; 0 for static documents) and duration in seconds.
    pub fn frames(d: Doc) f32 {
        return c.nvv_frames(d.handle);
    }
    pub fn duration(d: Doc) f32 {
        return c.nvv_duration(d.handle);
    }

    pub fn setFrame(d: Doc, frame: f32) !void {
        if (c.nvv_set_frame(d.handle, frame) != 0) return error.Frame;
    }

    /// The current frame as GPU-ready arrays.
    pub fn scene(d: Doc, gpa: std.mem.Allocator) !Scene {
        var s: Scene = .{ .gpa = gpa };
        errdefer s.deinit();
        var ctx: Collect = .{ .s = &s };
        c.nvv_walk(d.handle, &Collect.sink, &ctx);
        if (ctx.failed) |e| return e;
        std.debug.assert(s.depth == 0); // balanced
        return s;
    }
};

// GPU structs: field order and scalar layout match shaders/vector_common.glsl.
pub const Shape = extern struct {
    m: [6]f32,
    pt_start: u32,
    pt_count: u32,
    curve_start: u32,
    curve_count: u32,
    /// Reserved segment range (worst case); the GPU flattens adaptively into it and
    /// reports the count used in ShapeOut.
    seg_start: u32,
    seg_cap: u32,
    fill_paint: u32,
    stroke_paint: u32,
    fill_rule: u32,
    stroke_width: f32,
    opacity: f32,
    /// Leading curves a stroke follows (the rest close open subpaths for the fill).
    stroke_curves: u32,
    /// Stroke trim (fractions of length; per subpath when trim_each ≠ 0).
    trim_begin: f32,
    trim_end: f32,
    trim_each: u32,
    /// 0 butt / miter, 1 round, 2 square / bevel.
    cap: u32,
    join: u32,
    miter_limit: f32,
    /// Dash pattern in `Scene.dashes` (shape units, on/off alternating); 0 = solid.
    dash_start: u32,
    dash_count: u32,
    dash_offset: f32,
    /// Stroke outline edges (vector_stroke.comp) reserved in the segment buffer,
    /// laid out per record.
    out_start: u32,
    out_cap: u32,
};
const ShapeOut = extern struct { bbox: [4]f32, inv: [6]f32, stroke_half: f32, seg_count: u32, stroke_segs: u32, out_count: u32 };
pub const Curve = extern struct { shape: u32, kind: u32, p: u32, seg: u32 };
pub const Paint = extern struct {
    kind: u32,
    spread: u32,
    color: [4]f32,
    g: [6]f32,
    m: [6]f32,
    stop_start: u32,
    stop_count: u32,
};
pub const Stop = extern struct { color: [4]f32, offset: f32 };

/// What the raster does, in paint order: draw a shape, or a layer operation
/// (see tvg_glue.h): `arg` is the shape index, the mask method or the blend mode.
pub const Op = extern struct { kind: u32, arg: u32, opacity: f32 };
pub const op_draw: u32 = 0;
/// Nesting the raster's per-pixel stack holds (layers + masks).
pub const max_depth = 8;

pub const none: u32 = std.math.maxInt(u32);
/// Adaptive flattening (vector_common.glsl: cubicSegments): the tolerance and the
/// cap, mirrored here for the CPU's per-record reservation bound.
pub const max_cubic_segments = 128;
const flatten_tolerance = 0.05;

/// One frame of a document, ready to upload.
pub const Scene = struct {
    gpa: std.mem.Allocator,
    shapes: std.ArrayList(Shape) = .empty,
    points: std.ArrayList([2]f32) = .empty,
    curves: std.ArrayList(Curve) = .empty,
    paints: std.ArrayList(Paint) = .empty,
    stops: std.ArrayList(Stop) = .empty,
    dashes: std.ArrayList(f32) = .empty,
    ops: std.ArrayList(Op) = .empty,
    /// Per curve: the larger second difference of its control points in shape
    /// space (0 for lines) — Wang's M before the transform (record bounds the
    /// GPU's segment count with it).
    curve_m: std.ArrayList(f32) = .empty,
    /// Per curve: its control polygon's length in shape space (bounds the arc
    /// length, for dash reservations).
    curve_len: std.ArrayList(f32) = .empty,
    depth: u32 = 0,

    pub fn deinit(s: *Scene) void {
        s.shapes.deinit(s.gpa);
        s.points.deinit(s.gpa);
        s.curves.deinit(s.gpa);
        s.paints.deinit(s.gpa);
        s.stops.deinit(s.gpa);
        s.dashes.deinit(s.gpa);
        s.ops.deinit(s.gpa);
        s.curve_m.deinit(s.gpa);
        s.curve_len.deinit(s.gpa);
    }

    /// An empty scene to build with `stroke` (drawings, annotations).
    pub fn init(gpa: std.mem.Allocator) Scene {
        return .{ .gpa = gpa };
    }

    pub const Cap = enum(u8) { butt = 0, round = 1, square = 2 };
    pub const Join = enum(u8) { miter = 0, round = 1, bevel = 2 };
    pub const StrokeStyle = struct {
        width: f32,
        /// sRGB, straight alpha (0..1).
        color: [4]f32,
        cap: Cap = .round,
        join: Join = .round,
    };

    /// A stroked polyline through `points` (document units), drawn after what's
    /// already in the scene. A single point draws a dot (round/square caps).
    pub fn stroke(s: *Scene, points: []const [2]f32, style: StrokeStyle) !void {
        if (points.len == 0) return;
        const pts = try s.gpa.alloc([2]f32, @max(2, points.len));
        defer s.gpa.free(pts);
        const cmds = try s.gpa.alloc(u8, pts.len);
        defer s.gpa.free(cmds);
        @memcpy(pts[0..points.len], points);
        if (points.len == 1) pts[1] = points[0]; // a dot: a zero-length segment, capped
        cmds[0] = 1; // move
        @memset(cmds[1..], 2); // lines
        var sh: c.nvv_shape = std.mem.zeroes(c.nvv_shape);
        sh.m = .{ 1, 0, 0, 1, 0, 0 };
        sh.opacity = 1;
        sh.stroke_width = style.width;
        sh.stroke.kind = c.NVV_PAINT_SOLID;
        for (0..4) |k| sh.stroke.rgba[k] = @intFromFloat(@round(std.math.clamp(style.color[k], 0, 1) * 255));
        sh.stroke.m = .{ 1, 0, 0, 1, 0, 0 };
        sh.cap = @intFromEnum(style.cap);
        sh.join = @intFromEnum(style.join);
        sh.miter_limit = 4;
        sh.trim_end = 1;
        sh.cmds = cmds.ptr;
        sh.n_cmds = @intCast(cmds.len);
        sh.pts = @ptrCast(pts.ptr);
        sh.n_pts = @intCast(pts.len);
        const i: u32 = @intCast(s.shapes.items.len);
        try s.addShape(&sh);
        try s.ops.append(s.gpa, .{ .kind = op_draw, .arg = i, .opacity = 1 });
    }

    /// A filled closed polygon through `points` (document units), nonzero, drawn
    /// after what's already in the scene.
    pub fn fill(s: *Scene, points: []const [2]f32, color: [4]f32) !void {
        if (points.len < 3) return;
        const cmds = try s.gpa.alloc(u8, points.len + 1);
        defer s.gpa.free(cmds);
        cmds[0] = 1; // move
        @memset(cmds[1..points.len], 2); // lines
        cmds[points.len] = 0; // close
        var sh: c.nvv_shape = std.mem.zeroes(c.nvv_shape);
        sh.m = .{ 1, 0, 0, 1, 0, 0 };
        sh.opacity = 1;
        sh.fill.kind = c.NVV_PAINT_SOLID;
        for (0..4) |k| sh.fill.rgba[k] = @intFromFloat(@round(std.math.clamp(color[k], 0, 1) * 255));
        sh.fill.m = .{ 1, 0, 0, 1, 0, 0 };
        sh.trim_end = 1;
        sh.cmds = cmds.ptr;
        sh.n_cmds = @intCast(cmds.len);
        sh.pts = @ptrCast(points.ptr);
        sh.n_pts = @intCast(points.len);
        const i: u32 = @intCast(s.shapes.items.len);
        try s.addShape(&sh);
        try s.ops.append(s.gpa, .{ .kind = op_draw, .arg = i, .opacity = 1 });
    }

    /// A filled path (nonzero): `cmds` 1 move (1 point), 2 line (1), 3 cubic (2
    /// controls, the end), 0 close; `pts` in document units — e.g. glyph outlines
    /// (text.Outline). Drawn after what's already in the scene.
    pub fn path(s: *Scene, cmds: []const u8, pts: []const [2]f32, color: [4]f32) !void {
        if (cmds.len == 0) return;
        var sh: c.nvv_shape = std.mem.zeroes(c.nvv_shape);
        sh.m = .{ 1, 0, 0, 1, 0, 0 };
        sh.opacity = 1;
        sh.fill.kind = c.NVV_PAINT_SOLID;
        for (0..4) |k| sh.fill.rgba[k] = @intFromFloat(@round(std.math.clamp(color[k], 0, 1) * 255));
        sh.fill.m = .{ 1, 0, 0, 1, 0, 0 };
        sh.trim_end = 1;
        sh.cmds = cmds.ptr;
        sh.n_cmds = @intCast(cmds.len);
        sh.pts = @ptrCast(pts.ptr);
        sh.n_pts = @intCast(pts.len);
        const i: u32 = @intCast(s.shapes.items.len);
        try s.addShape(&sh);
        try s.ops.append(s.gpa, .{ .kind = op_draw, .arg = i, .opacity = 1 });
    }

    fn addPaint(s: *Scene, p: c.nvv_paint, opacity_rgba: bool) !u32 {
        _ = opacity_rgba;
        if (p.kind == c.NVV_PAINT_NONE) return none;
        const start: u32 = @intCast(s.stops.items.len);
        if (p.n_stops > 0) for (p.stops[0..p.n_stops]) |st| try s.stops.append(s.gpa, .{ .color = rgba(st.r, st.g, st.b, st.a), .offset = st.offset });
        try s.paints.append(s.gpa, .{
            .kind = p.kind,
            .spread = p.spread,
            .color = rgba(p.rgba[0], p.rgba[1], p.rgba[2], p.rgba[3]),
            .g = p.geom,
            .m = p.m,
            .stop_start = start,
            .stop_count = p.n_stops,
        });
        return @intCast(s.paints.items.len - 1);
    }

    fn rgba(r: u8, g: u8, b: u8, a: u8) [4]f32 {
        return .{ @as(f32, @floatFromInt(r)) / 255, @as(f32, @floatFromInt(g)) / 255, @as(f32, @floatFromInt(b)) / 255, @as(f32, @floatFromInt(a)) / 255 };
    }

    /// Path commands → points + curves (lines and cubics; closes add a line back).
    fn addShape(s: *Scene, sh: *const c.nvv_shape) !void {
        const shape_index: u32 = @intCast(s.shapes.items.len);
        const pt_start: u32 = @intCast(s.points.items.len);
        const curve_start: u32 = @intCast(s.curves.items.len);
        const pts: [*]const [2]f32 = @ptrCast(sh.pts);
        var pi: usize = 0;
        var start: ?u32 = null; // subpath start point index
        var cur: ?u32 = null;
        // Open subpaths: (end, start) point pairs the *fill* closes after all strokes.
        var closes: std.ArrayList([2]u32) = .empty;
        defer closes.deinit(s.gpa);
        for (sh.cmds[0..sh.n_cmds]) |cmd| switch (cmd) {
            1 => { // move (ends an open subpath: the fill closes it)
                if (cur != null and start != null and cur.? != start.?) try closes.append(s.gpa, .{ cur.?, start.? });
                try s.points.append(s.gpa, pts[pi]);
                pi += 1;
                cur = @intCast(s.points.items.len - 1);
                start = cur;
            },
            2 => { // line
                try s.points.append(s.gpa, pts[pi]);
                pi += 1;
                if (cur) |p0| try s.addCurve(shape_index, 1, p0);
                cur = @intCast(s.points.items.len - 1);
            },
            3 => { // cubic
                for (0..3) |k| try s.points.append(s.gpa, pts[pi + k]);
                pi += 3;
                if (cur) |p0| {
                    // Cubics read 4 consecutive points: make p0 adjacent to its controls.
                    if (p0 != s.points.items.len - 4) {
                        try s.points.insert(s.gpa, s.points.items.len - 3, s.points.items[p0]);
                    }
                    try s.addCurve(shape_index, 3, @intCast(s.points.items.len - 4));
                }
                cur = @intCast(s.points.items.len - 1);
            },
            0 => if (cur != null and start != null) { // close: line back to the start
                try s.points.append(s.gpa, s.points.items[cur.?]);
                try s.points.append(s.gpa, s.points.items[start.?]);
                try s.addCurve(shape_index, 1, @intCast(s.points.items.len - 2));
                cur = start;
            },
            else => {},
        };
        if (cur != null and start != null and cur.? != start.?) try closes.append(s.gpa, .{ cur.?, start.? });
        // Fills close every subpath implicitly (winding needs closed loops); strokes
        // must not follow those edges, so they come last.
        const stroke_curves: u32 = @as(u32, @intCast(s.curves.items.len)) - curve_start;
        for (closes.items) |cl| {
            try s.points.append(s.gpa, s.points.items[cl[0]]);
            try s.points.append(s.gpa, s.points.items[cl[1]]);
            try s.addCurve(shape_index, 1, @intCast(s.points.items.len - 2));
        }
        try s.shapes.append(s.gpa, .{
            .m = sh.m,
            .pt_start = pt_start,
            .pt_count = @as(u32, @intCast(s.points.items.len)) - pt_start,
            .curve_start = curve_start,
            .curve_count = @as(u32, @intCast(s.curves.items.len)) - curve_start,
            .seg_start = 0, // laid out per record (Renderer.layout)
            .seg_cap = 0,
            .fill_paint = try s.addPaint(sh.fill, false),
            .stroke_paint = if (sh.stroke_width > 0) try s.addPaint(sh.stroke, false) else none,
            .fill_rule = sh.fill_rule,
            .stroke_width = sh.stroke_width,
            .opacity = sh.opacity,
            .stroke_curves = stroke_curves,
            .trim_begin = sh.trim_begin,
            .trim_end = sh.trim_end,
            .trim_each = sh.trim_each,
            .cap = sh.cap,
            .join = sh.join,
            .miter_limit = if (sh.miter_limit > 0) sh.miter_limit else 4,
            .dash_start = @intCast(s.dashes.items.len),
            .dash_count = sh.n_dash,
            .dash_offset = sh.dash_offset,
            .out_start = 0,
            .out_cap = 0,
        });
        if (sh.n_dash > 0) try s.dashes.appendSlice(s.gpa, sh.dash[0..sh.n_dash]);
    }

    fn addCurve(s: *Scene, shape: u32, kind: u32, p: u32) !void {
        try s.curves.append(s.gpa, .{ .shape = shape, .kind = kind, .p = p, .seg = 0 });
        var m: f32 = 0;
        if (kind == 3) {
            const q = s.points.items[p..][0..4];
            for (0..2) |k| {
                const dx = q[k][0] - 2 * q[k + 1][0] + q[k + 2][0];
                const dy = q[k][1] - 2 * q[k + 1][1] + q[k + 2][1];
                m = @max(m, @sqrt(dx * dx + dy * dy));
            }
        }
        try s.curve_m.append(s.gpa, m);
        var len: f32 = 0;
        const q = s.points.items[p..][0..if (kind == 3) 4 else 2];
        for (q[0 .. q.len - 1], q[1..]) |a, b| len += @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
        try s.curve_len.append(s.gpa, len);
    }
};

const Collect = struct {
    s: *Scene,
    failed: ?anyerror = null,

    const sink: c.nvv_sink = .{ .shape = shape, .op = op };

    fn shape(ctx: ?*anyopaque, sh: [*c]const c.nvv_shape) callconv(.c) void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        const i: u32 = @intCast(self.s.shapes.items.len);
        self.s.addShape(sh) catch |e| {
            self.failed = e;
            return;
        };
        self.s.ops.append(self.s.gpa, .{ .kind = op_draw, .arg = i, .opacity = 1 }) catch |e| {
            self.failed = e;
        };
    }

    fn op(ctx: ?*anyopaque, kind: u32, arg: u32, opacity: f32) callconv(.c) void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        const s = self.s;
        switch (kind) {
            c.NVV_BEGIN_LAYER, c.NVV_BEGIN_MASK => {
                s.depth += 1;
                // Deeper than the raster's stack: refuse rather than render it wrong.
                if (s.depth > max_depth) self.failed = error.NestingTooDeep;
            },
            c.NVV_APPLY_MASK, c.NVV_END_LAYER => s.depth -= 1,
            else => {},
        }
        s.ops.append(s.gpa, .{ .kind = kind, .arg = arg, .opacity = opacity }) catch |e| {
            self.failed = e;
        };
    }
};

/// Records vector scenes into images on one device.
pub const Renderer = struct {
    bounds: gpu.Shader.Ref,
    bin: gpu.Shader.Ref,
    flatten: gpu.Shader.Ref,
    measure: gpu.Shader.Ref,
    stroke: gpu.Shader.Ref,
    raster: gpu.Shader.Ref,
    /// GPU-only working memory of the passes (ShapeOut, segments, segment meta,
    /// tile bins), device local; grows to the largest scene recorded. An outgrown
    /// buffer goes to ctx.retire until its last submission completes.
    scratch: ?gpu.Resources.BufferId = null,
    scratch_size: u64 = 0,
    /// The last submission that used `scratch`: its recorder's timeline and value.
    scratch_used: ?struct { timeline: *const gpu.Timeline, value: u64 } = null,

    pub fn init(ctx: *const gpu.Context) !Renderer {
        return .{
            .bounds = try gpu.Shader.create(ctx, spirv.@"vector_bounds.comp"),
            .bin = try gpu.Shader.create(ctx, spirv.@"vector_bin.comp"),
            .flatten = try gpu.Shader.create(ctx, spirv.@"vector_flatten.comp"),
            .measure = try gpu.Shader.create(ctx, spirv.@"vector_measure.comp"),
            .stroke = try gpu.Shader.create(ctx, spirv.@"vector_stroke.comp"),
            .raster = try gpu.Shader.create(ctx, spirv.@"vector_raster.comp"),
        };
    }

    /// After the GPU is done with every recorded submission (device idle).
    pub fn deinit(r: *Renderer, ctx: *const gpu.Context) void {
        if (r.scratch) |id| ctx.resources.destroy(ctx, .buffer, id);
        gpu.Shader.destroy(ctx, r.bounds);
        gpu.Shader.destroy(ctx, r.bin);
        gpu.Shader.destroy(ctx, r.flatten);
        gpu.Shader.destroy(ctx, r.measure);
        gpu.Shader.destroy(ctx, r.stroke);
        gpu.Shader.destroy(ctx, r.raster);
    }

    /// Upper bound on the outline edges vector_stroke.comp writes for `sh`: per kept
    /// piece a box (4 edges, a round cap's half turn each instead of 1) and a join
    /// (≤ a half turn + 2); pieces: every stroke segment, twice when a trim wraps,
    /// plus every dash that can start along the (bounded) length.
    fn strokeOutlineBound(s: *const Scene, sh: Shape, view: View, stroke_segs: u64, len_px: f32) u64 {
        const det = (sh.m[0] * view.scale[0]) * (sh.m[3] * view.scale[1]) - (sh.m[2] * view.scale[0]) * (sh.m[1] * view.scale[1]);
        const hw = 0.5 * sh.stroke_width * @sqrt(@abs(det));
        if (hw <= 0) return 0;
        const x = std.math.clamp(1.0 - flatten_tolerance / @max(hw, 1e-6), -1.0, 1.0);
        const r: u64 = @min(32, @as(u64, @intFromFloat(@ceil(std.math.pi / (2.0 * std.math.acos(x)))))) + 1;
        const per_piece = 6 + 3 * r;
        var pieces = stroke_segs * 2;
        if (sh.dash_count > 0) {
            var period: f32 = 0;
            for (s.dashes.items[sh.dash_start..][0..sh.dash_count]) |d| period += d;
            period *= hw / @max(0.5 * sh.stroke_width, 1e-6);
            const on: u64 = (sh.dash_count + 1) / 2;
            const cycles: u64 = if (period > 1e-3) @intFromFloat(@min(1e7, @ceil(len_px / period))) else 0;
            pieces += 2 * on * (cycles + 2 * stroke_segs);
        }
        return pieces * per_piece;
    }

    /// The scratch buffer's address, at least `need` bytes, ready for this
    /// command buffer's writes: a reused buffer's previous readers (an earlier
    /// record, same queue) finish first; an outgrown one retires until the GPU
    /// passes its last use.
    fn scratchFor(r: *Renderer, ctx: *const gpu.Context, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, need: u64) !u64 {
        const value = rec.open orelse return error.NoOpenCommandBuffer;
        if (r.scratch == null or r.scratch_size < need) {
            if (r.scratch) |old| {
                const used = r.scratch_used.?;
                ctx.retire.after(used.timeline, used.value, .{ .buffer = old });
            }
            const size = try std.math.ceilPowerOfTwo(u64, @max(need, 1 << 20));
            r.scratch = try ctx.resources.createDeviceBuffer(ctx, "vector: scratch", size);
            r.scratch_size = size;
        } else {
            // Same buffer as an earlier record: everything it did to the scratch
            // (bin clear, compute reads/writes) comes before this record's.
            const scratch_use: gpu.Scope = .{
                .stage = .{ .compute_shader = true, .clear = true },
                .access = .{ .shader_storage_read = true, .shader_storage_write = true, .transfer_write = true },
            };
            gpu.barrier(cmd, scratch_use, scratch_use);
        }
        r.scratch_used = .{ .timeline = &rec.timeline, .value = value };
        return ctx.resources.get(.buffer, r.scratch.?).address;
    }

    /// Document → pixel mapping: scale then offset.
    pub const View = struct { scale: [2]f32, offset: [2]f32 = .{ 0, 0 } };

    /// The view that fits a `doc_size` document into `size` pixels, centered.
    pub fn fit(doc_size: [2]f32, size: [2]u32) View {
        const w: f32 = @floatFromInt(size[0]);
        const h: f32 = @floatFromInt(size[1]);
        const k = if (doc_size[0] > 0 and doc_size[1] > 0) @min(w / doc_size[0], h / doc_size[1]) else 1;
        return .{ .scale = .{ k, k }, .offset = .{ (w - doc_size[0] * k) / 2, (h - doc_size[1] * k) / 2 } };
    }

    /// Record `scene` into the storage image at heap slot `target` (`size` pixels,
    /// rgba16f; every pixel written). The heap must be bound. Data goes through the
    /// recorder's upload ring (valid for this submission).
    pub fn record(r: *Renderer, ctx: *const gpu.Context, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, s: *const Scene, target: gpu.Heap.Index, size: [2]u32, view: View, tint: ?[4]f32) !void {
        return r.recordMode(ctx, rec, cmd, s, target, size, view, tint, .replace);
    }

    /// Draw `scene` over what the storage image at `target` already holds — opaque,
    /// gamma-encoded R'G'B' (a decoded video frame, unorm) — and write it back
    /// encoded (the scene composites in that encoding, as SVG specifies). For
    /// burning drawings into frames.
    pub fn recordOver(r: *Renderer, ctx: *const gpu.Context, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, s: *const Scene, target: gpu.Heap.Index, size: [2]u32, view: View) !void {
        return r.recordMode(ctx, rec, cmd, s, target, size, view, null, .over_encoded);
    }

    const Mode = enum(u32) { replace = 0, over_encoded = 1 };

    fn recordMode(r: *Renderer, ctx: *const gpu.Context, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, s: *const Scene, target: gpu.Heap.Index, size: [2]u32, view: View, tint: ?[4]f32, mode: Mode) !void {
        const Up = struct {
            fn bytes(rc: *gpu.Recorder, cx: *const gpu.Context, data: []const u8) !u64 {
                const chunk = try rc.upload(cx, @max(16, data.len), 16);
                @memcpy(chunk.mapped[0..data.len], data);
                return chunk.address;
            }
        };
        // Shapes, with each one's segment range laid out for this view: an upper
        // bound on what the GPU's adaptive flattening emits (Wang's M is linear in
        // the control points, so the transform's norm bounds it in pixels).
        const shapes_chunk = try rec.upload(ctx, @max(16, s.shapes.items.len * @sizeOf(Shape)), 16);
        const shapes_up: []Shape = @alignCast(std.mem.bytesAsSlice(Shape, shapes_chunk.mapped[0 .. s.shapes.items.len * @sizeOf(Shape)]));
        var n_segs: u64 = 0;
        for (s.shapes.items, shapes_up) |sh, *up| {
            up.* = sh;
            const a = [4]f32{ sh.m[0] * view.scale[0], sh.m[1] * view.scale[1], sh.m[2] * view.scale[0], sh.m[3] * view.scale[1] };
            const norm = @sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2] + a[3] * a[3]); // Frobenius ≥ operator norm
            var cap: u64 = 0;
            var stroke_cap: u64 = 0;
            var stroke_len: f32 = 0;
            for (s.curves.items[sh.curve_start..][0..sh.curve_count], s.curve_m.items[sh.curve_start..][0..sh.curve_count], s.curve_len.items[sh.curve_start..][0..sh.curve_count], 0..) |cv, m, len, k| {
                // +1: float rounding at a ceil() boundary on the GPU side.
                const segs_k: u64 = if (cv.kind == 3) @min(max_cubic_segments, @as(u64, @intFromFloat(@ceil(@sqrt(0.75 * m * norm / flatten_tolerance)))) + 1) else 1;
                cap += segs_k;
                if (k < sh.stroke_curves) {
                    stroke_cap += segs_k;
                    stroke_len += len;
                }
            }
            up.seg_start = @intCast(n_segs);
            up.seg_cap = @intCast(cap);
            n_segs += cap;
            up.out_cap = @intCast(if (sh.stroke_paint != none) strokeOutlineBound(s, sh, view, stroke_cap, stroke_len * norm) else 0);
        }
        // Stroke outlines go after every shape's flattened segments.
        var n_out: u64 = 0;
        for (shapes_up) |*up| {
            up.out_start = @intCast(n_segs + n_out);
            n_out += up.out_cap;
        }
        const shapes = shapes_chunk.address;
        const points = try Up.bytes(rec, ctx, std.mem.sliceAsBytes(s.points.items));
        const curves = try Up.bytes(rec, ctx, std.mem.sliceAsBytes(s.curves.items));
        const paints = try Up.bytes(rec, ctx, std.mem.sliceAsBytes(s.paints.items));
        const stops = try Up.bytes(rec, ctx, std.mem.sliceAsBytes(s.stops.items));
        const dashes = try Up.bytes(rec, ctx, std.mem.sliceAsBytes(s.dashes.items));
        const ops = try Up.bytes(rec, ctx, std.mem.sliceAsBytes(s.ops.items));
        // GPU-written scratch: ShapeOut | segments (vec4) | meta (5 × 4 bytes).
        const outs_size = std.mem.alignForward(u64, @max(16, s.shapes.items.len * @sizeOf(ShapeOut)), 256);
        const segs_size = std.mem.alignForward(u64, @max(16, (n_segs + n_out) * 16), 256);
        const meta_size = std.mem.alignForward(u64, @max(16, n_segs * 20), 256);
        const n_words: u32 = @intCast(@max(1, (s.ops.items.len + 31) / 32));
        const n_tiles: u64 = @as(u64, (size[0] + 15) / 16) * ((size[1] + 15) / 16);
        const bins_size = std.mem.alignForward(u64, (1 + n_tiles) * n_words * 4, 256);
        const base = try r.scratchFor(ctx, rec, cmd, outs_size + segs_size + meta_size + bins_size);
        const outs = base;
        const segs = base + outs_size;
        const meta = base + outs_size + segs_size;
        const bins_offset = outs_size + segs_size + meta_size;
        const bins = base + bins_offset;
        const Push = extern struct {
            shapes: u64,
            outs: u64,
            curves: u64,
            points: u64,
            segs: u64,
            paints: u64,
            stops: u64,
            meta: u64,
            dashes: u64,
            ops: u64,
            bins: u64,
            n_shapes: u32,
            n_ops: u32,
            n_curves: u32,
            n_words: u32,
            view_scale: [2]f32,
            view_offset: [2]f32,
            target: u32,
            size: [2]u32,
            tint: [4]f32,
            mode: u32,
        };
        const push: Push = .{
            .shapes = shapes,
            .outs = outs,
            .curves = curves,
            .points = points,
            .segs = segs,
            .paints = paints,
            .stops = stops,
            .meta = meta,
            .dashes = dashes,
            .ops = ops,
            .bins = bins,
            .n_words = n_words,
            .n_ops = @intCast(s.ops.items.len),
            .n_shapes = @intCast(s.shapes.items.len),
            .n_curves = @intCast(s.curves.items.len),
            .view_scale = view.scale,
            .view_offset = view.offset,
            .target = target.slot(),
            .size = size,
            .tint = tint orelse .{ 0, 0, 0, 0 },
            .mode = @intFromEnum(mode),
        };
        const n_shapes: u32 = @intCast(s.shapes.items.len);
        const n_curves: u32 = @intCast(s.curves.items.len);
        // Bins start empty (the bin pass ORs bits in).
        const scratch_buf, const scratch_off = gpu.Arena.bufferOf(ctx.resources.get(.buffer, r.scratch.?).range_);
        cmd.fillBuffer(scratch_buf, scratch_off + bins_offset, bins_size, 0);
        gpu.barrier(cmd, gpu.Scope.transfer_write, gpu.Scope.compute_write);
        gpu.Shader.bindCompute(cmd, r.bounds);
        gpu.Heap.push(cmd, &push);
        cmd.dispatch((n_shapes + 63) / 64, 1, 1);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_read); // bboxes, curve offsets
        gpu.Shader.bindCompute(cmd, r.bin);
        gpu.Heap.push(cmd, &push);
        cmd.dispatch((@as(u32, @intCast(s.ops.items.len)) + 63) / 64, 1, 1);
        gpu.Shader.bindCompute(cmd, r.flatten);
        gpu.Heap.push(cmd, &push);
        cmd.dispatch((n_curves + 63) / 64, 1, 1);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_read);
        gpu.Shader.bindCompute(cmd, r.measure);
        gpu.Heap.push(cmd, &push);
        cmd.dispatch((n_shapes + 63) / 64, 1, 1);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_read);
        gpu.Shader.bindCompute(cmd, r.stroke);
        gpu.Heap.push(cmd, &push);
        cmd.dispatch((n_shapes + 63) / 64, 1, 1);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_read);
        gpu.Shader.bindCompute(cmd, r.raster);
        gpu.Heap.push(cmd, &push);
        cmd.dispatch((size[0] + 15) / 16, (size[1] + 15) / 16, 1);
    }
};

/// A document drawn into its own image, for compositing (UI elements): re-rendered
/// only when the pixel size, the frame, or the tint changes. Sample it with
/// `sampled` (rgba16f, linear premultiplied).
pub const Picture = struct {
    /// What it shows: a document (SVG / Lottie), or a scene the app builds and
    /// re-versions (drawings) in a `scene_size` document space.
    source: union(enum) {
        doc: Doc,
        scene: struct { s: ?*const Scene = null, version: u64 = 0, size: [2]f32 },
    },
    /// The scene version last rendered.
    rendered_version: u64 = std.math.maxInt(u64),
    gpa: std.mem.Allocator,
    image: ?gpu.ImageId = null,
    storage: ?gpu.Heap.Index = null,
    sampled: ?gpu.Heap.Index = null,
    size: [2]u32 = .{ 0, 0 },
    frame: f32 = -1,
    tint: ?[4]f32 = null,

    pub fn init(gpa: std.mem.Allocator, bytes: []const u8, kind: Doc.Kind) !Picture {
        return .{ .source = .{ .doc = try Doc.load(bytes, kind) }, .gpa = gpa };
    }

    /// A picture of app-built scenes in a `size` document space (e.g. a video
    /// frame's pixels); set what it shows with `setScene`.
    pub fn initScene(gpa: std.mem.Allocator, size: [2]f32) Picture {
        return .{ .source = .{ .scene = .{ .size = size } }, .gpa = gpa };
    }

    /// Show `s` (valid until the next `update` returns); a new `version` re-renders.
    pub fn setScene(p: *Picture, s: ?*const Scene, version: u64, size: [2]f32) void {
        p.source.scene = .{ .s = s, .version = version, .size = size };
    }

    /// Document size (units the picture is laid out by).
    pub fn docSize(p: *const Picture) [2]f32 {
        return switch (p.source) {
            .doc => |d| d.size(),
            .scene => |sc| sc.size,
        };
    }

    /// Frames and duration of an animated document (0 for scenes and stills).
    pub fn frames(p: *const Picture) f32 {
        return switch (p.source) {
            .doc => |d| d.frames(),
            .scene => 0,
        };
    }
    pub fn duration(p: *const Picture) f32 {
        return switch (p.source) {
            .doc => |d| d.duration(),
            .scene => 0,
        };
    }

    /// The document's CPU side only (no GPU image was made: never updated).
    pub fn deinitCpu(p: *Picture) void {
        std.debug.assert(p.image == null);
        if (p.source == .doc) p.source.doc.deinit();
    }

    pub fn deinit(p: *Picture, ctx: *const gpu.Context, heap: *gpu.Heap) void {
        p.release(ctx, heap);
        if (p.source == .doc) p.source.doc.deinit();
    }

    /// Hand the image to ctx.retire (frames in flight may still sample it): for
    /// pictures dropped while rendering continues.
    pub fn retire(p: *Picture, ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder) void {
        if (p.image) |id| {
            const after = rec.timeline.value + 1;
            ctx.retire.after(&rec.timeline, after, .{ .image = id });
            ctx.retire.after(&rec.timeline, after, .{ .heap_slot = .{ .heap = heap, .index = p.storage.? } });
            ctx.retire.after(&rec.timeline, after, .{ .heap_slot = .{ .heap = heap, .index = p.sampled.? } });
        }
        p.image = null;
        p.storage = null;
        p.sampled = null;
    }

    fn release(p: *Picture, ctx: *const gpu.Context, heap: *gpu.Heap) void {
        if (p.storage) |s| heap.release(s);
        if (p.sampled) |s| heap.release(s);
        if (p.image) |id| ctx.resources.destroy(ctx, .image, id);
        p.storage = null;
        p.sampled = null;
        p.image = null;
    }

    /// Make the image `size` pixels showing `frame` (tinted), recording the render
    /// into `cmd` if anything changed. Call outside a render pass, heap bound.
    pub fn update(p: *Picture, r: *Renderer, ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, size: [2]u32, frame: f32, tint: ?[4]f32) !void {
        if (size[0] == 0 or size[1] == 0) return;
        const same_tint = if (p.tint == null and tint == null) true else if (p.tint != null and tint != null) std.mem.eql(f32, &p.tint.?, &tint.?) else false;
        const same_content = switch (p.source) {
            .doc => p.frame == frame,
            .scene => |sc| p.rendered_version == sc.version,
        };
        if (p.image != null and std.mem.eql(u32, &p.size, &size) and same_content and same_tint) return;
        if (!std.mem.eql(u32, &p.size, &size)) {
            p.retire(ctx, heap, rec); // frames in flight may still sample the old one
            const id = try ctx.resources.createImage(ctx, "vector: picture", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = size[0], .height = size[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
            const img = ctx.resources.get(.image, id);
            p.image = id;
            p.storage = try heap.image(ctx, .storage, img.handle, img.format);
            p.sampled = try heap.image(ctx, .sampled, img.handle, img.format);
            img.initBarrier(cmd, gpu.Scope.compute_write);
            p.size = size;
        } else gpu.barrier(cmd, gpu.Scope.fragment_sample, gpu.Scope.compute_write); // last frame's sampling first
        switch (p.source) {
            .doc => |*d| {
                if (d.frames() > 0) try d.setFrame(frame);
                var s = try d.scene(p.gpa);
                defer s.deinit();
                try r.record(ctx, rec, cmd, &s, p.storage.?, size, Renderer.fit(d.size(), size), tint);
            },
            .scene => |sc| {
                var empty = Scene.init(p.gpa);
                defer empty.deinit();
                try r.record(ctx, rec, cmd, sc.s orelse &empty, p.storage.?, size, Renderer.fit(sc.size, size), tint);
                p.rendered_version = sc.version;
            },
        }
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.fragment_sample);
        p.frame = frame;
        p.tint = tint;
    }
};

test "svg → scene: shapes, curves, paints" {
    const svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="64" height="32">
        \\  <rect x="2" y="2" width="28" height="28" fill="#ff0000"/>
        \\  <circle cx="48" cy="16" r="12" fill="#0000ff" stroke="#00ff00" stroke-width="2"/>
        \\</svg>
    ;
    const d = try Doc.load(svg, .svg);
    defer d.deinit();
    try std.testing.expectEqual([2]f32{ 64, 32 }, d.size());
    var s = try d.scene(std.testing.allocator);
    defer s.deinit();
    // The two shapes, then the viewport rect ThorVG masks the document with.
    try std.testing.expectEqual(@as(usize, 3), s.shapes.items.len);
    try std.testing.expect(s.shapes.items[0].fill_paint != none and s.shapes.items[0].stroke_paint == none);
    try std.testing.expect(s.shapes.items[1].stroke_paint != none);
    try std.testing.expectEqual(@as(usize, 4 + 5 + 4), s.curves.items.len); // rect edges; circle cubics + its (zero-length) close; viewport rect
}

/// Render `d`'s current frame on the GPU and compare it with ThorVG's CPU reference,
/// drawn from a fresh copy of the document (`bytes`, `kind`) at the same `frame`
/// (ThorVG's CPU canvas doesn't redraw a picture whose animation frame changed).
/// Within 0.75/255 mean: everything we render matches ThorVG that closely (the
/// residue is anti-aliasing), so a systematic error — a wrong transfer, a layer
/// composited wrong — fails even when it's subtle.
fn expectMatchesReference(d: Doc, bytes: []const u8, kind: Doc.Kind, frame: f32) !void {
    return expectMatchesReferenceWithin(d, bytes, kind, frame, 0.75);
}

fn expectMatchesReferenceWithin(d: Doc, bytes: []const u8, kind: Doc.Kind, frame: f32, max_mean: f64) !void {
    return expectMatchesReferenceAt(d, bytes, kind, frame, max_mean, 1);
}

/// `ss`: the reference renders at ss× and is box-filtered down (premultiplied
/// average) — exact area coverage, near enough, for shapes where ThorVG's own
/// 1× anti-aliasing approximations would otherwise count against us.
fn expectMatchesReferenceAt(d: Doc, bytes: []const u8, kind: Doc.Kind, frame: f32, max_mean: f64, ss: u32) !void {
    const gpa = std.testing.allocator;
    var s = try d.scene(gpa);
    defer s.deinit();

    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var r = try Renderer.init(ctx);
    defer r.deinit(ctx);

    const n = 128;
    const img_id = try ctx.resources.createImage(ctx, "test: vector target", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = n, .height = n }, .usage = .{ .storage = true } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);
    const slot = try heap.image(ctx, .storage, img.handle, img.format);
    defer heap.release(slot);
    const cmd = try rec.begin(ctx);
    img.initBarrier(cmd, gpu.Scope.compute_write);
    heap.bind(cmd);
    try r.record(ctx, &rec, cmd, &s, slot, .{ n, n }, Renderer.fit(d.size(), .{ n, n }), null);
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    var half: [n * n * 4]f16 = undefined;
    try img.readback(ctx, std.mem.sliceAsBytes(&half));

    var ref: [n * n]u32 = undefined;
    const fresh = try Doc.load(bytes, kind);
    defer fresh.deinit();
    if (kind == .lottie) try fresh.setFrame(frame);
    if (ss == 1) {
        try std.testing.expectEqual(@as(c_int, 0), c.nvv_render_reference(fresh.handle, &ref, n, n));
    } else {
        const big_ref = try gpa.alloc(u32, n * n * ss * ss);
        defer gpa.free(big_ref);
        try std.testing.expectEqual(@as(c_int, 0), c.nvv_render_reference(fresh.handle, big_ref.ptr, n * ss, n * ss));
        for (0..n) |y| for (0..n) |x| {
            var acc: [4]u32 = @splat(0);
            for (0..ss) |sy| for (0..ss) |sx| {
                const v = big_ref[(y * ss + sy) * n * ss + x * ss + sx];
                for (0..4) |ch| acc[ch] += (v >> @intCast(8 * ch)) & 0xff;
            };
            var v: u32 = 0;
            for (0..4) |ch| v |= ((acc[ch] + ss * ss / 2) / (ss * ss)) << @intCast(8 * ch);
            ref[y * n + x] = v;
        };
    }

    // Compare as 8-bit sRGB, straight alpha. ThorVG blends in sRGB space and we
    // blend in linear light, so anti-aliased edges differ by design; interiors match.
    var sum: f64 = 0;
    var big: usize = 0;
    for (0..n * n) |i| {
        const ra: f32 = @floatFromInt(ref[i] >> 24);
        if (ra == 0 and half[i * 4 + 3] == 0) continue;
        for (0..3) |ch| {
            const shift: u5 = @intCast(16 - 8 * ch);
            const rv: f32 = if (ra > 0) @as(f32, @floatFromInt((ref[i] >> shift) & 0xff)) / ra * 255 else 0;
            const a: f32 = @floatCast(half[i * 4 + 3]);
            const lin: f32 = if (a > 0) @as(f32, @floatCast(half[i * 4 + ch])) / a else 0;
            const ours = gpu.color.srgbEncode(lin) * 255;
            const diff = @abs(rv - ours) * @min(1.0, ra / 255.0 + a);
            sum += diff;
            if (diff > 48) big += 1;
        }
    }
    {
        // Debug: both images side by side, as straight sRGB on black (PAM).
        var out: [n * 2 * n * 4]u8 = undefined;
        for (0..n) |y| for (0..n) |x| {
            const i = y * n + x;
            const ra: f32 = @floatFromInt(ref[i] >> 24);
            const a: f32 = @floatCast(half[i * 4 + 3]);
            for (0..3) |ch| {
                const shift: u5 = @intCast(16 - 8 * ch);
                out[(y * 2 * n + x) * 4 + ch] = @truncate((ref[i] >> shift) & 0xff);
                const lin: f32 = if (a > 0) @as(f32, @floatCast(half[i * 4 + ch])) / a else 0;
                out[(y * 2 * n + n + x) * 4 + ch] = @intFromFloat(@round(gpu.color.srgbEncode(lin) * a * 255));
            }
            out[(y * 2 * n + x) * 4 + 3] = @intFromFloat(ra);
            out[(y * 2 * n + n + x) * 4 + 3] = @intFromFloat(@round(a * 255));
        };
        // NURNAMI_DUMP=out.pam: write reference | ours side by side, to look at.
        if (std.c.getenv("NURNAMI_DUMP")) |path| {
            const f = std.c.fopen(path, "wb");
            var hdr: [96]u8 = undefined;
            const h = std.fmt.bufPrint(&hdr, "P7\nWIDTH {d}\nHEIGHT {d}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n", .{ 2 * n, n }) catch unreachable;
            _ = std.c.fwrite(h.ptr, 1, h.len, f.?);
            _ = std.c.fwrite(&out, 1, out.len, f.?);
            _ = std.c.fclose(f.?);
        }
    }
    const mean = sum / (n * n * 3);
    std.debug.print("vector vs reference: mean |Δ| {d:.2}/255, {d} channel values off by > 48\n", .{ mean, big });
    try std.testing.expect(mean < max_mean);
    try std.testing.expectEqual(@as(usize, 0), big);
}


test "Lottie: frames, animation moves the shape, each frame matches the reference" {
    const bytes = @embedFile("test_slide_lottie");
    const d = try Doc.load(bytes, .lottie);
    defer d.deinit();
    try std.testing.expectEqual(@as(f32, 30), d.frames());
    try std.testing.expectEqual(@as(f32, 1), d.duration());
    var xs: [2]f32 = undefined;
    for ([_]f32{ 0, 29 }, 0..) |f, i| {
        try d.setFrame(f);
        try expectMatchesReference(d, bytes, .lottie, f);
        var s = try d.scene(std.testing.allocator);
        defer s.deinit();
        xs[i] = s.shapes.items[0].m[4]; // the layer's x translation
    }
    try std.testing.expect(xs[1] - xs[0] > 30); // slid right
}

test "Lottie spinner (trim path, round-capped stroke) matches the reference" {
    const bytes = @embedFile("test_spinner_lottie");
    const d = try Doc.load(bytes, .lottie);
    defer d.deinit();
    for ([_]f32{ 0, 20 }) |f| {
        try d.setFrame(f);
        try expectMatchesReference(d, bytes, .lottie, f);
    }
}

test "GPU render matches ThorVG's CPU reference (SVG)" {
    const bytes = @embedFile("test_shapes_svg");
    const d = try Doc.load(bytes, .svg);
    defer d.deinit();
    try expectMatchesReference(d, bytes, .svg, 0);
}

test "heavy scene: GPU time per pass (tiled raster)" {
    const gpa = std.testing.allocator;
    // 400 overlapping circles (half stroked), 120 stroked curves and 30 large
    // polygons, 1024×1024.
    var svg: std.ArrayList(u8) = .empty;
    defer svg.deinit(gpa);
    try svg.appendSlice(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1024\" height=\"1024\">");
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    for (0..400) |i| try svg.print(gpa, "<circle cx=\"{d}\" cy=\"{d}\" r=\"{d}\" fill=\"#{x:0>6}\" fill-opacity=\"0.7\"{s}/>", .{ r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024), 8 + r.uintLessThan(u32, 60), r.int(u24), if (i % 2 == 0) " stroke=\"#ffffff\" stroke-width=\"3\"" else "" });
    for (0..120) |_| try svg.print(gpa, "<path d=\"M{d} {d} C {d} {d}, {d} {d}, {d} {d}\" fill=\"none\" stroke=\"#20e0a0\" stroke-width=\"2\"/>", .{ r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024) });
    // 30 large 400-vertex polygons covering most of the canvas (many segments per
    // shape: where per-tile culling matters most).
    for (0..30) |_| {
        const cx: f32 = @floatFromInt(300 + r.uintLessThan(u32, 424));
        const cy: f32 = @floatFromInt(300 + r.uintLessThan(u32, 424));
        try svg.print(gpa, "<path fill=\"#{x:0>6}\" fill-opacity=\"0.25\" d=\"", .{r.int(u24)});
        for (0..400) |v| {
            const a_: f32 = @as(f32, @floatFromInt(v)) / 400 * std.math.tau;
            const rad: f32 = 250 + 40 * @sin(a_ * 13);
            try svg.print(gpa, "{s}{d:.1} {d:.1} ", .{ if (v == 0) "M" else "L", cx + rad * @cos(a_), cy + rad * @sin(a_) });
        }
        try svg.appendSlice(gpa, "Z\"/>");
    }
    try svg.appendSlice(gpa, "</svg>");
    const total = try timeScene(svg.items, true);
    try std.testing.expect(total < 50 * std.time.ns_per_ms);
}

test "many small shapes: per-tile culling cost" {
    const gpa = std.testing.allocator;
    // 5000 small circles across 1024×1024: each tile touches a few, every tile
    // walks the whole list (what per-tile shape lists would save).
    var svg: std.ArrayList(u8) = .empty;
    defer svg.deinit(gpa);
    try svg.appendSlice(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1024\" height=\"1024\">");
    var rng = std.Random.DefaultPrng.init(11);
    const r = rng.random();
    for (0..5000) |_| try svg.print(gpa, "<circle cx=\"{d}\" cy=\"{d}\" r=\"4\" fill=\"#{x:0>6}\"/>", .{ r.uintLessThan(u32, 1024), r.uintLessThan(u32, 1024), r.int(u24) });
    try svg.appendSlice(gpa, "</svg>");
    const total = try timeScene(svg.items, false);
    try std.testing.expect(total < 50 * std.time.ns_per_ms);
}

/// Render an SVG at 1024² once and print GPU time per pass; returns the total (ns).
fn timeScene(bytes: []const u8, print_shaders: bool) !u64 {
    const gpa = std.testing.allocator;
    const d = try Doc.load(bytes, .svg);
    defer d.deinit();
    var s = try d.scene(gpa);
    defer s.deinit();

    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var rd = try Renderer.init(ctx);
    defer rd.deinit(ctx);
    const n = 1024;
    const img_id = try ctx.resources.createImage(ctx, "test: heavy target", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = n, .height = n }, .usage = .{ .storage = true }, .tiling = .device });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);
    const slot = try heap.image(ctx, .storage, img.handle, img.format);
    defer heap.release(slot);

    gpu.Trace.beginCapture();
    const cmd = try rec.begin(ctx);
    img.initBarrier(cmd, gpu.Scope.compute_write);
    heap.bind(cmd);
    try rd.record(ctx, &rec, cmd, &s, slot, .{ n, n }, Renderer.fit(d.size(), .{ n, n }), null);
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    const f = try gpu.Trace.endCapture(gpa);
    defer gpu.Trace.freeFrame(gpa, f);
    var total: u64 = 0;
    var passes: [6]u64 = @splat(0);
    var k: usize = 0;
    for (f.commands) |cm| if (cm.what == .dispatch) {
        const g = cm.gpu orelse continue;
        if (k < passes.len) passes[k] = g.end - g.start;
        total += g.end - g.start;
        k += 1;
    };
    if (print_shaders) {
        const all = try ctx.resources.shaders(gpa);
        defer gpa.free(all);
        for (all) |*e| if (std.mem.startsWith(u8, e.info.name, "vector")) std.debug.print("{s}: {d} registers ({?} warps/SM), {d} bytes local memory\n", .{ e.info.name, e.get("Register Count") orelse -1, e.warpsByRegisters(), e.get("Local Memory Size") orelse -1 });
    }
    const ms = struct {
        fn toMs(ns: u64) f64 {
            return @as(f64, @floatFromInt(ns)) / 1e6;
        }
    }.toMs;
    std.debug.print("scene ({d} shapes, {d} curves) at {d}²: bounds {d:.3} ms, bin {d:.3} ms, flatten {d:.3} ms, measure {d:.3} ms, stroke {d:.3} ms, raster {d:.3} ms, total {d:.3} ms\n", .{ s.shapes.items.len, s.curves.items.len, n, ms(passes[0]), ms(passes[1]), ms(passes[2]), ms(passes[3]), ms(passes[4]), ms(passes[5]), ms(total) });
    return total;
}

test "strokes: joins (miter, bevel, round, miter limit), caps, dashes, closed paths match the reference" {
    const bytes = @embedFile("test_strokes_svg");
    const d = try Doc.load(bytes, .svg);
    defer d.deinit();
    try expectMatchesReference(d, bytes, .svg, 0);
}

test "layers: clip paths, alpha and luminance masks, group opacity, nested mask in clip match the reference" {
    const bytes = @embedFile("test_masks_svg");
    const d = try Doc.load(bytes, .svg);
    defer d.deinit();
    try expectMatchesReference(d, bytes, .svg, 0);
}

// Opaque sources: there ThorVG's blending is the W3C formula. For translucent ones
// ThorVG feeds the premultiplied source to the blend function as if opaque
// (multiply → D·αS·S); ours stays W3C: (1 − αs)·D + αs·B(S, D).
test "blend modes: the twelve separable ones match the reference" {
    const bytes = @embedFile("test_blends_svg");
    const d = try Doc.load(bytes, .svg);
    defer d.deinit();
    try expectMatchesReference(d, bytes, .svg, 0);
}

// Hue, saturation, color, luminosity: W3C defines Lum() with 0.3/0.59/0.11, ThorVG
// uses BT.709 (0.2126/0.7152/0.0722) — so a looser mean, still no outliers.
test "blend modes: the four non-separable ones match the reference (up to luma weights)" {
    const bytes = @embedFile("test_blends_nonsep_svg");
    const d = try Doc.load(bytes, .svg);
    defer d.deinit();
    try expectMatchesReferenceWithin(d, bytes, .svg, 0, 4.0);
}

test "Lucide-style icon: currentColor strokes are kept (tinted when drawn)" {
    const svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
        \\  <path d="M5 5a2 2 0 0 1 3.008-1.728l11.997 6.998a2 2 0 0 1 .003 3.458l-12 7A2 2 0 0 1 5 19z" />
        \\</svg>
    ;
    const d = try Doc.load(svg, .svg);
    defer d.deinit();
    var s = try d.scene(std.testing.allocator);
    defer s.deinit();
    var stroked: usize = 0;
    for (s.shapes.items) |sh| if (sh.stroke_paint != none) {
        stroked += 1;
        try std.testing.expectEqual(@as(u32, 1), sh.cap); // round
        try std.testing.expectEqual(@as(u32, 1), sh.join);
    };
    try std.testing.expectEqual(@as(usize, 1), stroked);
}

test "two scenes recorded into one command buffer share the scratch (synchronized)" {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("test_shapes_svg");
    const d = try Doc.load(bytes, .svg);
    defer d.deinit();
    var s = try d.scene(gpa);
    defer s.deinit();
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var rd = try Renderer.init(ctx);
    defer rd.deinit(ctx);
    const n = 64;
    const img_id = try ctx.resources.createImage(ctx, "test: two scenes", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = n, .height = n }, .usage = .{ .storage = true } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);
    const slot = try heap.image(ctx, .storage, img.handle, img.format);
    defer heap.release(slot);
    const cmd = try rec.begin(ctx);
    img.initBarrier(cmd, gpu.Scope.compute_write);
    heap.bind(cmd);
    // Validation (sync) panics on a hazard between the two.
    for (0..2) |_| {
        try rd.record(ctx, &rec, cmd, &s, slot, .{ n, n }, Renderer.fit(d.size(), .{ n, n }), null);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_write);
    }
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
}

test "Lucide icons at 20 px (player size) match the reference" {
    const bytes = @embedFile("test_icons20_svg");
    const d = try Doc.load(bytes, .svg);
    defer d.deinit();
    try expectMatchesReference(d, bytes, .svg, 0);
}

test "recordOver: a built stroke burned into an encoded (unorm) frame, background kept" {
    const gpa = std.testing.allocator;
    var s = Scene.init(gpa);
    defer s.deinit();
    // A horizontal red line across the middle of a 32×32 frame, 5 px wide (y 13.5…18.5).
    try s.stroke(&.{ .{ 4, 16 }, .{ 28, 16 } }, .{ .width = 5, .color = .{ 1, 0, 0, 1 }, .cap = .butt });
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var rd = try Renderer.init(ctx);
    defer rd.deinit(ctx);
    const n = 32;
    const img_id = try ctx.resources.createImage(ctx, "test: frame", .{ .format = .r8g8b8a8_unorm, .extent = .{ .width = n, .height = n }, .usage = .{ .storage = true, .transfer_dst = true } });
    defer ctx.resources.destroy(ctx, .image, img_id);
    const img = ctx.resources.get(.image, img_id);
    const slot = try heap.image(ctx, .storage, img.handle, img.format);
    defer heap.release(slot);
    const cmd = try rec.begin(ctx);
    img.initBarrier(cmd, gpu.Scope.transfer_write);
    // The "video frame": an encoded blue-grey.
    cmd.clearColorImage(img.handle, gpu.Image.layout, &.{ .float_32 = .{ 0.2, 0.3, 0.6, 1 } }, &.{gpu.Image.range()});
    gpu.barrier(cmd, gpu.Scope.transfer_write, .{ .stage = .{ .compute_shader = true }, .access = .{ .shader_storage_read = true, .shader_storage_write = true } });
    heap.bind(cmd);
    try rd.recordOver(ctx, &rec, cmd, &s, slot, .{ n, n }, .{ .scale = .{ 1, 1 } });
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    var px: [n * n * 4]u8 = undefined;
    try img.readback(ctx, &px);
    const at = struct {
        fn f(b: []const u8, x: usize, y: usize) [4]u8 {
            return b[(y * n + x) * 4 ..][0..4].*;
        }
    }.f;
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, at(&px, 16, 16)); // on the line
    // Background untouched: as cleared (the corner is far from everything).
    const bg = at(&px, 0, 0);
    try std.testing.expect(bg[0] == 51 and bg[2] == 153 and bg[3] == 255);
    try std.testing.expectEqual(bg, at(&px, 16, 4));
    try std.testing.expectEqual(bg, at(&px, 2, 16)); // past the butt end
    // The edge row 13 (13…14 vs the line's top at 13.5): half covered, blended.
    const e = at(&px, 16, 13);
    try std.testing.expect(e[0] > 120 and e[0] < 170 and e[2] > 60 and e[2] < 100);
}

/// One random document for the differential fuzz test: a few shapes of random
/// lines and cubics (repeated points, hairpins), open or closed, any cap / join /
/// miter limit / dash pattern, hairline to thick, either fill rule.
fn fuzzSvg(gpa: std.mem.Allocator, r: std.Random) ![]u8 {
    var s: std.ArrayList(u8) = .empty;
    errdefer s.deinit(gpa);
    try s.appendSlice(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"128\" height=\"128\"><rect width=\"128\" height=\"128\" fill=\"#101418\"/>");
    const caps = [_][]const u8{ "butt", "round", "square" };
    const joins = [_][]const u8{ "miter", "round", "bevel" };
    for (0..1 + r.uintLessThan(u32, 3)) |_| {
        var x: f32 = 16 + r.float(f32) * 96;
        var y: f32 = 16 + r.float(f32) * 96;
        try s.print(gpa, "<path d=\"M{d:.1} {d:.1}", .{ x, y });
        for (0..1 + r.uintLessThan(u32, 6)) |_| {
            const kind = r.uintLessThan(u32, 10);
            if (kind < 2) {
                try s.print(gpa, " L{d:.1} {d:.1}", .{ x, y }); // zero length
            } else if (kind < 4) {
                // A hairpin: out and almost straight back.
                const nx = 16 + r.float(f32) * 96;
                const ny = 16 + r.float(f32) * 96;
                try s.print(gpa, " L{d:.1} {d:.1} L{d:.1} {d:.1}", .{ nx, ny, x + 1, y + 1 });
            } else if (kind < 7) {
                x = 16 + r.float(f32) * 96;
                y = 16 + r.float(f32) * 96;
                try s.print(gpa, " L{d:.1} {d:.1}", .{ x, y });
            } else {
                const c1 = [2]f32{ r.float(f32) * 128, r.float(f32) * 128 };
                const c2 = [2]f32{ r.float(f32) * 128, r.float(f32) * 128 };
                x = 16 + r.float(f32) * 96;
                y = 16 + r.float(f32) * 96;
                try s.print(gpa, " C{d:.1} {d:.1} {d:.1} {d:.1} {d:.1} {d:.1}", .{ c1[0], c1[1], c2[0], c2[1], x, y });
            }
        }
        if (r.boolean()) try s.appendSlice(gpa, " Z");
        const width: f32 = switch (r.uintLessThan(u32, 4)) {
            0 => 0.5 + r.float(f32),
            1, 2 => 2 + r.float(f32) * 8,
            else => 10 + r.float(f32) * 16,
        };
        try s.print(gpa, "\" fill=\"{s}\" fill-rule=\"{s}\" stroke=\"#{x:0>6}\" stroke-width=\"{d:.2}\" stroke-linecap=\"{s}\" stroke-linejoin=\"{s}\" stroke-miterlimit=\"{d:.1}\"", .{
            if (r.uintLessThan(u32, 3) == 0) "#3060c0" else "none",
            if (r.boolean()) "nonzero" else "evenodd",
            0x808080 | r.int(u24),
            width,
            caps[r.uintLessThan(usize, 3)],
            joins[r.uintLessThan(usize, 3)],
            1 + r.float(f32) * 6,
        });
        if (r.uintLessThan(u32, 4) == 0) try s.print(gpa, " stroke-dasharray=\"{d:.1} {d:.1}\"", .{ 2 + r.float(f32) * 12, 1 + r.float(f32) * 8 });
        try s.appendSlice(gpa, "/>");
    }
    try s.appendSlice(gpa, "</svg>");
    return s.toOwnedSlice(gpa);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

// Against ThorVG at 8× box-filtered (exact coverage, near enough): random shapes
// hit places where 1× renderers legitimately differ in anti-aliasing.
// Opt-in (NURNAMI_FUZZ=1; NURNAMI_FUZZ_DIR to keep each case's SVG and render):
// a tool for hunting edge cases, not a gate — random shapes land where renderers
// legitimately differ.
test "differential fuzz: random paths, caps, joins, dashes match the reference" {
    if (std.c.getenv("NURNAMI_FUZZ") == null) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var failed: u32 = 0;
    for (0..48) |seed| {
        var rng = std.Random.DefaultPrng.init(seed);
        const svg = try fuzzSvg(gpa, rng.random());
        defer gpa.free(svg);
        const d = try Doc.load(svg, .svg);
        defer d.deinit();
        // NURNAMI_FUZZ_DIR: each case's SVG and side-by-side render (ThorVG | ours).
        var path_buf: [256]u8 = undefined;
        if (std.c.getenv("NURNAMI_FUZZ_DIR")) |dir| {
            const pam = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{d}.pam", .{ std.mem.span(dir), seed }, 0);
            _ = setenv("NURNAMI_DUMP", pam.ptr, 1);
            var svg_buf: [256]u8 = undefined;
            const svg_path = try std.fmt.bufPrintSentinel(&svg_buf, "{s}/{d}.svg", .{ std.mem.span(dir), seed }, 0);
            if (std.c.fopen(svg_path.ptr, "wb")) |f| {
                _ = std.c.fwrite(svg.ptr, 1, svg.len, f);
                _ = std.c.fclose(f);
            }
        }
        expectMatchesReferenceAt(d, svg, .svg, 0, 0.75, 8) catch |e| {
            std.debug.print("fuzz seed {d} differs ({t})\n", .{ seed, e });
            failed += 1;
        };
    }
    try std.testing.expectEqual(@as(u32, 0), failed);
}
