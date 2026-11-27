//! Video decode on its own thread.
//!
//! The thread owns the Decoders, its own Recorder (command pools are per thread) and
//! a small io_uring loop it sleeps on. It decodes, converts each frame through the
//! device's YCbCr Converter into a free RGBA slot, and hands `Ready` entries to the
//! consumer (the runtime thread) through a lock-free ring, waking it via an eventfd.
//! The consumer returns slots through a second ring with the timeline point after
//! which the slot is no longer read; nothing waits on the CPU for the GPU:
//!
//!   * consumer's mix waits (GPU) on `timeline` at `Ready.value` — conversion done;
//!   * a recycled slot's next conversion waits (GPU) on the consumer's timeline at
//!     the value it returned the slot with — last mix that read it done.
//!
//! Queues are internally synchronized, Memory/Heap/Converter are locked: the thread
//! submits and allocates directly.
//!
//! What plays is an EditList (the whole file by default): its spans in order, frames
//! stamped in timeline time. A second decoder prerolls the next span (the first
//! again when looping) while the slots are full — seeks there and decodes up to the
//! span's first frame, which it holds — so a join swaps decoders instead of seeking:
//! no gap. If the preroll isn't ready in time, the join seeks (and waits like one).
//!
//! Spans may come from several files (`paths`; a lane reopens its decoder on the
//! next span's file, during the preroll) and may be gaps: a transparent frame is
//! delivered there. With a `canvas`, every frame is fitted into slots of that size
//! (fit.comp: scaled, centred, transparent around) — files of any size play on
//! one track of a project.
const VideoSource = @This();
const std = @import("std");
const log = std.log.scoped(.video);
const sys = @import("sys");
const gpu = @import("gpu");
const Decoder = @import("Decoder.zig");
const Device = @import("Device.zig");
const Converter = @import("Converter.zig");
const Interpolator = @import("Interpolator.zig");
const EditList = @import("EditList.zig");
const spirv = @import("spirv");
const vk = gpu.vk;
const linux = std.os.linux;

pub const slots = 8;

pub const Ready = struct {
    /// Timeline time (EditList), loop passes included.
    pts: i64,
    slot: u32,
    /// Conversion done when the source timeline reaches this.
    value: u64,
    /// Stream ended (non-looping): no more entries follow. `slot` is unused.
    eof: bool = false,
    /// A seek happened: drop everything received before this marker. `slot` unused;
    /// `value` is the seek generation it answers (requestSeek's return value).
    flush: bool = false,
};

const Free = struct {
    slot: u32,
    /// Consumer timeline point after which the slot isn't read (0 = never read).
    after: u64,
};

pub const Slot = struct {
    /// Owned by id in ctx.resources; the pointer is stable while it lives.
    image_id: gpu.ImageId,
    image: *gpu.Image,
    /// Color space of the frame currently in the slot (written before its Ready is
    /// published; the slot holds source-encoded RGB in it).
    space: gpu.color.Space = .{},
    /// For the consumer (sampled) and the converter (storage).
    sampled: gpu.Heap.Index,
    storage: gpu.Heap.Index,
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
heap: *gpu.Heap,
converter: *Converter,
device: *Device,
/// The files spans refer to (owned; replaced under `list_lock` — the decode thread
/// reads them under it).
paths: [][]u8,
/// The first file's duration (fixed after open; readable from any thread).
duration_ns: i64,
/// Two decoders the thread plays on in turn (prerolling on the other).
lanes: [2]Lane,
/// Slot size frames are fitted into (null: the frames' own size).
canvas: ?[2]u32,
deep: bool,
/// Slots in use (see Options.ring).
ring: u32,
fit: gpu.Shader.Ref,
/// The frame converted at its own size before fitting (canvas mode; thread-owned).
scratch: ?struct { id: gpu.ImageId, sampled: gpu.Heap.Index, storage: gpu.Heap.Index, size: [2]u32, format: vk.Format } = null,
/// Consumer's timeline (waited on before overwriting a returned slot).
consumer_timeline: *const gpu.Timeline,
/// After the last span, the first again (timeline time keeps increasing);
/// switchable any time (the decode thread reads it at each join).
looping: std.atomic.Value(bool),
/// The edit list the next seek switches to (consumer sets it under the lock; the
/// thread takes it at that seek).
list_lock: sys.SpinLock = .{},
next_list: ?EditList = null,

thread: std.Thread = undefined,
/// Written by the thread before the first Ready is published.
pool: [slots]Slot = undefined,
extent: vk.Extent2D = .{ .width = 0, .height = 0 },
/// Thread-owned recorder; `timeline` is its timeline (stable address).
rec: gpu.Recorder = undefined,

ready: sys.Spsc(Ready, 16) = .{},
free: sys.Spsc(Free, 16) = .{},
/// Consumer wakeup (frames ready) — the consumer watches it on its loop.
ready_ev: sys.EventFd,
/// The decode thread's share of virtual time's busy count.
busy: sys.time.Busy = .{},
/// Thread wakeup (slots freed, seek, stop) — the thread waits on it.
wake_ev: sys.EventFd,
stop: std.atomic.Value(bool) = .init(false),
/// Seek requests: target timeline time + generation (consumer bumps, thread follows).
seek_target: std.atomic.Value(i64) = .init(0),
seek_exact: std.atomic.Value(bool) = .init(false),
seek_gen: std.atomic.Value(u32) = .init(0),
failed: std.atomic.Value(bool) = .init(false),
/// Motion between consecutive frames for interpolation (Interpolator), measured
/// on this thread while `interpolate` is on; made at the stream's size on first use.
interpolate: std.atomic.Value(bool) = .init(false),
interp: ?Interpolator = null,
/// The next frame doesn't follow the last one delivered (start, seek, join, flow
/// was off): no motion to measure against.
flow_cut: bool = true,
decoded: std.atomic.Value(u64) = .init(0),
/// Joins made by swapping to a ready preroll / by seeking (it wasn't ready).
joins_prerolled: std.atomic.Value(u64) = .init(0),
joins_seeked: std.atomic.Value(u64) = .init(0),

pub const Options = struct {
    looping: bool = true,
    /// What plays (copied); null: the whole file.
    list: ?EditList = null,
    /// The files the list's spans name (copied); null: just `path`.
    paths: ?[]const []const u8 = null,
    /// Fit every frame into slots of this size (null: the frames' own size).
    canvas: ?[2]u32 = null,
    /// Canvas slots hold more than 8 bits a channel (a file is deeper than 8 bits).
    deep: bool = true,
    /// Slots in use (of `slots`): fewer for a consumer that takes frames in order
    /// (an export) — memory, at 4K, is ~70 MB a slot.
    ring: u32 = slots,
};

/// A decoder and the file it has open (none until a span needs one: a track
/// that's all gap never opens a file).
const Lane = struct {
    dec: ?*Decoder,
    source: u32,
};

/// Opens the stream on the calling thread (so errors surface here), then starts the
/// decode thread. `consumer_timeline` must outlive the source.
pub fn create(gpa: std.mem.Allocator, device: *Device, heap: *gpu.Heap, converter: *Converter, consumer_timeline: *const gpu.Timeline, path: []const u8, o: Options) !*VideoSource {
    const s = try gpa.create(VideoSource);
    errdefer gpa.destroy(s);
    const srcs = o.paths orelse &.{path};
    const paths = try gpa.alloc([]u8, srcs.len);
    var made: usize = 0;
    errdefer {
        for (paths[0..made]) |x| gpa.free(x);
        gpa.free(paths);
    }
    for (paths, srcs) |*d, x| {
        d.* = try gpa.dupe(u8, x);
        made += 1;
    }
    // Both lanes start on the first span's file (none if it's all gap).
    const first: ?u32 = if (o.list) |l| blk: {
        for (l.spans) |sp| if (!sp.isGap()) break :blk sp.source;
        break :blk null;
    } else 0;
    const dec: ?*Decoder = if (first) |f| try Decoder.open(gpa, device, paths[f]) else null;
    errdefer if (dec) |d| d.close();
    const second: ?*Decoder = if (first) |f| try Decoder.open(gpa, device, paths[f]) else null;
    errdefer if (second) |d| d.close();
    const list = if (o.list) |l| try l.clone(gpa) else try EditList.whole(gpa, dec.?.durationNs());
    s.* = .{
        .gpa = gpa,
        .ctx = device.ctx,
        .heap = heap,
        .converter = converter,
        .device = device,
        .paths = paths,
        .duration_ns = if (dec) |d| d.durationNs() else list.total,
        .lanes = .{ .{ .dec = dec, .source = first orelse EditList.gap }, .{ .dec = second, .source = first orelse EditList.gap } },
        .canvas = o.canvas,
        .deep = o.deep,
        .ring = @min(o.ring, slots),
        .fit = try gpu.Shader.create(device.ctx, spirv.@"fit.comp"),
        .consumer_timeline = consumer_timeline,
        .looping = .init(o.looping),
        .next_list = list,
        .ready_ev = try sys.EventFd.init(),
        .wake_ev = try sys.EventFd.init(),
    };
    s.rec = try gpu.Recorder.init(s.ctx, s.gpa, s.ctx.main);
    // The slots in use start free.
    for (0..s.ring) |i| _ = s.free.push(.{ .slot = @intCast(i), .after = 0 });
    // Virtual time waits for the thread while it decodes (not while it sleeps).
    s.wake_ev.worker = &s.busy;
    s.busy.start();
    s.thread = try sys.thread.spawn("decode", run, .{s});
    return s;
}

pub fn destroy(s: *VideoSource) void {
    s.stop.store(true, .release);
    s.wake_ev.poke();
    s.thread.join();
    s.ctx.device.deviceWaitIdle() catch {};
    if (s.interp) |*it| it.deinit();
    if (s.extent.width != 0) for (s.pool[0..s.ring]) |*p| {
        s.heap.release(p.sampled);
        s.heap.release(p.storage);
        s.ctx.resources.destroy(s.ctx, .image, p.image_id);
    };
    if (s.next_list) |l| l.deinit(s.gpa);
    if (s.scratch) |sc| {
        s.heap.release(sc.sampled);
        s.heap.release(sc.storage);
        s.ctx.resources.destroy(s.ctx, .image, sc.id);
    }
    gpu.Shader.destroy(s.ctx, s.fit);
    s.rec.deinit(s.ctx);
    for (s.lanes) |l| if (l.dec) |d| d.close();
    for (s.paths) |x| s.gpa.free(x);
    s.gpa.free(s.paths);
    s.ready_ev.deinit();
    s.wake_ev.deinit();
    s.gpa.destroy(s);
}

/// Consumer: take the next ready frame, if any.
pub fn poll(s: *VideoSource) ?Ready {
    return s.ready.pop();
}

/// Consumer: give a slot back; it is overwritten only after `after` on the consumer
/// timeline has been reached (GPU-side wait).
pub fn recycle(s: *VideoSource, slot: u32, after: u64) void {
    std.debug.assert(s.free.push(.{ .slot = slot, .after = after }));
    s.wake_ev.poke();
}

pub const SeekMode = enum {
    /// Land on the keyframe at or before the target: instant, not frame-exact.
    keyframe,
    /// Land exactly on the target: decodes from the previous keyframe (frames before
    /// the target are decoded, non-reference ones skipped, none delivered).
    exact,
};

/// Consumer: play `list` (copied) from the next seek on — call requestSeek after.
pub fn setEditList(s: *VideoSource, list: EditList) !void {
    const own = try list.clone(s.gpa);
    s.list_lock.lock();
    defer s.list_lock.unlock();
    if (s.next_list) |l| l.deinit(s.gpa);
    s.next_list = own;
}

/// Consumer: seek to timeline time `ns`. Returns the seek generation: the `flush`
/// Ready with `value` == that generation marks where frames of this position begin
/// (rapid seeks coalesce: earlier generations may never get a flush). Frames before
/// it are from earlier positions.
pub fn requestSeek(s: *VideoSource, ns: i64, mode: SeekMode) u32 {
    s.seek_exact.store(mode == .exact, .release);
    s.seek_target.store(ns, .release);
    const gen = s.seek_gen.fetchAdd(1, .acq_rel) + 1;
    s.wake_ev.poke();
    return gen;
}

pub fn timeline(s: *const VideoSource) *const gpu.Timeline {
    return &s.rec.timeline;
}

fn run(s: *VideoSource) void {
    defer s.busy.stop();
    s.loop() catch |e| {
        if (e == error.Stopped) return; // destroy() while a Ready was waiting for room
        log.err("decode thread: {t}", .{e});
        s.failed.store(true, .release);
        s.ready_ev.poke();
    };
}

/// Where the decode thread is in the edit list, and its preroll.
const Play = struct {
    list: EditList,
    /// The span being played, and the timeline time its pass begins at.
    span: usize = 0,
    pass: i64 = 0,
    cur: *Lane,
    pre: *Lane,
    /// Frames before this source time aren't delivered (an exact landing)…
    drop_before: ?i64 = null,
    /// …except the last of them, held: it's the one showing at the target if the
    /// next frame starts after it, or none follows in the span (a landing at its
    /// very end).
    behind: ?Decoder.Frame = null,
    /// A frame to deliver before decoding more (a preroll's held frame after a swap).
    first: ?Decoder.Frame = null,
    /// A gap starts at this timeline time: deliver a transparent frame there next.
    blank_at: ?i64 = null,
    preroll: Preroll = .idle,

    const Target = struct { pass: i64, span: usize };
    const Preroll = union(enum) {
        idle,
        /// Seeked to the target span's start; decoding up to it.
        decoding: Target,
        /// Its first frame, held.
        ready: struct { at: Target, frame: Decoder.Frame },
        /// The decoder ran out before the span's start (nothing to show there).
        failed: Target,
    };

    fn dropPreroll(p: *Play) void {
        if (p.preroll == .ready) p.pre.dec.?.release(p.preroll.ready.frame);
        p.preroll = .idle;
    }

    fn dropFirst(p: *Play) void {
        if (p.first) |f| p.cur.dec.?.release(f);
        p.first = null;
        if (p.behind) |f| p.cur.dec.?.release(f);
        p.behind = null;
    }
};

fn loop(s: *VideoSource) !void {
    var ring = sys.Loop.init(4);
    defer ring.deinit();
    var seen_gen: u32 = 0;
    var p: Play = .{ .list = undefined, .cur = &s.lanes[0], .pre = &s.lanes[1] };
    {
        s.list_lock.lock();
        defer s.list_lock.unlock();
        p.list = s.next_list.?;
        s.next_list = null;
    }
    defer {
        p.dropPreroll();
        p.dropFirst();
        p.list.deinit(s.gpa);
    }
    // Start at the timeline's beginning.
    try s.enter(&p, 0, 0, null, true);

    while (!s.stop.load(.acquire)) {
        const gen = s.seek_gen.load(.acquire);
        if (gen != seen_gen) {
            seen_gen = gen;
            {
                s.list_lock.lock();
                defer s.list_lock.unlock();
                if (s.next_list) |l| {
                    p.list.deinit(s.gpa);
                    p.list = l;
                    s.next_list = null;
                }
            }
            const target = s.seek_target.load(.acquire);
            const l = p.list.locate(target);
            p.dropFirst();
            p.dropPreroll();
            s.flow_cut = true;
            try s.enter(&p, l.pass, l.span, target, s.seek_exact.load(.acquire));
            try s.publish(.{ .pts = target, .slot = 0, .value = gen, .flush = true });
        }
        const fr = s.free.pop() orelse {
            // Slots full: preroll the next span meanwhile, else sleep until a slot
            // returns, a seek, or stop.
            if (!try s.prerollStep(&p)) s.wake_ev.wait(&ring);
            continue;
        };
        if (p.blank_at) |at| {
            // A gap: nothing plays — a transparent frame, then on to what follows.
            p.blank_at = null;
            try s.deliverBlank(fr, at);
            if (!try s.join(&p)) try s.ended(&ring, seen_gen);
            continue;
        }
        const next_frame = if (p.first) |x| blk: {
            p.first = null;
            break :blk x;
        } else try p.cur.dec.?.next();
        const sp = p.list.spans[p.span];
        const at_end = if (next_frame) |x| x.pts_ns >= sp.out else true;
        if (at_end) {
            if (next_frame) |x| p.cur.dec.?.release(x);
            // Landing past the last frame (the span's very end): the frame showing
            // there is the last one decoded.
            if (p.behind) |b| {
                p.behind = null;
                p.drop_before = null;
                defer p.cur.dec.?.release(b);
                try s.deliver(b, fr, p.list.timelineOf(p.pass, p.span, b.pts_ns));
                continue;
            }
            std.debug.assert(s.free.push(fr));
            if (!try s.join(&p)) try s.ended(&ring, seen_gen);
            continue;
        }
        const f = next_frame.?;
        if (p.drop_before) |t| {
            // Decode everything again for the last stretch so the target frame itself
            // (which may be a non-reference frame) is decoded.
            if (f.pts_ns + 300 * std.time.ns_per_ms >= t) p.cur.dec.?.skipNonRef(false);
            if (f.pts_ns + 1_000_000 < t) {
                // Before the target: held (it shows at the target unless a later
                // frame starts at or before it), the one held before goes.
                if (p.behind) |b| p.cur.dec.?.release(b);
                p.behind = f;
                std.debug.assert(s.free.push(fr));
                continue;
            }
            p.drop_before = null;
            p.cur.dec.?.skipNonRef(false);
            if (p.behind) |b| {
                p.behind = null;
                if (f.pts_ns > t + 1_000_000) {
                    // The target falls between frames: the earlier one is on
                    // screen there; this one comes next.
                    p.first = f;
                    defer p.cur.dec.?.release(b);
                    try s.deliver(b, fr, p.list.timelineOf(p.pass, p.span, b.pts_ns));
                    continue;
                }
                p.cur.dec.?.release(b);
            }
        }
        defer p.cur.dec.?.release(f);
        try s.deliver(f, fr, p.list.timelineOf(p.pass, p.span, f.pts_ns));
        // The preroll goes on alongside (a step per frame delivered; more while the
        // slots are full), so it's ready however the consumer paces us.
        _ = try s.prerollStep(&p);
    }
}

/// The decoder of `lane` on file `source` (reopened on a different file).
fn ensure(s: *VideoSource, lane: *Lane, source: u32) !void {
    if (lane.dec != null and lane.source == source) return;
    const path = blk: {
        s.list_lock.lock();
        defer s.list_lock.unlock();
        break :blk try s.gpa.dupe(u8, s.paths[source]);
    };
    defer s.gpa.free(path);
    if (lane.dec) |d| d.close();
    lane.dec = null;
    lane.dec = try Decoder.open(s.gpa, s.device, path);
    lane.source = source;
}

/// Consumer: the files spans name from now on (copied; sources only ever get
/// added, so indices already in use keep meaning the same file).
pub fn setPaths(s: *VideoSource, paths: []const []const u8) !void {
    const own = try s.gpa.alloc([]u8, paths.len);
    var made: usize = 0;
    errdefer {
        for (own[0..made]) |x| s.gpa.free(x);
        s.gpa.free(own);
    }
    for (own, paths) |*d, x| {
        d.* = try s.gpa.dupe(u8, x);
        made += 1;
    }
    s.list_lock.lock();
    defer s.list_lock.unlock();
    for (s.paths) |x| s.gpa.free(x);
    s.gpa.free(s.paths);
    s.paths = own;
}

/// Play span `span` of the pass at `pass` on the current lane: from timeline time
/// `at` in it (null: its start), exactly or from the keyframe before. A gap
/// delivers a transparent frame (at `at` or its start) and moves on.
fn enter(s: *VideoSource, p: *Play, pass: i64, span: usize, at: ?i64, exact: bool) !void {
    p.span = span;
    p.pass = pass;
    const sp = p.list.spans[span];
    if (sp.isGap()) {
        p.blank_at = at orelse p.list.timelineOf(pass, span, sp.in);
        p.drop_before = null;
        return;
    }
    p.blank_at = null;
    const src = if (at) |t| p.list.locate(t).source else sp.in;
    try s.ensure(p.cur, sp.source);
    try p.cur.dec.?.seek(@max(0, src));
    p.cur.dec.?.skipNonRef(exact);
    p.drop_before = if (exact) src else null;
}

/// The span ended: on to the next — a swap to the ready preroll, else a seek.
/// False at the end (not looping).
fn join(s: *VideoSource, p: *Play) !bool {
    const n = p.list.next(p.pass, p.span, s.looping.load(.acquire)) orelse return false;
    s.flow_cut = true;
    switch (p.preroll) {
        .ready => |r| if (r.at.pass == n.pass and r.at.span == n.span) {
            std.mem.swap(*Lane, &p.cur, &p.pre);
            p.first = r.frame;
            p.preroll = .idle;
            p.span = n.span;
            p.pass = n.pass;
            p.drop_before = null;
            p.blank_at = null;
            _ = s.joins_prerolled.fetchAdd(1, .monotonic);
            return true;
        },
        else => {},
    }
    p.dropPreroll();
    if (!p.list.spans[n.span].isGap()) _ = s.joins_seeked.fetchAdd(1, .monotonic);
    try s.enter(p, n.pass, n.span, null, true);
    return true;
}

/// One step of prerolling the span after the current one (seek, or decode a frame
/// towards its start). False when there's nothing to do.
fn prerollStep(s: *VideoSource, p: *Play) !bool {
    const n = p.list.next(p.pass, p.span, s.looping.load(.acquire)) orelse {
        p.dropPreroll();
        return false;
    };
    // A gap next: nothing to preroll (its transparent frame needs no decoding; the
    // span after it is prerolled once the gap plays).
    if (p.list.spans[n.span].isGap()) {
        p.dropPreroll();
        return false;
    }
    const want: Play.Target = .{ .pass = n.pass, .span = n.span };
    const in = p.list.spans[n.span].in;
    switch (p.preroll) {
        .idle => {
            try s.ensure(p.pre, p.list.spans[n.span].source);
            try p.pre.dec.?.seek(in);
            p.pre.dec.?.skipNonRef(true);
            p.preroll = .{ .decoding = want };
            return true;
        },
        .decoding => |t| {
            if (t.pass != want.pass or t.span != want.span) {
                p.preroll = .idle; // the list or looping changed: start over
                return true;
            }
            const f = try p.pre.dec.?.next() orelse {
                p.preroll = .{ .failed = t };
                return false;
            };
            if (f.pts_ns + 300 * std.time.ns_per_ms >= in) p.pre.dec.?.skipNonRef(false);
            if (f.pts_ns + 1_000_000 < in) {
                p.pre.dec.?.release(f);
                return true;
            }
            p.pre.dec.?.skipNonRef(false);
            p.preroll = .{ .ready = .{ .at = t, .frame = f } };
            return false;
        },
        .ready => |r| {
            if (r.at.pass != want.pass or r.at.span != want.span) {
                p.dropPreroll();
                return true;
            }
            return false;
        },
        .failed => |t| {
            if (t.pass != want.pass or t.span != want.span) p.preroll = .idle;
            return p.preroll == .idle;
        },
    }
}

/// The end (not looping): say so, then idle until stopped or a seek (seeking back
/// after the end is allowed).
fn ended(s: *VideoSource, ring: *sys.Loop, seen_gen: u32) !void {
    try s.publish(.{ .pts = 0, .slot = 0, .value = 0, .eof = true });
    while (!s.stop.load(.acquire) and s.seek_gen.load(.acquire) == seen_gen and !s.looping.load(.acquire)) {
        s.wake_ev.wait(ring);
    }
}

/// A gap's transparent frame into slot `fr`, published at timeline time `pts`.
fn deliverBlank(s: *VideoSource, fr: Free, pts: i64) !void {
    if (s.extent.width == 0) {
        // Nothing decoded yet: a canvas gives the size; else there's no frame to
        // be transparent over — skip it (the next span's frames come).
        const c = s.canvas orelse {
            std.debug.assert(s.free.push(fr));
            return;
        };
        try s.setupSize(.{ .width = c[0], .height = c[1] }, s.canvasFormat());
    }
    const p = &s.pool[fr.slot];
    p.space = .{};
    const cmd = try s.rec.begin(s.ctx);
    p.image.initBarrier(cmd, gpu.Scope.compute_write);
    s.heap.bind(cmd);
    s.recordFit(cmd, null, p.storage);
    var waits: [1]vk.SemaphoreSubmitInfo = undefined;
    var nw: usize = 0;
    if (fr.after > 0) {
        waits[0] = .{ .semaphore = s.consumer_timeline.semaphore, .value = fr.after, .stage_mask = gpu.Scope.compute_write.stage, .device_index = 0 };
        nw = 1;
    }
    const value = try s.rec.submit(s.ctx, waits[0..nw], &.{});
    if (s.interp) |*it| it.slot_flow[fr.slot] = .{};
    s.flow_cut = true;
    try s.publish(.{ .pts = pts, .slot = fr.slot, .value = value });
}

/// Hand `r` to the consumer; while the ring is full (it isn't polling), wait for
/// room — but give up when stopped (destroy must not wait on a consumer that's gone).
fn publish(s: *VideoSource, r: Ready) !void {
    while (!s.ready.push(r)) {
        if (s.stop.load(.acquire)) return error.Stopped;
        std.atomic.spinLoopHint();
    }
    s.ready_ev.poke();
}

/// Fit the scratch frame (null: clear) into the storage image `dst` (canvas size).
fn recordFit(s: *VideoSource, cmd: vk.CommandBufferProxy, src: ?struct { sampled: gpu.Heap.Index, size: [2]u32 }, dst: gpu.Heap.Index) void {
    gpu.Shader.bindCompute(cmd, s.fit);
    const ext = s.extent;
    gpu.Heap.push(cmd, &extern struct { size: [2]u32, src_size: [2]u32, src: u32, dst: u32, smp: u32, mode: u32 }{
        .size = .{ ext.width, ext.height },
        .src_size = if (src) |x| x.size else .{ 1, 1 },
        .src = if (src) |x| x.sampled.slot() else 0,
        .dst = dst.slot(),
        .smp = s.heap.linear,
        .mode = if (src == null) 1 else 0,
    });
    cmd.dispatch((ext.width + 15) / 16, (ext.height + 7) / 8, 1);
}

/// The scratch image for a frame of `f`'s size and depth (canvas mode).
fn scratchFor(s: *VideoSource, cmd: vk.CommandBufferProxy, f: Decoder.Frame) !@TypeOf(s.scratch.?) {
    const fmt = slotFormat(f);
    if (s.scratch) |sc| {
        if (sc.size[0] == f.width and sc.size[1] == f.height and sc.format == fmt) return sc;
        // A different size: the old one goes once the work recorded so far is done.
        const done = s.rec.timeline.value;
        s.ctx.retire.after(&s.rec.timeline, done, .{ .heap_slot = .{ .heap = s.heap, .index = sc.sampled } });
        s.ctx.retire.after(&s.rec.timeline, done, .{ .heap_slot = .{ .heap = s.heap, .index = sc.storage } });
        s.ctx.retire.after(&s.rec.timeline, done, .{ .image = sc.id });
        s.scratch = null;
    }
    const id = try s.ctx.resources.createImage(s.ctx, "media: frame before fitting", .{ .format = fmt, .extent = .{ .width = f.width, .height = f.height }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
    const img = s.ctx.resources.get(.image, id);
    img.initBarrier(cmd, gpu.Scope.compute_write);
    s.scratch = .{ .id = id, .sampled = try s.heap.image(s.ctx, .sampled, img.handle, fmt), .storage = try s.heap.image(s.ctx, .storage, img.handle, fmt), .size = .{ f.width, f.height }, .format = fmt };
    return s.scratch.?;
}

/// Convert `f` into slot `fr` (fitted into the canvas if there is one) and publish
/// it at timeline time `pts`.
fn deliver(s: *VideoSource, f: Decoder.Frame, fr: Free, pts: i64) !void {
    if (s.extent.width == 0) try s.setup(f);
    const p = &s.pool[fr.slot];
    p.space = f.color.space;
    const cmd = try s.rec.begin(s.ctx);
    p.image.initBarrier(cmd, gpu.Scope.compute_write);
    s.heap.bind(cmd);
    // Fitted when there's a canvas, or when the frame doesn't match the slots made
    // for the first one (another file, or a mid-stream size or depth change): the
    // slots and the published extent stay as they are, never written out of
    // bounds or in another format.
    const fit = s.canvas != null or f.width != s.extent.width or f.height != s.extent.height or slotFormat(f) != p.image.format;
    const sync = if (fit) blk: {
        const sc = try s.scratchFor(cmd, f);
        const sy = try s.converter.record(cmd, s.heap, f, sc.storage);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
        s.heap.bind(cmd);
        s.recordFit(cmd, .{ .sampled = sc.sampled, .size = sc.size }, p.storage);
        break :blk sy;
    } else try s.converter.record(cmd, s.heap, f, p.storage);
    var waits: [2]vk.SemaphoreSubmitInfo = .{ sync.wait, undefined };
    var nw: usize = 1;
    if (fr.after > 0) {
        waits[1] = .{ .semaphore = s.consumer_timeline.semaphore, .value = fr.after, .stage_mask = gpu.Scope.compute_write.stage, .device_index = 0 }; // the conversion overwrites the slot
        nw = 2;
    }
    var value = s.rec.submit(s.ctx, waits[0..nw], &.{sync.signal}) catch |e| {
        s.converter.abandon(f);
        return e;
    };
    s.converter.submitted(f);
    if (s.interpolate.load(.acquire)) {
        if (s.interp == null) s.interp = try Interpolator.init(s.gpa, s.ctx, s.heap, .{ .width = s.extent.width, .height = s.extent.height, .slots = slots });
        value = try s.interp.?.flow(&s.rec, fr.slot, p.sampled, pts, s.flow_cut, f.color.space);
        s.flow_cut = false;
    } else {
        if (s.interp) |*it| it.slot_flow[fr.slot] = .{};
        s.flow_cut = true;
    }
    _ = s.decoded.fetchAdd(1, .monotonic);
    try s.publish(.{ .pts = pts, .slot = fr.slot, .value = value });
}

/// 8-bit sources fit RGBA8 exactly; deeper ones (10/12-bit, HDR) keep their
/// precision in RGBA16.
fn slotFormat(f: Decoder.Frame) vk.Format {
    return if (f.color.bit_depth > 8) .r16g16b16a16_unorm else .r8g8b8a8_unorm;
}

fn setup(s: *VideoSource, f: Decoder.Frame) !void {
    // A canvas holds frames of any depth (several files): RGBA16.
    if (s.canvas) |c| return s.setupSize(.{ .width = c[0], .height = c[1] }, s.canvasFormat());
    return s.setupSize(.{ .width = f.width, .height = f.height }, slotFormat(f));
}

/// Canvas slots: RGBA16 when a file is deeper than 8 bits, else RGBA8 (half the
/// memory).
fn canvasFormat(s: *const VideoSource) vk.Format {
    return if (s.deep) .r16g16b16a16_unorm else .r8g8b8a8_unorm;
}

fn setupSize(s: *VideoSource, ext: vk.Extent2D, format: vk.Format) !void {
    var made: usize = 0;
    errdefer for (s.pool[0..made]) |*p| {
        s.heap.release(p.sampled);
        s.heap.release(p.storage);
        s.ctx.resources.destroy(s.ctx, .image, p.image_id);
    };
    for (s.pool[0..s.ring]) |*p| {
        const id = try s.ctx.resources.createImage(s.ctx, "media: decoded RGBA slot", .{ .format = format, .extent = ext, .usage = .{ .storage = true, .sampled = true, .transfer_src = true }, .tiling = .device }); // transfer_src: screenshots (Video.capture)
        errdefer s.ctx.resources.destroy(s.ctx, .image, id);
        const img = s.ctx.resources.get(.image, id);
        const sampled = try s.heap.image(s.ctx, .sampled, img.handle, img.format);
        errdefer s.heap.release(sampled);
        p.* = .{ .image_id = id, .image = img, .sampled = sampled, .storage = try s.heap.image(s.ctx, .storage, img.handle, img.format) };
        made += 1;
    }
    // Publish the extent last: the consumer reads pool/extent after its first Ready.
    s.extent = ext;
}

test "edit list playback: spans in order, joins prerolled, timeline continuous" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    var conv = Converter.init(gpa, &single.ctx);
    defer conv.deinit();
    var consumer = try gpu.Recorder.init(&single.ctx, gpa, single.ctx.main);
    defer consumer.deinit(&single.ctx);
    // 30 frames at 30 fps (MKV ms: frame k at round(k·33.33) ms), keyframes every 10.
    // Two spans with joins in mid-GOP: frames 3–7, then 15–21 (edges on frame
    // times); looping, twice round.
    const ms = std.time.ns_per_ms;
    const list = try EditList.init(gpa, &.{ .{ .in = 100 * ms, .out = 267 * ms }, .{ .in = 500 * ms, .out = 733 * ms } });
    defer list.deinit(gpa);
    const s = try create(gpa, &dev, &heap, &conv, &consumer.timeline, @import("test_media").h264_gops, .{ .looping = true, .list = list });
    defer s.destroy();
    var got: std.ArrayList(i64) = .empty;
    defer got.deinit(gpa);
    // Consume as a display does: frames are held until shown (here: 6 in hand, the
    // oldest returned as each new one comes, at most one per 2 ms), so the decoder
    // runs ahead and idles — when the preroll works.
    var held: [6]u32 = undefined;
    var n_held: usize = 0;
    while (got.items.len < 24) {
        const r = s.poll() orelse {
            try std.testing.expect(!s.failed.load(.acquire));
            std.atomic.spinLoopHint();
            continue;
        };
        if (r.flush or r.eof) continue;
        try got.append(gpa, r.pts);
        if (n_held == held.len) {
            s.recycle(held[0], 0);
            std.mem.copyForwards(u32, held[0 .. held.len - 1], held[1..]);
            n_held -= 1;
        }
        held[n_held] = r.slot;
        n_held += 1;
        const until = sys.time.monotonicNs() + 2 * std.time.ns_per_ms;
        while (sys.time.monotonicNs() < until) std.atomic.spinLoopHint();
    }
    for (held[0..n_held]) |sl| s.recycle(sl, 0);
    // Frame times on the timeline: 5 + 7 frames per pass of 400 ms, each step
    // 33 ms, the joins included.
    var bad: usize = 0;
    for (got.items[1..], got.items[0 .. got.items.len - 1], 1..) |b, a, i| {
        const step = @as(f64, @floatFromInt(b - a)) / ms;
        if (@abs(step - 33.3) > 1.5) {
            std.debug.print("step {d}: {d:.1} ms ({d} → {d})\n", .{ i, step, @divTrunc(a, ms), @divTrunc(b, ms) });
            bad += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
    std.debug.print("joins: {d} prerolled, {d} seeked; first {d} ms\n", .{ s.joins_prerolled.load(.acquire), s.joins_seeked.load(.acquire), @divTrunc(got.items[0], ms) });
    try std.testing.expect(got.items[0] < 2 * ms);
    // The joins: span 0 → 1 inside a pass; span 1 → span 0 of the next pass.
    try std.testing.expect(s.joins_prerolled.load(.acquire) >= 2);
}

test "a project track: two files, a gap between, fitted into one canvas" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    var conv = Converter.init(gpa, &single.ctx);
    defer conv.deinit();
    var consumer = try gpu.Recorder.init(&single.ctx, gpa, single.ctx.main);
    defer consumer.deinit(&single.ctx);
    const tm = @import("test_media");
    const ms = std.time.ns_per_ms;
    // File 0 (320×180, 30 fps): frames 3–7 → timeline 0–167 ms. A 100 ms gap. File 1
    // (640×360, 60 fps): its first 6 frames → timeline 267–367 ms.
    const list = try EditList.init(gpa, &.{
        .{ .source = 0, .in = 100 * ms, .out = 267 * ms },
        .{ .source = EditList.gap, .in = 0, .out = 100 * ms },
        .{ .source = 1, .in = 0, .out = 100 * ms },
    });
    defer list.deinit(gpa);
    const s = try create(gpa, &dev, &heap, &conv, &consumer.timeline, tm.h264_gops, .{ .looping = false, .list = list, .paths = &.{ tm.h264_gops, tm.motion60 }, .canvas = .{ 480, 270 } });
    defer s.destroy();
    var got: std.ArrayList(i64) = .empty;
    defer got.deinit(gpa);
    // Pixels of the first frame (file 0, fitted: 480×270 is 1.5× 320×180, so it
    // fills the canvas) and of the gap's frame: opaque picture, transparent gap.
    var alpha: [2]?[2]u16 = .{ null, null }; // centre alpha, centre max(r,g,b)
    while (true) {
        const r = s.poll() orelse {
            try std.testing.expect(!s.failed.load(.acquire));
            std.atomic.spinLoopHint();
            continue;
        };
        if (r.flush) continue;
        if (r.eof) break;
        try got.append(gpa, @divTrunc(r.pts, ms));
        const which: ?usize = if (got.items.len == 1) 0 else if (got.items.len == 6) 1 else null;
        if (which) |k| {
            try s.rec.wait(&single.ctx, r.value);
            alpha[k] = try centrePixel(&single.ctx, &consumer, s.pool[r.slot].image);
        }
        s.recycle(r.slot, 0);
    }
    std.debug.print("canvas centre: frame {any}, gap {any} (alpha, brightest channel; 16-bit)\n", .{ alpha[0], alpha[1] });
    try std.testing.expectEqual(@as(u16, 0xffff), alpha[0].?[0]);
    try std.testing.expect(alpha[0].?[1] > 0x1000); // a picture, not black
    try std.testing.expectEqual(@as(u16, 0), alpha[1].?[0]);
    std.debug.print("project track frames (ms): {any}\n", .{got.items});
    try std.testing.expectEqual(@as(u32, 480), s.extent.width); // the canvas, not either file
    // 5 frames of file 0, the gap's transparent frame at 167, 6 frames of file 1 from 267.
    try std.testing.expectEqual(@as(usize, 12), got.items.len);
    try std.testing.expectEqual(@as(i64, 0), got.items[0]);
    try std.testing.expectEqual(@as(i64, 167), got.items[5]);
    try std.testing.expectEqual(@as(i64, 267), got.items[6]);
    try std.testing.expectApproxEqAbs(@as(f64, 350), @as(f64, @floatFromInt(got.items[11])), 2);
}

/// The centre texel of an RGBA16 slot image: alpha and the brightest channel.
fn centrePixel(ctx: *const gpu.Context, rec: *gpu.Recorder, img: *gpu.Image) ![2]u16 {
    return pixelAt(ctx, rec, img, img.extent.width / 2, img.extent.height / 2);
}

fn pixelAt(ctx: *const gpu.Context, rec: *gpu.Recorder, img: *gpu.Image, x: u32, y: u32) ![2]u16 {
    const buf_id = try ctx.resources.createBuffer(ctx, "test: texel readback", 8);
    defer ctx.resources.destroy(ctx, .buffer, buf_id);
    const buf = ctx.resources.get(.buffer, buf_id);
    const cmd = try rec.begin(ctx);
    gpu.barrier(cmd, gpu.Scope.compute_write, .{ .stage = .{ .copy = true }, .access = .{ .transfer_read = true } });
    const b, const off = gpu.Arena.bufferOf(buf.range_);
    cmd.copyImageToBuffer(img.handle, gpu.Image.layout, b, &.{.{
        .buffer_offset = off,
        .buffer_row_length = 0,
        .buffer_image_height = 0,
        .image_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 },
        .image_offset = .{ .x = @intCast(x), .y = @intCast(y), .z = 0 },
        .image_extent = .{ .width = 1, .height = 1, .depth = 1 },
    }});
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    const px: *const [4]u16 = @ptrCast(@alignCast(buf.mapped.ptr));
    return .{ px[3], @max(px[0], @max(px[1], px[2])) };
}
