//! PipeWire driven by our io_uring loop: PipeWire's own loop (pw_loop) is never run
//! on a thread; its fd is polled through io_uring and iterated non-blockingly on
//! readiness. All PipeWire callbacks (including stream `process`) therefore run on
//! the loop's thread — no locks between audio, capture and the rest.
//!
//! One Context per thread; any number of connections (`Core`): the session daemon
//! (`connect`), or a remote handed over by a portal (`connectFd`, screen capture).
const Context = @This();
const std = @import("std");
const sys = @import("sys");
const c = @import("c");

pw_loop: *c.struct_pw_loop,
context: *c.struct_pw_context,
loop: *sys.Loop,
poll_op: sys.Op = .{ .callback = onReadable },
polling: bool = false,

/// In place: the io_uring op points into `self`.
pub fn init(self: *Context, loop: *sys.Loop) !void {
    c.pw_init(null, null);
    const pl = c.pw_loop_new(null) orelse return error.PipeWire;
    c.pw_loop_enter(pl);
    const ctx = c.pw_context_new(pl, null, 0) orelse return error.PipeWire;
    self.* = .{ .pw_loop = pl, .context = ctx, .loop = loop };
    self.arm();
}

/// Disconnect every Core first.
pub fn deinit(self: *Context) void {
    c.pw_context_destroy(self.context);
    c.pw_loop_leave(self.pw_loop);
    c.pw_loop_destroy(self.pw_loop);
}

fn arm(self: *Context) void {
    if (self.polling) return;
    self.loop.poll(&self.poll_op, c.pw_loop_get_fd(self.pw_loop), std.os.linux.POLL.IN);
    self.polling = true;
}

/// Dispatch whatever PipeWire has pending (non-blocking).
pub fn dispatch(self: *Context) void {
    while (c.pw_loop_iterate(self.pw_loop, 0) > 0) {}
}

fn onReadable(op: *sys.Op, res: i32) void {
    const self: *Context = @fieldParentPtr("poll_op", op);
    self.polling = false;
    if (res < 0) std.debug.panic("pipewire: poll errno {d}", .{-res});
    self.dispatch();
    self.arm();
}

/// A connection to a PipeWire daemon.
pub const Core = struct {
    core: *c.struct_pw_core,

    pub fn disconnect(self: Core) void {
        _ = c.pw_core_disconnect(self.core);
    }
};

/// The session daemon.
pub fn connect(self: *Context) !Core {
    return .{ .core = c.pw_context_connect(self.context, null, 0) orelse return error.PipeWireConnect };
}

/// A remote someone handed us (e.g. the screencast portal's); takes the fd.
pub fn connectFd(self: *Context, fd: std.os.linux.fd_t) !Core {
    return .{ .core = c.pw_context_connect_fd(self.context, fd, null, 0) orelse return error.PipeWireConnect };
}
