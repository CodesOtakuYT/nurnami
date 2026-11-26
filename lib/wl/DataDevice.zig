//! Drag-and-drop *into* our surfaces (wl_data_device, one per seat): files dropped
//! from a file manager arrive as a `text/uri-list` offer. We accept that type
//! (copy), and on drop receive the list through a pipe read on the io_uring loop —
//! never blocking: the source client writes while we keep running. The parsed local
//! paths become one `drop` input event for the surface under the drop.
//!
//! Only file drops are accepted; any other offer is refused (so the compositor shows
//! "can't drop here").
const DataDevice = @This();
const std = @import("std");
const c = @import("c");
const sys = @import("sys");
const listener = @import("listener.zig");
const linux = std.os.linux;
const log = std.log.scoped(.wl);

const uri_list = "text/uri-list";

gpa: std.mem.Allocator,
device: *c.struct_wl_data_device,
loop: *sys.Loop,
display: *c.struct_wl_display,
/// Where a finished drop goes (the seat's event queue).
sink: Sink,
/// The offer being introduced (data_offer → its mime types → enter).
pending: ?*Offer = null,
/// The offer currently over one of our surfaces, and where.
over: ?struct { offer: *Offer, surface: *c.struct_wl_surface, serial: u32 } = null,
/// A drop whose list is still being read.
reading: ?*Read = null,

pub const Sink = struct {
    ctx: *anyopaque,
    drop: *const fn (ctx: *anyopaque, surface: *c.struct_wl_surface, paths: [][:0]u8) void,
};

const Offer = struct {
    offer: *c.struct_wl_data_offer,
    has_uris: bool = false,
};

const Read = struct {
    dd: *DataDevice,
    offer: *Offer,
    surface: *c.struct_wl_surface,
    fd: linux.fd_t,
    op: sys.Op = .{ .callback = onRead },
    buf: [4096]u8 = undefined,
    data: std.ArrayList(u8) = .empty,
};

pub fn create(gpa: std.mem.Allocator, mgr: *c.struct_wl_data_device_manager, seat: *c.struct_wl_seat, display: *c.struct_wl_display, loop: *sys.Loop, sink: Sink) !*DataDevice {
    const self = try gpa.create(DataDevice);
    self.* = .{ .gpa = gpa, .device = c.wl_data_device_manager_get_data_device(mgr, seat).?, .loop = loop, .display = display, .sink = sink };
    _ = c.wl_data_device_add_listener(self.device, &device_l, self);
    return self;
}

pub fn destroy(self: *DataDevice) void {
    // A read in flight owns its offer; let it finish into the void.
    if (self.reading) |r| r.dd = undefined;
    if (self.over) |o| self.dropOffer(o.offer);
    if (self.pending) |p| self.dropOffer(p);
    c.wl_data_device_release(self.device);
    self.gpa.destroy(self);
}

fn dropOffer(self: *DataDevice, o: *Offer) void {
    c.wl_data_offer_destroy(o.offer);
    self.gpa.destroy(o);
}

const device_l = listener.fill(c.struct_wl_data_device_listener, struct {
    pub fn data_offer(data: ?*anyopaque, _: ?*c.struct_wl_data_device, id: ?*c.struct_wl_data_offer) callconv(.c) void {
        const self = from(data);
        const o = self.gpa.create(Offer) catch @panic("oom");
        o.* = .{ .offer = id.? };
        _ = c.wl_data_offer_add_listener(id.?, &offer_l, o);
        if (self.pending) |p| self.dropOffer(p);
        self.pending = o;
    }
    pub fn enter(data: ?*anyopaque, _: ?*c.struct_wl_data_device, serial: u32, surface: ?*c.struct_wl_surface, _: c.wl_fixed_t, _: c.wl_fixed_t, id: ?*c.struct_wl_data_offer) callconv(.c) void {
        const self = from(data);
        const o = self.pending orelse return; // selection-only offers have no enter
        if (id == null or o.offer != id.?) return;
        self.pending = null;
        self.over = .{ .offer = o, .surface = surface.?, .serial = serial };
        if (o.has_uris) {
            c.wl_data_offer_accept(o.offer, serial, uri_list);
            c.wl_data_offer_set_actions(o.offer, c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY, c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY);
        } else c.wl_data_offer_accept(o.offer, serial, null);
    }
    pub fn leave(data: ?*anyopaque, _: ?*c.struct_wl_data_device) callconv(.c) void {
        const self = from(data);
        if (self.over) |o| self.dropOffer(o.offer);
        self.over = null;
    }
    pub fn drop(data: ?*anyopaque, _: ?*c.struct_wl_data_device) callconv(.c) void {
        const self = from(data);
        const o = self.over orelse return;
        self.over = null;
        if (!o.offer.has_uris or self.reading != null) return self.dropOffer(o.offer);
        self.receive(o.offer, o.surface) catch |e| {
            log.err("drop: {t}", .{e});
            self.dropOffer(o.offer);
        };
    }
    pub fn selection(data: ?*anyopaque, _: ?*c.struct_wl_data_device, id: ?*c.struct_wl_data_offer) callconv(.c) void {
        // Clipboard offers: not used; free what we were introduced to.
        const self = from(data);
        if (self.pending) |p| if (id != null and p.offer == id.?) {
            self.dropOffer(p);
            self.pending = null;
        };
    }
});

const offer_l = listener.fill(c.struct_wl_data_offer_listener, struct {
    pub fn offer(data: ?*anyopaque, _: ?*c.struct_wl_data_offer, mime: [*c]const u8) callconv(.c) void {
        const o: *Offer = @ptrCast(@alignCast(data));
        if (std.mem.eql(u8, std.mem.span(mime), uri_list)) o.has_uris = true;
    }
});

fn from(data: ?*anyopaque) *DataDevice {
    return @ptrCast(@alignCast(data));
}

/// Ask the source for the list; read it from a pipe on the loop.
fn receive(self: *DataDevice, o: *Offer, surface: *c.struct_wl_surface) !void {
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    c.wl_data_offer_receive(o.offer, uri_list, fds[1]);
    _ = linux.close(fds[1]);
    _ = c.wl_display_flush(self.display);
    const r = try self.gpa.create(Read);
    r.* = .{ .dd = self, .offer = o, .surface = surface, .fd = fds[0] };
    self.reading = r;
    self.loop.read(&r.op, r.fd, &r.buf, std.math.maxInt(u64)); // pipe: current position
}

fn onRead(op: *sys.Op, res: i32) void {
    const r: *Read = @fieldParentPtr("op", op);
    const self = r.dd;
    if (res > 0) {
        r.data.appendSlice(self.gpa, r.buf[0..@intCast(res)]) catch @panic("oom");
        self.loop.read(&r.op, r.fd, &r.buf, std.math.maxInt(u64));
        return;
    }
    if (res < 0) log.err("drop: reading the uri list: errno {d}", .{-res});
    _ = linux.close(r.fd);
    c.wl_data_offer_finish(r.offer.offer);
    const paths = sys.uri.localPaths(self.gpa, r.data.items) catch @panic("oom");
    if (paths.len > 0) self.sink.drop(self.sink.ctx, r.surface, paths) else self.gpa.free(paths);
    self.dropOffer(r.offer);
    r.data.deinit(self.gpa);
    self.reading = null;
    self.gpa.destroy(r);
}
