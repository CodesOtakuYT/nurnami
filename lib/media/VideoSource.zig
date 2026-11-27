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
/// Metadata (duration) from any thread. The decode thread plays on it and on
/// `second` in turn (prerolling on the other).
decoder: *Decoder,
second: *Decoder,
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
};

/// Opens the stream on the calling thread (so errors surface here), then starts the
/// decode thread. `consumer_timeline` must outlive the source.
pub fn create(gpa: std.mem.Allocator, device: *Device, heap: *gpu.Heap, converter: *Converter, consumer_timeline: *const gpu.Timeline, path: []const u8, o: Options) !*VideoSource {
    const s = try gpa.create(VideoSource);
    errdefer gpa.destroy(s);
    const dec = try Decoder.open(gpa, device, path);
    errdefer dec.close();
    const second = try Decoder.open(gpa, device, path);
    errdefer second.close();
    const list = if (o.list) |l| try l.clone(gpa) else try EditList.whole(gpa, dec.durationNs());
    s.* = .{
        .gpa = gpa,
        .ctx = device.ctx,
        .heap = heap,
        .converter = converter,
        .decoder = dec,
        .second = second,
        .consumer_timeline = consumer_timeline,
        .looping = .init(o.looping),
        .next_list = list,
        .ready_ev = try sys.EventFd.init(),
        .wake_ev = try sys.EventFd.init(),
    };
    s.rec = try gpu.Recorder.init(s.ctx, s.gpa, s.ctx.main);
    // All slots start free.
    for (0..slots) |i| _ = s.free.push(.{ .slot = @intCast(i), .after = 0 });
    s.thread = try sys.thread.spawn("decode", run, .{s});
    return s;
}

pub fn destroy(s: *VideoSource) void {
    s.stop.store(true, .release);
    s.wake_ev.poke();
    s.thread.join();
    s.ctx.device.deviceWaitIdle() catch {};
    if (s.interp) |*it| it.deinit();
    if (s.extent.width != 0) for (&s.pool) |*p| {
        s.heap.release(p.sampled);
        s.heap.release(p.storage);
        s.ctx.resources.destroy(s.ctx, .image, p.image_id);
    };
    if (s.next_list) |l| l.deinit(s.gpa);
    s.rec.deinit(s.ctx);
    s.decoder.close();
    s.second.close();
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
    s.loop() catch |e| {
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
    cur: *Decoder,
    pre: *Decoder,
    /// Frames before this source time aren't delivered (an exact landing).
    drop_before: ?i64 = null,
    /// A frame to deliver before decoding more (a preroll's held frame after a swap).
    first: ?Decoder.Frame = null,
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
        if (p.preroll == .ready) p.pre.release(p.preroll.ready.frame);
        p.preroll = .idle;
    }

    fn dropFirst(p: *Play) void {
        if (p.first) |f| p.cur.release(f);
        p.first = null;
    }
};

fn loop(s: *VideoSource) !void {
    var ring = sys.Loop.init(4);
    defer ring.deinit();
    var seen_gen: u32 = 0;
    var p: Play = .{ .list = undefined, .cur = s.decoder, .pre = s.second };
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
    try p.cur.seek(p.list.spans[0].in);
    p.drop_before = p.list.spans[0].in;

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
            p.span = l.span;
            p.pass = l.pass;
            p.dropFirst();
            p.dropPreroll();
            try p.cur.seek(@max(0, l.source));
            if (s.seek_exact.load(.acquire)) {
                p.drop_before = l.source;
                p.cur.skipNonRef(true);
            } else {
                p.drop_before = null;
                p.cur.skipNonRef(false);
            }
            s.flow_cut = true;
            while (!s.ready.push(.{ .pts = target, .slot = 0, .value = gen, .flush = true })) std.atomic.spinLoopHint();
            s.ready_ev.poke();
        }
        const fr = s.free.pop() orelse {
            // Slots full: preroll the next span meanwhile, else sleep until a slot
            // returns, a seek, or stop.
            if (!try s.prerollStep(&p)) s.wake_ev.wait(&ring);
            continue;
        };
        const f = if (p.first) |x| blk: {
            p.first = null;
            break :blk x;
        } else try p.cur.next() orelse {
            std.debug.assert(s.free.push(fr));
            if (!try s.join(&p)) try s.ended(&ring, seen_gen);
            continue;
        };
        const sp = p.list.spans[p.span];
        if (f.pts_ns >= sp.out) {
            p.cur.release(f);
            std.debug.assert(s.free.push(fr));
            if (!try s.join(&p)) try s.ended(&ring, seen_gen);
            continue;
        }
        defer p.cur.release(f);
        if (p.drop_before) |t| {
            // Decode everything again for the last stretch so the target frame itself
            // (which may be a non-reference frame) is decoded.
            if (f.pts_ns + 300 * std.time.ns_per_ms >= t) p.cur.skipNonRef(false);
            if (f.pts_ns + 1_000_000 < t) {
                std.debug.assert(s.free.push(fr)); // before the target: not delivered
                continue;
            }
            p.drop_before = null;
            p.cur.skipNonRef(false);
        }
        try s.deliver(f, fr, p.list.timelineOf(p.pass, p.span, f.pts_ns));
        // The preroll goes on alongside (a step per frame delivered; more while the
        // slots are full), so it's ready however the consumer paces us.
        _ = try s.prerollStep(&p);
    }
}

/// The span ended: on to the next — a swap to the ready preroll, else a seek.
/// False at the end (not looping).
fn join(s: *VideoSource, p: *Play) !bool {
    const n = p.list.next(p.pass, p.span, s.looping.load(.acquire)) orelse return false;
    s.flow_cut = true;
    switch (p.preroll) {
        .ready => |r| if (r.at.pass == n.pass and r.at.span == n.span) {
            std.mem.swap(*Decoder, &p.cur, &p.pre);
            p.first = r.frame;
            p.preroll = .idle;
            p.span = n.span;
            p.pass = n.pass;
            p.drop_before = null;
            _ = s.joins_prerolled.fetchAdd(1, .monotonic);
            return true;
        },
        else => {},
    }
    p.dropPreroll();
    p.span = n.span;
    p.pass = n.pass;
    const in = p.list.spans[n.span].in;
    try p.cur.seek(in);
    p.cur.skipNonRef(true);
    p.drop_before = in;
    _ = s.joins_seeked.fetchAdd(1, .monotonic);
    return true;
}

/// One step of prerolling the span after the current one (seek, or decode a frame
/// towards its start). False when there's nothing to do.
fn prerollStep(s: *VideoSource, p: *Play) !bool {
    const n = p.list.next(p.pass, p.span, s.looping.load(.acquire)) orelse {
        p.dropPreroll();
        return false;
    };
    const want: Play.Target = .{ .pass = n.pass, .span = n.span };
    const in = p.list.spans[n.span].in;
    switch (p.preroll) {
        .idle => {
            try p.pre.seek(in);
            p.pre.skipNonRef(true);
            p.preroll = .{ .decoding = want };
            return true;
        },
        .decoding => |t| {
            if (t.pass != want.pass or t.span != want.span) {
                p.preroll = .idle; // the list or looping changed: start over
                return true;
            }
            const f = try p.pre.next() orelse {
                p.preroll = .{ .failed = t };
                return false;
            };
            if (f.pts_ns + 300 * std.time.ns_per_ms >= in) p.pre.skipNonRef(false);
            if (f.pts_ns + 1_000_000 < in) {
                p.pre.release(f);
                return true;
            }
            p.pre.skipNonRef(false);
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
    while (!s.ready.push(.{ .pts = 0, .slot = 0, .value = 0, .eof = true })) std.atomic.spinLoopHint();
    s.ready_ev.poke();
    while (!s.stop.load(.acquire) and s.seek_gen.load(.acquire) == seen_gen and !s.looping.load(.acquire)) {
        s.wake_ev.wait(ring);
    }
}

/// Convert `f` into slot `fr` and publish it at timeline time `pts`.
fn deliver(s: *VideoSource, f: Decoder.Frame, fr: Free, pts: i64) !void {
    if (s.extent.width == 0) try s.setup(f);
    const p = &s.pool[fr.slot];
    p.space = f.color.space;
    const cmd = try s.rec.begin(s.ctx);
    p.image.initBarrier(cmd, gpu.Scope.compute_write);
    s.heap.bind(cmd);
    const sync = try s.converter.record(cmd, s.heap, f, p.storage);
    var waits: [2]vk.SemaphoreSubmitInfo = .{ sync.wait, undefined };
    var nw: usize = 1;
    if (fr.after > 0) {
        waits[1] = .{ .semaphore = s.consumer_timeline.semaphore, .value = fr.after, .stage_mask = gpu.Scope.compute_write.stage, .device_index = 0 }; // the conversion overwrites the slot
        nw = 2;
    }
    var value = try s.rec.submit(s.ctx, waits[0..nw], &.{sync.signal});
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
    while (!s.ready.push(.{ .pts = pts, .slot = fr.slot, .value = value })) std.atomic.spinLoopHint();
    s.ready_ev.poke();
}

/// 8-bit sources fit RGBA8 exactly; deeper ones (10/12-bit, HDR) keep their
/// precision in RGBA16.
fn slotFormat(f: Decoder.Frame) vk.Format {
    return if (f.color.bit_depth > 8) .r16g16b16a16_unorm else .r8g8b8a8_unorm;
}

fn setup(s: *VideoSource, f: Decoder.Frame) !void {
    const ext: vk.Extent2D = .{ .width = f.width, .height = f.height };
    for (&s.pool) |*p| {
        p.image_id = try s.ctx.resources.createImage(s.ctx, "media: decoded RGBA slot", .{ .format = slotFormat(f), .extent = ext, .usage = .{ .storage = true, .sampled = true, .transfer_src = true }, .tiling = .device }); // transfer_src: screenshots (Video.capture)
        p.image = s.ctx.resources.get(.image, p.image_id);
        p.sampled = try s.heap.image(s.ctx, .sampled, p.image.handle, p.image.format);
        p.storage = try s.heap.image(s.ctx, .storage, p.image.handle, p.image.format);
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
