//! One decoded video stream, any number of views.
//!
//!   media.VideoSource (decode thread) ──ready ring──► VideoStream ──► Video views
//!                     ◄──free ring (slot, after)───              (one per layer)
//!
//! The stream owns the decode thread and everything about *where* playback is: seek
//! generations, the play mode (hold / follow a clock), the landing point. Views own
//! *when* to show what on their output: each has its own FrameQueue (pacing against
//! its own vsync), so a 60 Hz and a 144 Hz output each blend/hold correctly.
//!
//! Every decoded frame is pushed to every view's queue. A slot goes back to the
//! decoder only when every view has culled it, after the latest GPU read among them
//! (per-slot ref count + max read value: views share the device's timeline).
//! A slow view therefore holds the stream back — the frames it hasn't shown can't be
//! overwritten under it.
//!
//! Views sample the slots through the stream device's heap, so they live on that
//! device (asserted). Feeding views on another GPU means exporting slots to it — an
//! extension of this type, not a different one.
//!
//! Lifetime: views are layers (destroyed with their layer tree). When the last view
//! goes the stream destroys itself and calls `on_destroy` (the Player goes with it).
const VideoStream = @This();
const std = @import("std");
const rt_mod = @import("root.zig");
const gpu = @import("gpu");
const media = @import("media");
const Video = @import("Video.zig");
const vk = gpu.vk;
const log = std.log.scoped(.video);

const n_slots = media.VideoSource.slots;

pub const Mode = enum { hold, follow };

/// A media-time source: media time (ns) audible at monotonic instant `t`, or null
/// when not running.
pub const Clock = struct {
    ctx: *anyopaque,
    at: *const fn (ctx: *anyopaque, t: i64) ?i64,
};

rt: *rt_mod.Runtime,
device: *rt_mod.Device,
source: *media.VideoSource,
views: std.ArrayList(*Video) = .empty,
extent: ?vk.Extent2D = null,
sampled: [n_slots]gpu.Heap.Index = undefined,
/// Decode-timeline value at which each slot's frame is converted.
slot_ready: [n_slots]u64 = @splat(0),
/// Views still holding each slot, and the latest device-timeline value that read it.
slot_refs: [n_slots]u32 = @splat(0),
slot_read: [n_slots]u64 = @splat(0),

/// hold: views show the landing frame only (start, after a seek, paused).
/// follow: views show the mix for `clock` (null = free-running monotonic clock).
mode: Mode = .hold,
clock: ?Clock = null,
/// Free-running: monotonic ns at which media time `landed` (or 0) is shown.
start_ns: ?i64 = null,
/// Frame time the first view drew at the current position; null until then.
landed: ?i64 = null,
/// Seek generation whose flush hasn't arrived: frames until then are recycled unseen.
awaiting: ?u32 = null,
/// The decode thread reported end of stream.
eof: bool = false,
received: u64 = 0,
on_destroy: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void } = null,
destroying: bool = false,

pub const Options = struct {
    path: []const u8,
    looping: bool = true,
    /// What plays (media.EditList, copied); null: the whole file.
    list: ?media.EditList = null,
    /// The files the list's spans name; null: just `path`.
    paths: ?[]const []const u8 = null,
    /// Fit frames into this size (a project's canvas).
    canvas: ?[2]u32 = null,
    /// A file is deeper than 8 bits (the canvas slots keep it).
    deep: bool = true,
    /// Decoded-frame slots (see media.VideoSource.Options.ring).
    ring: u32 = media.VideoSource.slots,
    /// Follow the monotonic clock right away (no Player driving it).
    free_running: bool = true,
};

pub fn create(rt: *rt_mod.Runtime, device: *rt_mod.Device, o: Options) !*VideoStream {
    try rt.streams.ensureUnusedCapacity(rt.gpa, 1);
    const s = try rt.gpa.create(VideoStream);
    errdefer rt.gpa.destroy(s);
    const source = try media.VideoSource.create(rt.gpa, try device.mediaDevice(), &device.heap, try device.converter(), &device.rec.timeline, o.path, .{ .looping = o.looping, .list = o.list, .paths = o.paths, .canvas = o.canvas, .deep = o.deep, .ring = o.ring });
    s.* = .{ .rt = rt, .device = device, .source = source, .mode = if (o.free_running) .follow else .hold };
    rt.streams.appendAssumeCapacity(s);
    s.source.ready_ev.watch(&rt.loop);
    return s;
}

/// Destroys every view (their layers), which destroys the stream.
pub fn destroy(s: *VideoStream) void {
    if (s.views.items.len == 0) return s.free();
    // The last view going frees the stream: don't look at it after that.
    while (true) {
        const n = s.views.items.len;
        if (n == 0) return;
        s.views.items[n - 1].destroy();
        if (n == 1) return;
    }
}

/// A new view of this stream: a layer under `parent` (on the stream's device).
pub fn addView(s: *VideoStream, parent: *rt_mod.Layer, o: Video.Options) !*Video {
    std.debug.assert(parent.device == s.device);
    return Video.create(s, parent, o);
}

pub fn attach(s: *VideoStream, v: *Video) !void {
    try s.views.append(s.rt.gpa, v);
}

/// A view is going away: release what it holds; the last one takes the stream.
pub fn detach(s: *VideoStream, v: *Video) void {
    for (s.views.items, 0..) |x, i| if (x == v) {
        _ = s.views.swapRemove(i);
        break;
    };
    if (s.views.items.len == 0) s.free();
}

fn free(s: *VideoStream) void {
    const rt = s.rt;
    for (rt.streams.items, 0..) |x, i| if (x == s) {
        _ = rt.streams.swapRemove(i);
        break;
    };
    s.source.ready_ev.unwatch(&rt.loop);
    s.source.destroy();
    s.views.deinit(rt.gpa);
    if (s.on_destroy) |h| h.f(h.ctx);
    rt.gpa.destroy(s);
}

/// A view no longer needs `slot` (culled); `read` = last timeline value it read it at.
pub fn release(s: *VideoStream, slot: u32, read: u64) void {
    s.slot_read[slot] = @max(s.slot_read[slot], read);
    s.slot_refs[slot] -= 1;
    if (s.slot_refs[slot] == 0) s.recycle(slot);
}

fn recycle(s: *VideoStream, slot: u32) void {
    s.source.recycle(slot, s.slot_read[slot]);
    s.slot_read[slot] = 0;
}

/// Owner commands.
pub fn hold(s: *VideoStream) void {
    s.mode = .hold;
}

pub fn follow(s: *VideoStream, clock: ?Clock) void {
    s.mode = .follow;
    s.clock = clock;
    s.start_ns = null;
}

/// Seek every view. Holds until the decode thread lands; `landed` is null until the
/// first frame at the new position is drawn by any view.
pub fn seek(s: *VideoStream, ns: i64, how: media.VideoSource.SeekMode) !void {
    s.mode = .hold;
    s.landed = null;
    s.eof = false;
    s.awaiting = s.source.requestSeek(ns, how);
    for (s.views.items) |v| try v.flush();
}

/// Duration of the stream's file in ns (0 if unknown).
pub fn durationNs(s: *const VideoStream) i64 {
    return s.source.duration_ns; // the first file's container metadata, fixed after open
}

/// All views showed their last frame after end of stream.
pub fn finished(s: *const VideoStream) bool {
    if (!s.eof) return false;
    for (s.views.items) |v| if (!v.finished) return false;
    return true;
}

/// Media time a view should show at its scanout, or null for nothing to show.
pub fn target(s: *VideoStream, first_queued: ?i64, scanout_ns: i64) ?i64 {
    return switch (s.mode) {
        .hold => s.landed orelse first_queued,
        .follow => if (s.clock) |c| c.at(c.ctx, scanout_ns) else blk: {
            if (s.start_ns == null) s.start_ns = scanout_ns - (s.landed orelse 0);
            break :blk scanout_ns - s.start_ns.?;
        },
    };
}

/// Per tick, before layers draw: move decoded frames into every view's queue.
pub fn update(s: *VideoStream) !void {
    s.source.ready_ev.signaled = false;
    if (s.source.failed.load(.acquire)) return error.DecodeFailed;
    while (s.views.items.len > 0 and s.allHaveRoom()) {
        const r = s.source.poll() orelse break;
        if (r.flush) {
            if (s.awaiting != null and s.awaiting.? == r.value) s.awaiting = null; // new position starts here
            continue;
        }
        if (s.awaiting != null) {
            // From a position we've already left (or its EOF): back unseen.
            if (!r.eof) s.recycle(r.slot);
            continue;
        }
        if (r.eof) {
            s.eof = true;
            for (s.views.items) |v| v.queue.finish();
            break;
        }
        if (s.extent == null) {
            s.extent = s.source.extent; // published before the first Ready (Spsc release/acquire)
            const n = s.source.ring;
            for (s.sampled[0..n], s.source.pool[0..n]) |*i, p| i.* = p.sampled;
            log.debug("stream {d}x{d}", .{ s.extent.?.width, s.extent.?.height });
        }
        s.slot_ready[r.slot] = r.value;
        s.slot_refs[r.slot] = @intCast(s.views.items.len);
        for (s.views.items) |v| std.debug.assert(v.queue.push(.{ .pts = r.pts, .id = r.slot }));
        s.received += 1;
    }
    for (s.views.items) |v| v.update();
}

fn allHaveRoom(s: *const VideoStream) bool {
    for (s.views.items) |v| if (v.queue.full()) return false;
    return true;
}
