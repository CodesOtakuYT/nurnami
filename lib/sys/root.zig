//! L0 — OS layer: one io_uring per thread, completion-callback style.
//! Everything that waits (Wayland fd, PipeWire fd, timers, file reads, cross-thread
//! wakeups) is an SQE here. Uses std.os.linux.IoUring directly (kernel ABI).
//!
//! The event manager: components never hand-roll wakeups.
//!   * `Loop.wakeAt(ns)` — "run me again by this time"; one absolute io_uring
//!     timeout, moved earlier in place when an earlier deadline is asked for.
//!   * `EventFd` — the one cross-thread / kernel→loop signal type (poke, watch, arm,
//!     wait), used by decode threads, buffer releases, and their consumers.
const std = @import("std");
const linux = std.os.linux;
pub const drm = @import("drm.zig");
pub const dmabuf = @import("dmabuf.zig");
pub const SpinLock = @import("SpinLock.zig");
pub const time = @import("time.zig");
pub const log = @import("log.zig");
pub const Spsc = @import("Spsc.zig").Spsc;

pub const EventFd = @import("EventFd.zig");
pub const BlockingIo = @import("BlockingIo.zig");
pub const thread = @import("thread.zig");
pub const Signals = @import("Signals.zig");
pub const cli = @import("cli.zig");
pub const uri = @import("uri.zig");
pub const RangeAllocator = @import("RangeAllocator.zig");
pub const SlotMap = @import("SlotMap.zig").SlotMap;
pub const RingAllocator = @import("RingAllocator.zig").RingAllocator;

pub const Loop = struct {
    ring: linux.IoUring,
    /// Earliest deadline requested since the last `run` (process clock: virtual
    /// while this loop drives virtual time), and the earliest in real time.
    wake_at: ?i64 = null,
    real_wake_at: ?i64 = null,
    /// The one wake timer: an absolute io_uring timeout, retargeted to an
    /// earlier deadline in place (IORING_TIMEOUT_UPDATE) — never one per
    /// request, so no request is ever dropped.
    timer: Op = .{ .callback = onTimer },
    timer_armed: bool = false,
    timer_deadline: i64 = 0,
    /// The update request's own completion (and the timespec it reads).
    retarget: Op = .{ .callback = onRetarget },
    /// A cancel request's own completion (the cancelled op completes itself).
    cancel_op: Op = .{ .callback = onRetarget },
    /// This loop drives virtual time (the app's main loop; see time.monotonicNs).
    drives_clock: bool = false,
    /// Virtual time: the earliest deadline asked for (instead of a timeout).
    virtual_deadline: ?i64 = null,
    /// Work this loop can't see as a completion but virtual time must wait for
    /// (a GPU queue's submissions): while any returns true, time holds.
    holds: [4]?Hold = @splat(null),
    /// A short real timeout while workers are busy (virtual time).
    glance: Op = .{ .callback = onGlance },
    glance_pending: bool = false,
    /// Real time virtual time has been held since (diagnostics), and whether
    /// that was reported.
    held_since: i64 = 0,
    held_told: bool = false,
    /// Virtual time held this long (real ns) is reported, and this long is a
    /// panic (a deadlock, or a worker that never stops being busy). A test
    /// with long real work in flight (a GPU export) may raise them.
    held_warn_ns: i64 = 2 * std.time.ns_per_s,
    held_limit_ns: i64 = 10 * std.time.ns_per_s,

    fn onGlance(op: *Op, _: i32) void {
        const self: *Loop = @fieldParentPtr("glance", op);
        self.glance_pending = false;
    }

    fn onTimer(op: *Op, _: i32) void {
        const self: *Loop = @fieldParentPtr("timer", op);
        self.timer_armed = false;
    }

    /// 0, or -ENOENT when the timer had fired already (its completion is on
    /// its way, and the earlier deadline has passed too): nothing to do.
    fn onRetarget(_: *Op, _: i32) void {}

    /// Make the next `run` return by time `ns` of the process clock
    /// (`time.monotonicNs`: virtual while this loop drives virtual time). It
    /// may return earlier. Cheap to call every tick.
    pub fn wakeAt(self: *Loop, ns: i64) void {
        self.wake_at = if (self.wake_at) |w| @min(w, ns) else ns;
    }

    /// Make the next `run` return by real monotonic time `ns` (`time.realNs`),
    /// virtual time or not: deadlines kept by others (a D-Bus method timeout).
    pub fn wakeAtReal(self: *Loop, ns: i64) void {
        self.real_wake_at = if (self.real_wake_at) |w| @min(w, ns) else ns;
    }

    fn armWake(self: *Loop) void {
        var want = self.real_wake_at;
        self.real_wake_at = null;
        if (self.wake_at) |w| {
            self.wake_at = null;
            if (self.drives_clock and time.isVirtual()) {
                self.virtual_deadline = if (self.virtual_deadline) |d| @min(d, w) else w;
            } else want = if (want) |x| @min(x, w) else w;
        }
        const t = want orelse return;
        if (self.timer_armed) {
            if (self.timer_deadline <= t) return; // it fires soon enough
            self.timer_deadline = t;
            self.retarget.ts = absTs(t);
            const sqe = self.ring.timeout_remove(ud(&self.retarget), ud(&self.timer), linux.IORING_TIMEOUT_UPDATE | linux.IORING_TIMEOUT_ABS) catch |e| full(e);
            sqe.off = @intFromPtr(&self.retarget.ts);
            return;
        }
        self.timer_armed = true;
        self.timer_deadline = t;
        self.timer.ts = absTs(t);
        _ = self.ring.timeout(ud(&self.timer), &self.timer.ts, 0, linux.IORING_TIMEOUT_ABS) catch |e| full(e);
    }

    fn absTs(ns: i64) linux.kernel_timespec {
        return .{ .sec = @intCast(@divTrunc(ns, std.time.ns_per_s)), .nsec = @intCast(@mod(ns, std.time.ns_per_s)) };
    }

    /// Virtual time: dispatch what is ready; with nothing ready and no worker busy,
    /// jump to the deadline (and return, as its timer would). Workers busy: wait
    /// for real, briefly, and look again.
    fn runVirtual(self: *Loop, min: u32) void {
        _ = self.ring.submit() catch |e| std.debug.panic("io_uring submit: {t}", .{e});
        while (true) {
            if (self.held_since == 0) self.held_since = time.realNs();
            // Held for long: a deadlock (nothing can move it) or a worker that
            // never stops being busy. Fail with why, instead of hanging.
            if (time.realNs() - self.held_since > self.held_limit_ns)
                std.debug.panic("virtual time stuck for {d} s: {d} worker(s) busy, deadline {?d} (now {d})", .{ @divTrunc(self.held_limit_ns, std.time.ns_per_s), time.busyCount(), self.virtual_deadline, time.monotonicNs() });
            if (time.realNs() - self.held_since > self.held_warn_ns and !self.held_told) {
                self.held_told = true;
                std.log.warn("virtual time held {d} s: {d} worker(s) busy, deadline {?d} (now {d})", .{ @divTrunc(self.held_warn_ns, std.time.ns_per_s), time.busyCount(), self.virtual_deadline, time.monotonicNs() });
            }
            const ready = self.dispatchReady();
            if (ready.real > 0) {
                // Something happened (not just our own glance): progress.
                self.progressed();
                return;
            }
            if (ready.total > 0 or min == 0) return;
            if (self.virtual_deadline) |d| if (d <= time.monotonicNs()) {
                // Its deadline came (time moved): progress too.
                self.virtual_deadline = null;
                self.progressed();
                return;
            };
            if (time.anyBusy() or self.held() or self.virtual_deadline == null) {
                // Real work in flight (or nothing to jump to): wait for it, briefly.
                if (!self.glance_pending) {
                    self.glance_pending = true;
                    self.timeout(&self.glance, 200 * std.time.ns_per_us);
                }
                _ = self.ring.submit_and_wait(1) catch |e| switch (e) {
                    error.SignalInterrupt => {},
                    else => std.debug.panic("io_uring submit: {t}", .{e}),
                };
                continue;
            }
            time.advanceTo(self.virtual_deadline.?);
            self.progressed();
            self.virtual_deadline = null;
            return;
        }
    }

    fn progressed(self: *Loop) void {
        self.held_since = 0;
        self.held_told = false;
    }
    pub const Hold = struct { ctx: *anyopaque, busy: *const fn (*anyopaque) bool };

    /// Register work virtual time waits for (removed with `unhold`).
    pub fn hold(self: *Loop, h: Hold) void {
        for (&self.holds) |*x| if (x.* == null) {
            x.* = h;
            return;
        };
        std.debug.panic("sys.Loop: more than {d} holds", .{self.holds.len});
    }

    pub fn unhold(self: *Loop, ctx: *anyopaque) void {
        for (&self.holds) |*x| if (x.*) |h| if (h.ctx == ctx) {
            x.* = null;
        };
    }

    fn held(self: *const Loop) bool {
        for (self.holds) |x| if (x) |h| if (h.busy(h.ctx)) return true;
        return false;
    }

    /// Dispatch every ready completion; how many, and how many weren't the
    /// virtual loop's own glance timeout.
    fn dispatchReady(self: *Loop) struct { total: usize, real: usize } {
        var cqes: [64]linux.io_uring_cqe = undefined;
        var total: usize = 0;
        var real: usize = 0;
        while (true) {
            const n = self.ring.copy_cqes(&cqes, 0) catch |e| std.debug.panic("io_uring cq: {t}", .{e});
            for (cqes[0..n]) |cqe| {
                const op: *Op = @ptrFromInt(cqe.user_data);
                if (op != &self.glance and op != &self.retarget and op != &self.cancel_op) real += 1;
                op.callback(op, cqe.res);
            }
            total += n;
            if (n < cqes.len) return .{ .total = total, .real = real };
        }
    }

    pub fn init(entries: u16) Loop {
        var params = std.mem.zeroInit(linux.io_uring_params, .{
            .flags = linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN | linux.IORING_SETUP_COOP_TASKRUN,
        });
        return .{ .ring = linux.IoUring.init_params(entries, &params) catch |e| std.debug.panic("io_uring init: {t}", .{e}) };
    }

    /// Heap-free; but timer ops point into the Loop: don't move it after the first run.
    pub fn deinit(self: *Loop) void {
        self.ring.deinit();
    }

    fn ud(op: *Op) u64 {
        return @intFromPtr(op);
    }

    fn full(e: anyerror) noreturn {
        std.debug.panic("io_uring sq: {t}", .{e});
    }

    /// One-shot readiness poll on an fd (Wayland display fd, PipeWire loop fd).
    /// Cancel `op` in flight: it completes (with -ECANCELED, or as it would
    /// have if it was already done) and its callback runs as usual.
    pub fn cancel(self: *Loop, op: *Op) void {
        _ = self.ring.cancel(ud(&self.cancel_op), ud(op), 0) catch |e| full(e);
    }

    pub fn poll(self: *Loop, op: *Op, fd: linux.fd_t, mask: u32) void {
        _ = self.ring.poll_add(ud(op), fd, mask) catch |e| full(e);
    }

    pub fn read(self: *Loop, op: *Op, fd: linux.fd_t, buf: []u8, offset: u64) void {
        _ = self.ring.read(ud(op), fd, .{ .buffer = buf }, offset) catch |e| full(e);
    }

    pub fn write(self: *Loop, op: *Op, fd: linux.fd_t, buf: []const u8, offset: u64) void {
        _ = self.ring.write(ud(op), fd, buf, offset) catch |e| full(e);
    }

    /// Relative timeout. `op.ts` holds the timespec so it outlives submission.
    pub fn timeout(self: *Loop, op: *Op, ns: u64) void {
        op.ts = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
        _ = self.ring.timeout(ud(op), &op.ts, 0, 0) catch |e| full(e);
    }

    /// Submit pending SQEs, wait for at least `min` completions, dispatch all ready ones.
    pub fn run(self: *Loop, min: u32) void {
        self.armWake();
        if (self.drives_clock and time.isVirtual()) return self.runVirtual(min);
        _ = self.ring.submit_and_wait(min) catch |e| switch (e) {
            error.SignalInterrupt => {},
            else => std.debug.panic("io_uring submit: {t}", .{e}),
        };
        var cqes: [64]linux.io_uring_cqe = undefined;
        while (true) {
            const n = self.ring.copy_cqes(&cqes, 0) catch |e| std.debug.panic("io_uring cq: {t}", .{e});
            for (cqes[0..n]) |cqe| {
                const op: *Op = @ptrFromInt(cqe.user_data);
                op.callback(op, cqe.res);
            }
            if (n < cqes.len) break;
        }
    }
};

/// Embed in the owner and recover it with @fieldParentPtr in the callback.
pub const Op = struct {
    callback: *const fn (*Op, i32) void,
    ts: linux.kernel_timespec = undefined,
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("SlotMap.zig");
    _ = @import("uri.zig");
    _ = @import("RingAllocator.zig");
}

test "timeout completes" {
    var loop = Loop.init(8);
    defer loop.deinit();
    const T = struct {
        op: Op = .{ .callback = cb },
        res: ?i32 = null,
        fn cb(op: *Op, res: i32) void {
            @as(*@This(), @fieldParentPtr("op", op)).res = res;
        }
    };
    var t: T = .{};
    loop.timeout(&t.op, 1 * std.time.ns_per_ms);
    loop.run(1);
    try std.testing.expectEqual(@as(?i32, -@as(i32, @backingInt(linux.E.TIME))), t.res);
}

test "pipe write then read" {
    var loop = Loop.init(8);
    defer loop.deinit();
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.pipe(&fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    const T = struct {
        op: Op = .{ .callback = cb },
        res: i32 = 0,
        fn cb(op: *Op, res: i32) void {
            @as(*@This(), @fieldParentPtr("op", op)).res = res;
        }
    };
    var w: T = .{};
    var r: T = .{};
    var buf: [5]u8 = undefined;
    loop.write(&w.op, fds[1], "hello", 0);
    loop.run(1);
    loop.read(&r.op, fds[0], &buf, 0);
    loop.run(1);
    try std.testing.expectEqual(@as(i32, 5), w.res);
    try std.testing.expectEqual(@as(i32, 5), r.res);
    try std.testing.expectEqualStrings("hello", &buf);
}

test "wakeAt returns by the deadline with nothing else pending" {
    var loop = Loop.init(8);
    defer loop.deinit();
    const t0 = time.monotonicNs();
    loop.wakeAt(t0 + 5 * std.time.ns_per_ms);
    loop.run(1);
    const dt = time.monotonicNs() - t0;
    try std.testing.expect(dt >= 4 * std.time.ns_per_ms and dt < 50 * std.time.ns_per_ms);
}

test "an earlier wakeAt is never dropped, however many later ones are pending" {
    var loop = Loop.init(8);
    defer loop.deinit();
    const t0 = time.monotonicNs();
    // Ever earlier deadlines, each submitted (more than any fixed set of slots).
    var k: i64 = 20;
    while (k > 0) : (k -= 1) {
        loop.wakeAt(t0 + 2 * std.time.ns_per_s + k * 100 * std.time.ns_per_ms);
        loop.run(0);
    }
    loop.wakeAt(t0 + 5 * std.time.ns_per_ms);
    while (loop.timer_armed) loop.run(1);
    const dt = time.monotonicNs() - t0;
    try std.testing.expect(dt >= 4 * std.time.ns_per_ms and dt < 500 * std.time.ns_per_ms);
}
