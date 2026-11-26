//! Tiny spinlock for short critical sections shared by the runtime thread and worker
//! threads (allocator bookkeeping, descriptor-slot free lists). Never held across
//! blocking calls.
const SpinLock = @This();
const std = @import("std");

locked: std.atomic.Value(bool) = .init(false),

pub fn lock(self: *SpinLock) void {
    while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

pub fn unlock(self: *SpinLock) void {
    self.locked.store(false, .release);
}
