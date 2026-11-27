//! Process stop requests (SIGINT/SIGTERM), delivered through the main loop.
//!
//! Signal disposition is process-wide, so this is the single owner: one instance
//! per process (asserted). `install` blocks the signals and reads a signalfd on the
//! io_uring loop; threads spawned through `sys.thread` start with them blocked too,
//! so only this read ever sees them.
//!
//!   running ──1st signal──► stop_requested (the app leaves its loop, tears down)
//!   stop_requested ──2nd signal──► exit(130) at once (a hung teardown stays killable)
const Signals = @This();
const std = @import("std");
const linux = std.os.linux;
const Loop = @import("root.zig").Loop;
const Op = @import("root.zig").Op;

pub const State = enum { running, stop_requested };

var installed = std.atomic.Value(bool).init(false);

fd: linux.fd_t,
loop: *Loop,
op: Op = .{ .callback = onSignal },
info: linux.signalfd_siginfo = undefined,
state: State = .running,
old_mask: linux.sigset_t = undefined,

/// The signals this owner takes over (also what `sys.thread` blocks in workers).
pub fn set() linux.sigset_t {
    var s = linux.sigemptyset();
    linux.sigaddset(&s, .INT);
    linux.sigaddset(&s, .TERM);
    return s;
}

/// In place (the io_uring op points into `self`).
pub fn install(self: *Signals, loop: *Loop) !void {
    std.debug.assert(!installed.swap(true, .acq_rel));
    var s = set();
    var old: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &s, &old);
    const r = linux.signalfd(-1, &s, linux.SFD.CLOEXEC);
    if (linux.errno(r) != .SUCCESS) {
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
        installed.store(false, .release);
        return error.SignalFd;
    }
    self.* = .{ .fd = @intCast(r), .loop = loop, .old_mask = old };
    self.arm();
}

/// Restores the previous mask. The loop must not run again with our read pending.
pub fn uninstall(self: *Signals) void {
    _ = linux.close(self.fd);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &self.old_mask, null);
    installed.store(false, .release);
}

pub fn stopRequested(self: *const Signals) bool {
    return self.state == .stop_requested;
}

fn arm(self: *Signals) void {
    self.loop.read(&self.op, self.fd, std.mem.asBytes(&self.info), 0);
}

fn onSignal(op: *Op, res: i32) void {
    const self: *Signals = @fieldParentPtr("op", op);
    // A failed read (cancelled with the ring): nothing to act on. (Closing
    // the fd at uninstall does not complete a pending read: the loop must not
    // run again with it pending, see `uninstall`.)
    if (res <= 0) return;
    switch (self.state) {
        .running => {
            self.state = .stop_requested;
            self.arm();
        },
        .stop_requested => std.process.exit(130),
    }
}

test "a SIGTERM to ourselves becomes a stop request on the loop" {
    var loop = Loop.init(8);
    defer loop.deinit();
    var sig: Signals = undefined;
    try sig.install(&loop);
    defer sig.uninstall();
    _ = linux.kill(linux.getpid(), linux.SIG.TERM);
    while (!sig.stopRequested()) loop.run(1);
}
