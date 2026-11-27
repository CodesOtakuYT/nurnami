//! org.freedesktop.portal.ScreenCast as an explicit state machine:
//!
//!   creating ──Response(session)──► selecting ──Response──► starting
//!   starting ──Response(streams)──► opening ──OpenPipeWireRemote(fd)──► ready
//!   any request ──Response 1/2──► cancelled / failed
//!
//! Each portal Request's `Response` signal is subscribed *before* the call that
//! creates it (the request path is predictable from our handle token), so a fast
//! reply can't be missed. The compositor shows its picker during `starting`.
//! `ready` yields a PipeWire remote fd and the chosen streams' node ids.
const ScreenCast = @This();
const std = @import("std");
const dbus = @import("dbus");
const log = std.log.scoped(.portal);

const dest = "org.freedesktop.portal.Desktop";
const obj = "/org/freedesktop/portal/desktop";
const iface = "org.freedesktop.portal.ScreenCast";

pub const State = enum { creating, selecting, starting, opening, ready, cancelled, failed };

pub const Sources = bitpack struct(u32) { monitor: bool = true, window: bool = false, virtual: bool = false, _: u29 = 0 };
pub const Cursor = enum(u32) { hidden = 1, embedded = 2, metadata = 4 };

pub const Options = struct {
    sources: Sources = .{},
    cursor: Cursor = .embedded,
    multiple: bool = false,
    /// Remember the choice (2 = until revoked) and hand back a token that skips the
    /// picker next time.
    persist: u32 = 2,
    restore_token: ?[:0]const u8 = null,
};

pub const Stream = struct { node: u32, width: i32 = 0, height: i32 = 0, source_type: u32 = 0 };

gpa: std.mem.Allocator,
bus: *dbus.Bus,
opts: Options,
state: State = .creating,
token: u32 = 0,
/// The Response match of the request in flight, and the method call in
/// flight (released at the latest in deinit: no reply runs on a freed self).
pending: ?dbus.Slot = null,
call: ?dbus.Slot = null,
session: ?[:0]u8 = null,
streams: [8]Stream = undefined,
n_streams: usize = 0,
/// PipeWire remote (owned; ready).
fd: std.os.linux.fd_t = -1,
/// For `Options.restore_token` next time (owned).
restore_token: ?[:0]u8 = null,

/// Begin; drive `bus.dispatch` until `state` is ready/cancelled/failed.
pub fn start(gpa: std.mem.Allocator, bus: *dbus.Bus, opts: Options) !*ScreenCast {
    const self = try gpa.create(ScreenCast);
    self.* = .{ .gpa = gpa, .bus = bus, .opts = opts };
    try self.request("CreateSession");
    return self;
}

pub fn deinit(self: *ScreenCast) void {
    if (self.pending) |p| p.release();
    if (self.call) |cl| cl.release();
    if (self.session) |s| {
        // The portal session ends with us (else it lives as long as the bus).
        if (self.bus.method(dest, s, "org.freedesktop.portal.Session", "Close")) |m| {
            self.bus.send(m) catch {};
        } else |_| {}
        self.gpa.free(s);
    }
    if (self.restore_token) |t| self.gpa.free(t);
    if (self.fd >= 0) _ = std.os.linux.close(self.fd);
    self.gpa.destroy(self);
}

pub fn done(self: *const ScreenCast) bool {
    return switch (self.state) {
        .ready, .cancelled, .failed => true,
        else => false,
    };
}

/// Subscribe to the Response of the request we're about to make, then make it.
fn request(self: *ScreenCast, member: [:0]const u8) !void {
    self.token += 1;
    var tok_buf: [32]u8 = undefined;
    const tok = try std.fmt.bufPrintSentinel(&tok_buf, "nurnami{d}", .{self.token}, 0);
    // /org/freedesktop/portal/desktop/request/<sender: ':' dropped, '.' → '_'>/<token>
    var path_buf: [192]u8 = undefined;
    var sender_buf: [64]u8 = undefined;
    const uniq = self.bus.uniqueName();
    const sender = sender_buf[0 .. uniq.len - 1];
    for (uniq[1..], sender) |ch, *o| o.* = if (ch == '.') '_' else ch;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ sender, tok }, 0);
    if (self.pending) |p| p.release();
    self.pending = try self.bus.match(dest, path, "org.freedesktop.portal.Request", "Response", onResponse, self);

    const m = try self.bus.method(dest, obj, iface, member);
    switch (self.state) {
        .creating => try m.options(.{ .{ "handle_token", @as([:0]const u8, tok) }, .{ "session_handle_token", @as([:0]const u8, tok) } }),
        .selecting => {
            try m.objectPath(self.session.?);
            const o = self.opts;
            if (o.restore_token) |rt| {
                try m.options(.{ .{ "handle_token", @as([:0]const u8, tok) }, .{ "types", @as(u32, @bitCast(o.sources)) }, .{ "cursor_mode", @backingInt(o.cursor) }, .{ "multiple", o.multiple }, .{ "persist_mode", o.persist }, .{ "restore_token", rt } });
            } else {
                try m.options(.{ .{ "handle_token", @as([:0]const u8, tok) }, .{ "types", @as(u32, @bitCast(o.sources)) }, .{ "cursor_mode", @backingInt(o.cursor) }, .{ "multiple", o.multiple }, .{ "persist_mode", o.persist } });
            }
        },
        .starting => {
            try m.objectPath(self.session.?);
            try m.string(""); // no parent window
            try m.options(.{.{ "handle_token", @as([:0]const u8, tok) }});
        },
        else => unreachable,
    }
    self.setCall(try self.bus.call(m, onCallReply, self));
}

fn setCall(self: *ScreenCast, s: dbus.Slot) void {
    if (self.call) |cl| cl.release();
    self.call = s;
}

/// The method reply only carries the request path (already known); errors here
/// mean the portal refused the call itself.
fn onCallReply(ctx: *anyopaque, r: dbus.Reader) void {
    const self: *ScreenCast = @ptrCast(@alignCast(ctx));
    if (r.errorName()) |e| self.fail("call", e);
}

fn onResponse(ctx: *anyopaque, r: dbus.Reader) void {
    const self: *ScreenCast = @ptrCast(@alignCast(ctx));
    self.response(r) catch |e| self.fail("response", @errorName(e));
}

fn response(self: *ScreenCast, r: dbus.Reader) !void {
    const code = try r.u32_();
    if (code != 0) {
        log.info("{t}: {s}", .{ self.state, if (code == 1) "cancelled by the user" else "failed" });
        self.state = if (code == 1) .cancelled else .failed;
        return;
    }
    // results: a{sv}
    _ = try r.enter('a', "{sv}");
    while (try r.enter('e', "sv")) {
        const key = try r.string();
        if (std.mem.eql(u8, key, "session_handle")) {
            _ = try r.enter('v', "s");
            const v = try self.gpa.dupeSentinel(u8, try r.string(), 0);
            if (self.session) |old| self.gpa.free(old);
            self.session = v;
            try r.exit();
        } else if (std.mem.eql(u8, key, "restore_token")) {
            _ = try r.enter('v', "s");
            const v = try self.gpa.dupeSentinel(u8, try r.string(), 0);
            if (self.restore_token) |old| self.gpa.free(old);
            self.restore_token = v;
            try r.exit();
        } else if (std.mem.eql(u8, key, "streams")) {
            try self.readStreams(r);
        } else try r.skip("v");
        try r.exit();
    }
    try r.exit();

    switch (self.state) {
        .creating => {
            self.state = .selecting;
            try self.request("SelectSources");
        },
        .selecting => {
            self.state = .starting;
            try self.request("Start");
        },
        .starting => {
            self.state = .opening;
            const m = try self.bus.method(dest, obj, iface, "OpenPipeWireRemote");
            try m.objectPath(self.session.?);
            try m.options(.{});
            self.setCall(try self.bus.call(m, onRemote, self));
        },
        else => {},
    }
}

/// streams: a(ua{sv}) — node id + properties (size, source_type).
fn readStreams(self: *ScreenCast, r: dbus.Reader) !void {
    _ = try r.enter('v', "a(ua{sv})");
    _ = try r.enter('a', "(ua{sv})");
    while (try r.enter('r', "ua{sv}")) {
        var s: Stream = .{ .node = try r.u32_() };
        _ = try r.enter('a', "{sv}");
        while (try r.enter('e', "sv")) {
            const k = try r.string();
            if (std.mem.eql(u8, k, "size")) {
                _ = try r.enter('v', "(ii)");
                _ = try r.enter('r', "ii");
                s.width = try r.i32_();
                s.height = try r.i32_();
                try r.exit();
                try r.exit();
            } else if (std.mem.eql(u8, k, "source_type")) {
                _ = try r.enter('v', "u");
                s.source_type = try r.u32_();
                try r.exit();
            } else try r.skip("v");
            try r.exit();
        }
        try r.exit();
        try r.exit();
        if (self.n_streams < self.streams.len) {
            self.streams[self.n_streams] = s;
            self.n_streams += 1;
        }
    }
    try r.exit();
    try r.exit();
}

fn onRemote(ctx: *anyopaque, r: dbus.Reader) void {
    const self: *ScreenCast = @ptrCast(@alignCast(ctx));
    if (r.errorName()) |e| return self.fail("OpenPipeWireRemote", e);
    const fd = r.fd() catch return self.fail("OpenPipeWireRemote", "no fd");
    // The message owns its fd: keep our own.
    const d = std.os.linux.fcntl(fd, std.os.linux.F.DUPFD_CLOEXEC, 3);
    if (std.os.linux.errno(d) != .SUCCESS) return self.fail("OpenPipeWireRemote", "dup of its fd failed");
    self.fd = @intCast(d);
    self.state = .ready;
    if (self.n_streams == 0) return self.fail("Start", "no streams chosen");
    log.info("ready: pipewire fd {d}, {d} stream(s)", .{ self.fd, self.n_streams });
}

fn fail(self: *ScreenCast, what: []const u8, why: []const u8) void {
    log.err("screencast {s} ({t}): {s}", .{ what, self.state, why });
    self.state = .failed;
}

/// The chosen streams (ready).
pub fn chosen(self: *const ScreenCast) []const Stream {
    return self.streams[0..self.n_streams];
}
