//! The one registry of GPU resources: every image and buffer lives here and is
//! named by a typed, generational id (`ImageId`, `BufferId`) — stale ids are
//! caught, never aliased. Owners keep ids; `image(id)` / `buffer(id)` give a pointer
//! that stays valid until the resource is destroyed. Destruction is immediate
//! (`destroy*`) or after the GPU is done (`ctx.retire.after(..., .{ .image = id })`).
//! At context teardown, anything still live is reported by label and id (a leak).
//!
//! Owned by `Context` (`ctx.resources`); thread-safe.
const Resources = @This();
const std = @import("std");
const sys = @import("sys");
const Context = @import("Context.zig");
const Image = @import("Image.zig");
const Buffer = @import("Buffer.zig");
const Arena = @import("Arena.zig");
const log = std.log.scoped(.gpu);

fn Entry(comptime T: type) type {
    return struct { value: T, label: []const u8 };
}

const Images = sys.SlotMap(Entry(Image));
const Buffers = sys.SlotMap(Entry(Buffer));
pub const ImageId = Images.Id;
pub const BufferId = Buffers.Id;

gpa: std.mem.Allocator,
images: Images = .{},
buffers: Buffers = .{},
lock: sys.SpinLock = .{},
/// Device memory behind live images; bytes of live buffers.
image_bytes: u64 = 0,
buffer_bytes: u64 = 0,

pub fn init(gpa: std.mem.Allocator) Resources {
    return .{ .gpa = gpa };
}

/// Every resource must be gone (after `retire.drain`); leftovers are reported, then
/// freed.
pub fn deinit(self: *Resources, ctx: *const Context) void {
    var leaked = false;
    var it = self.images.iterator();
    while (it.next()) |e| {
        log.err("leaked image {f} '{s}' ({d}x{d} {t})", .{ e.id, e.value.label, e.value.value.extent.width, e.value.value.extent.height, e.value.value.format });
        e.value.value.deinit(ctx);
        leaked = true;
    }
    var bt = self.buffers.iterator();
    while (bt.next()) |e| {
        log.err("leaked buffer {f} '{s}' ({d} bytes)", .{ e.id, e.value.label, e.value.value.size });
        e.value.value.deinit(ctx);
        leaked = true;
    }
    self.images.deinit(self.gpa);
    self.buffers.deinit(self.gpa);
    std.debug.assert(!leaked);
}

/// A new image; `label` (static) names it in leak reports and debugging.
pub fn createImage(self: *Resources, ctx: *const Context, label: []const u8, desc: Image.Desc) !ImageId {
    var img = try Image.create(ctx, desc);
    errdefer img.deinit(ctx);
    self.lock.lock();
    defer self.lock.unlock();
    const id = try self.images.insert(self.gpa, .{ .value = img, .label = label });
    self.image_bytes += img.allocation.size;
    return id;
}

/// Mapped storage buffer (see Buffer.init).
pub fn createBuffer(self: *Resources, ctx: *const Context, label: []const u8, size: u64) !BufferId {
    return self.createBufferIn(ctx, label, .storage, size, 256);
}

/// GPU-only buffer (fill with Recorder.copyToBuffer).
pub fn createDeviceBuffer(self: *Resources, ctx: *const Context, label: []const u8, size: u64) !BufferId {
    return self.createBufferIn(ctx, label, .device, size, 256);
}

pub fn createBufferIn(self: *Resources, ctx: *const Context, label: []const u8, class: Arena.Class, size: u64, alignment: u64) !BufferId {
    var b = try Buffer.init(ctx, class, size, alignment);
    errdefer b.deinit(ctx);
    self.lock.lock();
    defer self.lock.unlock();
    const id = try self.buffers.insert(self.gpa, .{ .value = b, .label = label });
    self.buffer_bytes += b.size;
    return id;
}

pub fn image(self: *Resources, id: ImageId) *Image {
    self.lock.lock();
    defer self.lock.unlock();
    return &self.images.get(id).value;
}

pub fn buffer(self: *Resources, id: BufferId) *Buffer {
    self.lock.lock();
    defer self.lock.unlock();
    return &self.buffers.get(id).value;
}

/// Destroy now (the GPU no longer uses it).
pub fn destroyImage(self: *Resources, ctx: *const Context, id: ImageId) void {
    var e = blk: {
        self.lock.lock();
        defer self.lock.unlock();
        const e = self.images.remove(id);
        self.image_bytes -= e.value.allocation.size;
        break :blk e;
    };
    e.value.deinit(ctx);
}

pub fn destroyBuffer(self: *Resources, ctx: *const Context, id: BufferId) void {
    var e = blk: {
        self.lock.lock();
        defer self.lock.unlock();
        const e = self.buffers.remove(id);
        self.buffer_bytes -= e.value.size;
        break :blk e;
    };
    e.value.deinit(ctx);
}

/// Live counts (debug overlay, tests).
pub const Counts = struct { images: u32, buffers: u32, image_bytes: u64, buffer_bytes: u64 };

pub fn counts(self: *Resources) Counts {
    self.lock.lock();
    defer self.lock.unlock();
    return .{ .images = self.images.count(), .buffers = self.buffers.count(), .image_bytes = self.image_bytes, .buffer_bytes = self.buffer_bytes };
}
