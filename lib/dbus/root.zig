//! L1 — dbus: a D-Bus connection (sd-bus) driven by the thread's io_uring loop.
//!
//! The bus fd is polled through `sys.Loop`; sd-bus timeouts become `Loop.wakeAt`.
//! Nothing blocks: method calls are async with a completion callback, signals are
//! matches with a callback. `dispatch` (call it each loop iteration — the runtime
//! does) processes what arrived and re-arms the poll for what sd-bus now waits on.
//!
//! Messages are built with `Msg` (typed appends, dict/variant helpers for the
//! a{sv} option maps every freedesktop API uses) and read with `Reader`.
const std = @import("std");
const sys = @import("sys");
pub const c = @import("c");
const log = std.log.scoped(.dbus);

pub const Error = error{DBus};

fn check(what: []const u8, r: c_int) Error!c_int {
    if (r >= 0) return r;
    log.err("{s}: {s}", .{ what, std.mem.span(c.strerror(-r)) });
    return error.DBus;
}

pub const Bus = struct {
    bus: *c.sd_bus,
    loop: ?*sys.Loop = null,
    poll_op: sys.Op = .{ .callback = onReadable },
    polling: bool = false,

    /// The user's session bus.
    pub fn openSession() !Bus {
        var b: ?*c.sd_bus = null;
        _ = try check("sd_bus_open_user", c.sd_bus_open_user(&b));
        return .{ .bus = b.? };
    }

    pub fn deinit(self: *Bus) void {
        _ = c.sd_bus_flush_close_unref(self.bus);
    }

    /// Drive this bus from `loop` (the Bus must not move afterwards).
    pub fn attach(self: *Bus, loop: *sys.Loop) void {
        self.loop = loop;
        self.dispatch();
    }

    /// Process everything pending, then wait on what sd-bus needs next (fd events,
    /// timeout). Call once per loop iteration.
    pub fn dispatch(self: *Bus) void {
        while (true) {
            const r = c.sd_bus_process(self.bus, null);
            if (r < 0) std.debug.panic("dbus: process: {s}", .{std.mem.span(c.strerror(-r))});
            if (r == 0) break;
        }
        const loop = self.loop orelse return;
        if (!self.polling) {
            const ev = c.sd_bus_get_events(self.bus);
            if (ev > 0) {
                loop.poll(&self.poll_op, c.sd_bus_get_fd(self.bus), @intCast(ev));
                self.polling = true;
            }
        }
        var usec: u64 = 0;
        if (c.sd_bus_get_timeout(self.bus, &usec) >= 0 and usec != std.math.maxInt(u64)) loop.wakeAt(@intCast(usec * std.time.ns_per_us));
    }

    fn onReadable(op: *sys.Op, _: i32) void {
        const self: *Bus = @fieldParentPtr("poll_op", op);
        self.polling = false;
        self.dispatch();
    }

    pub fn uniqueName(self: *const Bus) []const u8 {
        var n: [*c]const u8 = null;
        _ = c.sd_bus_get_unique_name(self.bus, &n);
        return std.mem.span(n);
    }

    pub fn method(self: *Bus, dest: [:0]const u8, path: [:0]const u8, iface: [:0]const u8, member: [:0]const u8) !Msg {
        var m: ?*c.sd_bus_message = null;
        _ = try check("sd_bus_message_new_method_call", c.sd_bus_message_new_method_call(self.bus, &m, dest, path, iface, member));
        return .{ .m = m.? };
    }

    pub const Handler = *const fn (ctx: *anyopaque, reply: Reader) void;

    /// Send `msg` (consumed); `handler(ctx, reply)` runs from `dispatch` with the
    /// reply (or the error reply). The slot is floating: sd-bus frees it.
    pub fn call(self: *Bus, msg: Msg, handler: Handler, ctx: *anyopaque) !void {
        defer _ = c.sd_bus_message_unref(msg.m);
        const cb = try Callback.new(handler, ctx);
        _ = try check("sd_bus_call_async", c.sd_bus_call_async(self.bus, null, msg.m, Callback.trampoline, cb, 0));
    }

    /// Run `handler` for every matching signal until the returned slot is released.
    pub fn match(self: *Bus, sender: ?[:0]const u8, path: [:0]const u8, iface: [:0]const u8, member: [:0]const u8, handler: Handler, ctx: *anyopaque) !Slot {
        const cb = try Callback.newPersistent(handler, ctx);
        var slot: ?*c.sd_bus_slot = null;
        _ = try check("sd_bus_match_signal_async", c.sd_bus_match_signal_async(self.bus, &slot, if (sender) |s| s.ptr else null, path, iface, member, Callback.trampoline, null, cb));
        return .{ .slot = slot.?, .cb = cb };
    }
};

pub const Slot = struct {
    slot: *c.sd_bus_slot,
    cb: *Callback,

    pub fn release(s: Slot) void {
        _ = c.sd_bus_slot_unref(s.slot);
        std.heap.c_allocator.destroy(s.cb);
    }
};

/// A handler + context; one-shot ones free themselves after the reply.
const Callback = struct {
    handler: Bus.Handler,
    ctx: *anyopaque,
    once: bool,

    fn new(h: Bus.Handler, ctx: *anyopaque) !*Callback {
        const cb = try std.heap.c_allocator.create(Callback);
        cb.* = .{ .handler = h, .ctx = ctx, .once = true };
        return cb;
    }
    fn newPersistent(h: Bus.Handler, ctx: *anyopaque) !*Callback {
        const cb = try new(h, ctx);
        cb.once = false;
        return cb;
    }
    fn trampoline(m: ?*c.sd_bus_message, userdata: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
        const cb: *Callback = @ptrCast(@alignCast(userdata));
        cb.handler(cb.ctx, .{ .m = m.? });
        if (cb.once) std.heap.c_allocator.destroy(cb);
        return 0;
    }
};

/// Building a message (method call arguments).
pub const Msg = struct {
    m: *c.sd_bus_message,

    pub fn string(self: Msg, s: [:0]const u8) !void {
        _ = try check("append s", c.sd_bus_message_append_basic(self.m, 's', s.ptr));
    }
    pub fn objectPath(self: Msg, s: [:0]const u8) !void {
        _ = try check("append o", c.sd_bus_message_append_basic(self.m, 'o', s.ptr));
    }
    pub fn u32_(self: Msg, v: u32) !void {
        _ = try check("append u", c.sd_bus_message_append_basic(self.m, 'u', &v));
    }
    /// Open a container (`kind` a, r, e, v; `contents` its signature); `close` it.
    pub fn open(self: Msg, kind: u8, contents: [:0]const u8) !void {
        _ = try check("open", c.sd_bus_message_open_container(self.m, kind, contents.ptr));
    }
    pub fn close(self: Msg) !void {
        _ = try check("close", c.sd_bus_message_close_container(self.m));
    }
    pub fn u64_(self: Msg, v: u64) !void {
        _ = try check("append t", c.sd_bus_message_append_basic(self.m, 't', &v));
    }
    pub fn boolean(self: Msg, v: bool) !void {
        const x: c_int = @intFromBool(v);
        _ = try check("append b", c.sd_bus_message_append_basic(self.m, 'b', &x));
    }
    /// A byte array (ay).
    pub fn bytes(self: Msg, b: []const u8) !void {
        _ = try check("append ay", c.sd_bus_message_append_array(self.m, 'y', b.ptr, b.len));
    }
    /// An a{sv} map built by hand: `beginOptions`, then per entry `beginEntry(key,
    /// value signature)` … value … `endEntry`, then `endOptions`.
    pub fn beginOptions(self: Msg) !void {
        try self.open('a', "{sv}");
    }
    pub fn beginEntry(self: Msg, key: [:0]const u8, sig: [:0]const u8) !void {
        try self.open('e', "sv");
        try self.string(key);
        try self.open('v', sig);
    }
    pub fn endEntry(self: Msg) !void {
        try self.close();
        try self.close();
    }
    pub fn endOptions(self: Msg) !void {
        try self.close();
    }
    /// An a{sv} options map: `entries` is a tuple of .{ key, value } where value is
    /// a [:0]const u8 (s), u32 (u) or bool (b).
    pub fn options(self: Msg, entries: anytype) !void {
        _ = try check("open a{sv}", c.sd_bus_message_open_container(self.m, 'a', "{sv}"));
        inline for (entries) |e| {
            _ = try check("open {sv}", c.sd_bus_message_open_container(self.m, 'e', "sv"));
            _ = try check("append key", c.sd_bus_message_append_basic(self.m, 's', @as([:0]const u8, e[0]).ptr));
            const V = @TypeOf(e[1]);
            switch (V) {
                u32 => {
                    _ = try check("open v", c.sd_bus_message_open_container(self.m, 'v', "u"));
                    const v: u32 = e[1];
                    _ = try check("append u", c.sd_bus_message_append_basic(self.m, 'u', &v));
                },
                bool => {
                    _ = try check("open v", c.sd_bus_message_open_container(self.m, 'v', "b"));
                    const v: c_int = @intFromBool(e[1]);
                    _ = try check("append b", c.sd_bus_message_append_basic(self.m, 'b', &v));
                },
                else => {
                    _ = try check("open v", c.sd_bus_message_open_container(self.m, 'v', "s"));
                    const v: [:0]const u8 = e[1];
                    _ = try check("append s", c.sd_bus_message_append_basic(self.m, 's', v.ptr));
                },
            }
            _ = try check("close v", c.sd_bus_message_close_container(self.m));
            _ = try check("close {sv}", c.sd_bus_message_close_container(self.m));
        }
        _ = try check("close a{sv}", c.sd_bus_message_close_container(self.m));
    }
};

/// Reading a message (a reply or a signal), front to back.
pub const Reader = struct {
    m: *c.sd_bus_message,

    /// The error name if this is an error reply.
    pub fn errorName(self: Reader) ?[]const u8 {
        const e = c.sd_bus_message_get_error(self.m);
        if (e == null or e.*.name == null) return null;
        return std.mem.span(e.*.name);
    }
    pub fn string(self: Reader) ![]const u8 {
        var p: [*c]const u8 = null;
        _ = try check("read s", c.sd_bus_message_read_basic(self.m, 's', @ptrCast(&p)));
        return std.mem.span(p);
    }
    pub fn objectPath(self: Reader) ![]const u8 {
        var p: [*c]const u8 = null;
        _ = try check("read o", c.sd_bus_message_read_basic(self.m, 'o', @ptrCast(&p)));
        return std.mem.span(p);
    }
    pub fn u32_(self: Reader) !u32 {
        var v: u32 = 0;
        _ = try check("read u", c.sd_bus_message_read_basic(self.m, 'u', &v));
        return v;
    }
    pub fn i32_(self: Reader) !i32 {
        var v: i32 = 0;
        _ = try check("read i", c.sd_bus_message_read_basic(self.m, 'i', &v));
        return v;
    }
    /// A unix fd (owned by the message: dup it to keep it).
    pub fn fd(self: Reader) !c_int {
        var v: c_int = -1;
        _ = try check("read h", c.sd_bus_message_read_basic(self.m, 'h', &v));
        return v;
    }
    pub fn enter(self: Reader, kind: u8, contents: [:0]const u8) !bool {
        return try check("enter", c.sd_bus_message_enter_container(self.m, kind, contents.ptr)) > 0;
    }
    pub fn exit(self: Reader) !void {
        _ = try check("exit", c.sd_bus_message_exit_container(self.m));
    }
    pub fn skip(self: Reader, types: [:0]const u8) !void {
        _ = try check("skip", c.sd_bus_message_skip(self.m, types.ptr));
    }
    /// Signature of the variant/next value (e.g. "u", "a(ua{sv})").
    pub fn peek(self: Reader) !?struct { kind: u8, contents: []const u8 } {
        var t: u8 = 0;
        var contents: [*c]const u8 = null;
        if (try check("peek", c.sd_bus_message_peek_type(self.m, &t, &contents)) == 0) return null;
        return .{ .kind = t, .contents = if (contents != null) std.mem.span(contents) else "" };
    }
};

test "session bus: async call to the bus itself (GetId)" {
    var bus = try Bus.openSession();
    defer bus.deinit();
    var loop = sys.Loop.init(8);
    defer loop.deinit();
    bus.attach(&loop);
    const State = struct {
        id: ?[32]u8 = null,
        fn done(ctx: *anyopaque, r: Reader) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const id = r.string() catch return;
            s.id = id[0..32].*;
        }
    };
    var st: State = .{};
    const m = try bus.method("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetId");
    try bus.call(m, State.done, &st);
    while (st.id == null) {
        bus.dispatch();
        loop.run(1);
    }
    try std.testing.expect(bus.uniqueName().len > 0);
}
