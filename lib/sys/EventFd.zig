//! The one wakeup primitive between threads (and from the kernel, e.g. DRM syncobj
//! eventfds) and an io_uring loop. Counter semantics: pokes coalesce.
//!
//!   poke()             any thread: signal.
//!   watch(loop)        persistent: `signaled` is set on each wakeup and the read is
//!                      re-armed in its completion — owners just check/clear `signaled`.
//!   arm(loop, cb)      one-shot: `cb` runs once on the next signal.
//!   wait(loop)         block this thread's loop until signaled (worker threads).
//!   unwatch(loop)      stop a watch: completes the pending read (pokes) and drains
//!                      it, so the EventFd can be freed safely.
const EventFd = @This();
const std = @import("std");
const linux = std.os.linux;
const Loop = @import("root.zig").Loop;
const Op = @import("root.zig").Op;

fd: linux.fd_t,
op: Op = .{ .callback = onRead },
count: u64 = 0,
/// A read is queued on some loop.
armed: bool = false,
/// Set by every completion (watch/arm/wait); owners clear it.
signaled: bool = false,
watching: ?*Loop = null,
once: ?*const fn (*EventFd) void = null,
/// A worker thread `wait`s on this: its busy share for virtual time.
worker: ?*@import("time.zig").Busy = null,

pub fn init() !EventFd {
    const r = linux.eventfd(0, linux.EFD.CLOEXEC);
    if (linux.errno(r) != .SUCCESS) return error.EventFd;
    return .{ .fd = @intCast(r) };
}

/// Not while armed (unwatch / let a one-shot complete first).
pub fn deinit(self: *EventFd) void {
    std.debug.assert(!self.armed);
    _ = linux.close(self.fd);
}

pub fn poke(self: *const EventFd) void {
    if (self.worker) |b| b.wake();
    const one: u64 = 1;
    _ = linux.write(self.fd, std.mem.asBytes(&one), 8);
}

pub fn watch(self: *EventFd, loop: *Loop) void {
    self.watching = loop;
    self.queue(loop);
}

pub fn unwatch(self: *EventFd, loop: *Loop) void {
    self.watching = null;
    if (!self.armed) return;
    self.poke();
    while (self.armed) loop.run(1);
}

pub fn arm(self: *EventFd, loop: *Loop, cb: *const fn (*EventFd) void) void {
    self.once = cb;
    self.queue(loop);
}

pub fn wait(self: *EventFd, loop: *Loop) void {
    self.signaled = false;
    self.queue(loop);
    if (self.worker) |b| b.sleep();
    while (!self.signaled) loop.run(1);
    if (self.worker) |b| b.woke();
}

fn queue(self: *EventFd, loop: *Loop) void {
    if (self.armed) return;
    self.armed = true;
    loop.read(&self.op, self.fd, std.mem.asBytes(&self.count), 0);
}

fn onRead(op: *Op, res: i32) void {
    const self: *EventFd = @fieldParentPtr("op", op);
    self.armed = false;
    if (res < 0) std.debug.panic("eventfd read: errno {d}", .{-res});
    self.signaled = true;
    if (self.once) |cb| {
        self.once = null;
        cb(self);
    }
    if (self.watching) |loop| self.queue(loop);
}

test "watch sees pokes from another thread; unwatch drains" {
    var loop = Loop.init(8);
    defer loop.deinit();
    var e = try EventFd.init();
    defer e.deinit();
    e.watch(&loop);
    const t = try @import("thread.zig").spawn("poker", poke, .{&e});
    while (!e.signaled) loop.run(1);
    t.join();
    try std.testing.expect(e.armed); // re-armed
    e.unwatch(&loop);
    try std.testing.expect(!e.armed);
}
