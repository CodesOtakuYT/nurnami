//! A recorder's upload ring: per-frame data the CPU writes and that recorder's
//! submissions read (glyph/quad instances, per-draw parameters, …). Owned by its
//! `Recorder` — allocations are tagged with the value the open command buffer will
//! signal (known by construction, see Recorder.upload), and reclaimed in that
//! timeline's own signal order: no cross-thread contention, no head-of-line blocking
//! behind another queue's work. The ring is a range of the arena; the positions are
//! `sys.RingAllocator`. A full ring waits for its oldest tag (backpressure, logged).
const Upload = @This();
const std = @import("std");
const vk = @import("vulkan");
const sys = @import("sys");
const Context = @import("Context.zig");
const Arena = @import("Arena.zig");
const Timeline = @import("Timeline.zig");
const log = std.log.scoped(.gpu);

pub const size: u64 = 8 << 20;

pub const Chunk = struct { mapped: []u8, address: vk.DeviceAddress };

slice: Arena.Slice,
ring: sys.RingAllocator(u64) = .init(size),
stalls: u64 = 0,

pub fn init(ctx: *const Context) !Upload {
    return .{ .slice = try ctx.arena.alloc(ctx, .storage, size, 256) };
}

/// Bytes in flight (written, not yet passed by the GPU).
pub fn inFlight(self: *const Upload) u64 {
    return self.ring.head - self.ring.tail;
}

pub fn deinit(self: *Upload, ctx: *const Context, gpa: std.mem.Allocator) void {
    ctx.arena.free(self.slice);
    self.ring.deinit(gpa);
}

/// `n` bytes for the submission that signals `value` on `timeline`.
pub fn alloc(self: *Upload, ctx: *const Context, gpa: std.mem.Allocator, timeline: *const Timeline, value: u64, n: u64, alignment: u64) !Chunk {
    while (true) {
        const reached = try timeline.completed(ctx);
        _ = self.ring.reclaim(reached, done);
        if (try self.ring.alloc(gpa, n, alignment, value)) |off| return .{ .mapped = self.slice.mapped[off..][0..n], .address = self.slice.address + off };
        const oldest = self.ring.oldest().?;
        // Full of this very submission's data: waiting would wait for ourselves.
        if (oldest >= value) std.debug.panic("upload ring: one submission needs more than {d} MB", .{size >> 20});
        self.stalls += 1;
        log.warn("upload ring full ({d} MB in flight): waiting for the GPU", .{size >> 20});
        try timeline.wait(ctx, oldest);
    }
}

fn done(reached: u64, tag: u64) bool {
    return tag <= reached;
}
