//! Video decode on its own thread.
//!
//! The thread owns the Decoder, its own Recorder (command pools are per thread) and a
//! small io_uring loop it sleeps on. It decodes, converts each frame through the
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
const VideoSource = @This();
const std = @import("std");
const log = std.log.scoped(.video);
const sys = @import("sys");
const gpu = @import("gpu");
const Decoder = @import("Decoder.zig");
const Device = @import("Device.zig");
const Converter = @import("Converter.zig");
const Interpolator = @import("Interpolator.zig");
const vk = gpu.vk;
const linux = std.os.linux;

pub const slots = 8;

pub const Ready = struct {
    /// Media time, loop passes included.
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
decoder: *Decoder,
/// Consumer's timeline (waited on before overwriting a returned slot).
consumer_timeline: *const gpu.Timeline,
/// At the end, rewind and go on (timestamps keep increasing: pts_offset);
/// switchable any time (the decode thread reads it at the end).
looping: std.atomic.Value(bool),

thread: std.Thread = undefined,
/// Written by the thread before the first Ready is published.
pool: [slots]Slot = undefined,
extent: vk.Extent2D = .{ .width = 0, .height = 0 },
/// Thread-owned recorder; `timeline` is its timeline (stable address).
rec: gpu.Recorder = undefined,

ready: sys.Spsc(Ready, 16) = .{},
free: sys.Spsc(Free, 16) = .{},
/// Consumer wakeup (frames ready) / thread wakeup (slots freed, stop).
/// Consumer wakeup (frames ready) — the consumer watches it on its loop.
ready_ev: sys.EventFd,
/// Thread wakeup (slots freed, seek, stop) — the thread waits on it.
wake_ev: sys.EventFd,
stop: std.atomic.Value(bool) = .init(false),
/// Seek requests: target media time + generation (consumer bumps, thread follows).
seek_target: std.atomic.Value(i64) = .init(0),
seek_exact: std.atomic.Value(bool) = .init(false),
seek_gen: std.atomic.Value(u32) = .init(0),
failed: std.atomic.Value(bool) = .init(false),
/// Motion between consecutive frames for interpolation (Interpolator), measured
/// on this thread while `interpolate` is on; made at the stream's size on first use.
interpolate: std.atomic.Value(bool) = .init(false),
interp: ?Interpolator = null,
/// The next frame doesn't follow the last one delivered (start, seek, loop, flow
/// was off): no motion to measure against.
flow_cut: bool = true,
decoded: std.atomic.Value(u64) = .init(0),

pub const Options = struct {
    looping: bool = true,
};

/// Opens the stream on the calling thread (so errors surface here), then starts the
/// decode thread. `consumer_timeline` must outlive the source.
pub fn create(gpa: std.mem.Allocator, device: *Device, heap: *gpu.Heap, converter: *Converter, consumer_timeline: *const gpu.Timeline, path: []const u8, o: Options) !*VideoSource {
    const s = try gpa.create(VideoSource);
    errdefer gpa.destroy(s);
    s.* = .{
        .gpa = gpa,
        .ctx = device.ctx,
        .heap = heap,
        .converter = converter,
        .decoder = try Decoder.open(gpa, device, path),
        .consumer_timeline = consumer_timeline,
        .looping = .init(o.looping),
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
    s.rec.deinit(s.ctx);
    s.decoder.close();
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

/// Consumer: seek to media time `ns`. Returns the seek generation: the `flush` Ready
/// with `value` == that generation marks where frames of this position begin (rapid
/// seeks coalesce: earlier generations may never get a flush). Frames before it are
/// from earlier positions.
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

fn loop(s: *VideoSource) !void {
    var ring = sys.Loop.init(4);
    defer ring.deinit();
    var pts_offset: i64 = 0;
    var seen_gen: u32 = 0;
    var drop_before: ?i64 = null;

    while (!s.stop.load(.acquire)) {
        const gen = s.seek_gen.load(.acquire);
        if (gen != seen_gen) {
            seen_gen = gen;
            const target = s.seek_target.load(.acquire);
            try s.decoder.seek(@max(0, target - pts_offset));
            if (s.seek_exact.load(.acquire)) {
                drop_before = target;
                s.decoder.skipNonRef(true);
            } else {
                drop_before = null;
                s.decoder.skipNonRef(false);
            }
            s.flow_cut = true;
            while (!s.ready.push(.{ .pts = target, .slot = 0, .value = gen, .flush = true })) std.atomic.spinLoopHint();
            s.ready_ev.poke();
        }
        const fr = s.free.pop() orelse {
            // Sleep in io_uring until the consumer returns a slot or asks us to stop.
            s.wake_ev.wait(&ring);
            continue;
        };
        const f = try s.decoder.next() orelse {
            std.debug.assert(s.free.push(fr));
            if (!s.looping.load(.acquire)) {
                while (!s.ready.push(.{ .pts = 0, .slot = 0, .value = 0, .eof = true })) std.atomic.spinLoopHint();
                s.ready_ev.poke();
                // Idle until stopped or a seek (seeking back after the end is allowed).
                while (!s.stop.load(.acquire) and s.seek_gen.load(.acquire) == seen_gen) {
                    s.wake_ev.wait(&ring);
                }
                continue;
            }
            pts_offset += s.decoder.durationNs();
            s.flow_cut = true;
            try s.decoder.rewind();
            continue;
        };
        defer s.decoder.release(f);
        if (drop_before) |t| {
            const pts = f.pts_ns + pts_offset;
            // Decode everything again for the last stretch so the target frame itself
            // (which may be a non-reference frame) is decoded.
            if (pts + 300 * std.time.ns_per_ms >= t) s.decoder.skipNonRef(false);
            if (pts + 1_000_000 < t) {
                std.debug.assert(s.free.push(fr)); // before the seek target: not delivered
                continue;
            }
            drop_before = null;
            s.decoder.skipNonRef(false);
        }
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
        const pts = f.pts_ns + pts_offset;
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
