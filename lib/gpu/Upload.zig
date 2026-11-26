//! The upload ring: per-frame data the CPU writes and the GPU reads once (text glyph
//! instances, per-draw parameters, …). One ring per device in an Arena slice, the
//! positions from `sys.RingAllocator` tagged with the timeline point of the
//! submission that reads them; reclaimed in order once the GPU passes those points.
//! A full ring waits for its oldest tag (backpressure, logged) — it never overwrites
//! what the GPU may still read. Owned by `Context` (`ctx.upload`).
const Upload = @This();
const std = @import("std");
const vk = @import("vulkan");
const sys = @import("sys");
const Context = @import("Context.zig");
const Arena = @import("Arena.zig");
const Timeline = @import("Timeline.zig");
const log = std.log.scoped(.gpu);

pub const size: u64 = 16 << 20;

pub const Chunk = struct { mapped: []u8, address: vk.DeviceAddress };

const Tag = struct { semaphore: vk.Semaphore, value: u64 };

gpa: std.mem.Allocator,
slice: Arena.Slice,
ring: sys.RingAllocator(Tag) = .init(size),
lock: sys.SpinLock = .{},
stalls: u64 = 0,

pub fn init(ctx: *const Context, gpa: std.mem.Allocator) !Upload {
    return .{ .gpa = gpa, .slice = try ctx.arena.alloc(ctx, .storage, size, 256) };
}

pub fn deinit(self: *Upload, ctx: *const Context) void {
    ctx.arena.free(self.slice);
    self.ring.deinit(self.gpa);
}

/// `n` bytes aligned to `alignment`, read by the submission that reaches `value` on
/// `timeline`.
pub fn alloc(self: *Upload, ctx: *const Context, n: u64, alignment: u64, timeline: *const Timeline, value: u64) !Chunk {
    self.lock.lock();
    defer self.lock.unlock();
    const tag: Tag = .{ .semaphore = timeline.semaphore, .value = value };
    while (true) {
        _ = self.ring.reclaim(ctx, done);
        if (try self.ring.alloc(self.gpa, n, alignment, tag)) |off| return .{ .mapped = self.slice.mapped[off..][0..n], .address = self.slice.address + off };
        // Full of work the GPU hasn't finished: wait for the oldest.
        const old = self.ring.oldest().?;
        self.stalls += 1;
        log.warn("upload ring full ({d} MB in flight): waiting for the GPU", .{size >> 20});
        const t: Timeline = .{ .semaphore = old.semaphore };
        try t.wait(ctx, old.value);
    }
}

fn done(ctx: *const Context, t: Tag) bool {
    const reached = ctx.device.getSemaphoreCounterValue(t.semaphore) catch return false;
    return reached >= t.value;
}

test "the ring wraps and reclaims once the GPU passes each tag" {
    const gpa = std.testing.allocator;
    var single: @import("root.zig").Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var rec = try @import("Recorder.zig").init(ctx, ctx.main);
    defer rec.deinit(ctx);
    // 4 MB per frame for 12 frames = 48 MB through a 16 MB ring: only works if
    // completed frames are reclaimed (each frame's submission signals its tag).
    var addresses: [12]vk.DeviceAddress = undefined;
    for (&addresses) |*a| {
        const value = rec.timeline.value + 1;
        const c = try ctx.upload.alloc(ctx, 4 << 20, 256, &rec.timeline, value);
        @memset(c.mapped, 0xAB);
        a.* = c.address;
        _ = try rec.begin(ctx);
        _ = try rec.submit(ctx, &.{}, &.{});
    }
    try rec.wait(ctx, rec.timeline.value);
    try std.testing.expectEqual(addresses[0], addresses[4]); // wrapped to the same place
}
