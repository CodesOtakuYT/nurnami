//! The one removal queue for GPU resources: a resource still read by submitted work
//! is handed here with the timeline point after which it is unused, and freed when
//! the GPU passes it. Never blocks — `collect` (run at the start of every recorded
//! command buffer, and by owners that want it sooner) frees what completed.
//! Owned by `Context` (`ctx.retire`); thread-safe like `ctx.memory`.
const Retire = @This();
const std = @import("std");
const vk = @import("vulkan");
const SpinLock = @import("sys").SpinLock;
const Context = @import("Context.zig");
const Heap = @import("Heap.zig");
const Resources = @import("Resources.zig");
const Timeline = @import("Timeline.zig");

pub const Item = union(enum) {
    /// Descriptor heap slot(s) (`run` > 1 for multi-slot YCbCr descriptors).
    heap_slot: struct { heap: *Heap, index: Heap.Index },
    image: Resources.ImageId,
    buffer: Resources.BufferId,
    shader: Resources.ShaderId,
    /// A semaphore pending submissions still wait on or signal.
    semaphore: Resources.Id(.semaphore),
};

const Entry = struct { semaphore: vk.Semaphore, value: u64, item: Item };

gpa: std.mem.Allocator,
entries: std.ArrayList(Entry) = .empty,
lock: SpinLock = .{},

pub fn init(gpa: std.mem.Allocator) Retire {
    return .{ .gpa = gpa };
}

/// Free `item` once `timeline` reaches `value`.
pub fn after(self: *Retire, timeline: *const Timeline, value: u64, item: Item) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.entries.append(self.gpa, .{ .semaphore = timeline.semaphore, .value = value, .item = item }) catch @panic("oom");
}

/// Items waiting for the GPU.
pub fn pending(self: *Retire) usize {
    self.lock.lock();
    defer self.lock.unlock();
    return self.entries.items.len;
}

/// Free everything whose point has passed (non-blocking).
pub fn collect(self: *Retire, ctx: *const Context) void {
    while (self.collectBatch(ctx)) {}
}

/// One batch; true if the batch was full (more may be done).
fn collectBatch(self: *Retire, ctx: *const Context) bool {
    var done: [64]Entry = undefined;
    var n: usize = 0;
    {
        self.lock.lock();
        defer self.lock.unlock();
        var i: usize = 0;
        while (i < self.entries.items.len and n < done.len) {
            const e = self.entries.items[i];
            const reached = ctx.device.getSemaphoreCounterValue(e.semaphore) catch 0;
            if (reached >= e.value) {
                done[n] = e;
                n += 1;
                _ = self.entries.swapRemove(i);
            } else i += 1;
        }
    }
    for (done[0..n]) |*e| free(ctx, &e.item); // outside the lock: frees may take others
    return n == done.len;
}

/// Shutdown: the device is idle (timelines may already be gone) — free everything.
pub fn drain(self: *Retire, ctx: *const Context) void {
    ctx.device.deviceWaitIdle() catch {};
    for (self.entries.items) |*e| free(ctx, &e.item);
    self.entries.deinit(self.gpa);
}

fn free(ctx: *const Context, item: *Item) void {
    switch (item.*) {
        .heap_slot => |h| h.heap.release(h.index),
        .image => |id| ctx.resources.destroy(ctx, .image, id),
        .buffer => |id| ctx.resources.destroy(ctx, .buffer, id),
        .shader => |id| ctx.resources.destroy(ctx, .shader, id),
        .semaphore => |id| ctx.resources.destroy(ctx, .semaphore, id),
    }
}
