//! L0 — OS layer: one io_uring per thread, completion-callback style.
//! Everything that waits (Wayland fd, PipeWire fd, timers, file reads, cross-thread
//! wakeups) is an SQE here. Uses std.os.linux.IoUring directly (kernel ABI).
//!
//! The event manager: components never hand-roll wakeups.
//!   * `Loop.wakeAt(ns)` — "run me again by this monotonic time"; the loop keeps
//!     absolute io_uring timeouts for the earliest requests.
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
    /// Earliest deadline requested since the last `run` (monotonic ns).
    wake_at: ?i64 = null,
    timers: [8]Timer = @splat(.{}),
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

    fn onGlance(op: *Op, _: i32) void {
        const self: *Loop = @fieldParentPtr("glance", op);
        self.glance_pending = false;
    }

    const Timer = struct {
        op: Op = .{ .callback = onTimer },
        deadline: i64 = 0,
        active: bool = false,
    };

    fn onTimer(op: *Op, _: i32) void {
        const t: *Timer = @fieldParentPtr("op", op);
        t.active = false;
    }

    /// Make the next `run` return by monotonic time `ns` (it may return earlier).
    /// Cheap to call every tick: only an earlier deadline arms a new timeout.
    pub fn wakeAt(self: *Loop, ns: i64) void {
        self.wake_at = if (self.wake_at) |w| @min(w, ns) else ns;
    }

    fn armWake(self: *Loop) void {
        const want = self.wake_at orelse return;
        self.wake_at = null;
        if (self.drives_clock and time.isVirtual()) {
            self.virtual_deadline = if (self.virtual_deadline) |d| @min(d, want) else want;
            return;
        }
        for (&self.timers) |*t| if (t.active and t.deadline <= want) return; // covered
        for (&self.timers) |*t| if (!t.active) {
            t.active = true;
            t.deadline = want;
            t.op.ts = .{ .sec = @intCast(@divTrunc(want, std.time.ns_per_s)), .nsec = @intCast(@mod(want, std.time.ns_per_s)) };
            _ = self.ring.timeout(ud(&t.op), &t.op.ts, 0, linux.IORING_TIMEOUT_ABS) catch |e| full(e);
            return;
        };
        // All slots hold later deadlines that are still pending: rare; the earliest
        // pending one fires soon enough to re-plan.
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
            if (self.held_since != 0 and time.realNs() - self.held_since > 10 * std.time.ns_per_s)
                std.debug.panic("virtual time stuck for 10 s: {d} worker(s) busy, deadline {?d} (now {d})", .{ time.busyCount(), self.virtual_deadline, time.monotonicNs() });
            if (time.realNs() - self.held_since > 2 * std.time.ns_per_s and !self.held_told) {
                self.held_told = true;
                std.log.warn("virtual time held 2 s: {d} worker(s) busy, deadline {?d} (now {d})", .{ time.busyCount(), self.virtual_deadline, time.monotonicNs() });
            }
            const ready = self.dispatchReady();
            if (ready.real > 0) {
                // Something happened (not just our own glance): progress.
                self.held_since = 0;
                self.held_told = false;
                return;
            }
            if (ready.total > 0 or min == 0) return;
            if (self.virtual_deadline) |d| if (d <= time.monotonicNs()) {
                self.virtual_deadline = null;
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
            self.held_since = 0;
            self.held_told = false;
            self.virtual_deadline = null;
            return;
        }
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
                if (op != &self.glance) real += 1;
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
    try std.testing.expectEqual(@as(?i32, -@as(i32, @intFromEnum(linux.E.TIME))), t.res);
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
