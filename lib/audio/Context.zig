//! PipeWire connection driven by our io_uring loop: PipeWire's own loop (pw_loop) is
//! never run on a thread; its fd is polled through io_uring and iterated
//! non-blockingly on readiness. All PipeWire callbacks (including stream `process`)
//! therefore run on the runtime thread — no locks between audio and the rest.
const Context = @This();
const std = @import("std");
const sys = @import("sys");
const c = @import("c");

pw_loop: *c.struct_pw_loop,
context: *c.struct_pw_context,
core: *c.struct_pw_core,
loop: *sys.Loop,
poll_op: sys.Op = .{ .callback = onReadable },
polling: bool = false,

/// In place: the io_uring op points into `self`.
pub fn init(self: *Context, loop: *sys.Loop) !void {
    c.pw_init(null, null);
    const pl = c.pw_loop_new(null) orelse return error.PipeWire;
    c.pw_loop_enter(pl);
    const ctx = c.pw_context_new(pl, null, 0) orelse return error.PipeWire;
    const core = c.pw_context_connect(ctx, null, 0) orelse return error.PipeWireConnect;
    self.* = .{ .pw_loop = pl, .context = ctx, .core = core, .loop = loop };
    self.arm();
}

pub fn deinit(self: *Context) void {
    _ = c.pw_core_disconnect(self.core);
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
    if (res < 0) std.debug.panic("audio: poll errno {d}", .{-res});
    self.dispatch();
    self.arm();
}
