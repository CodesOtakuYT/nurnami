//! The one registry of GPU objects: every Vulkan object we create — images,
//! buffers, shaders, semaphores, YCbCr conversions, command pools — lives here,
//! named by a typed generational id (`Id(.image)`, `Id(.shader)`, …): a stale id is
//! caught, never aliased; ids of different kinds don't mix.
//!
//! Owners keep ids. Wrappers (Timeline, Recorder, Ycbcr, …) create their Vulkan
//! object, `add` it here, and keep the id (plus the handle value for hot paths);
//! destruction always comes back here — `destroy` now, or `ctx.retire.after` once
//! the GPU is done — so every kind is freed the same way, counted the same way, and
//! reported by label if leaked at teardown.
//!
//! (Image views live and die with their image; buffer memory ranges are the
//! arena's. Descriptor-heap slots are generation-checked by `gpu.Heap`.)
//!
//! Owned by `Context` (`ctx.resources`); thread-safe.
const Resources = @This();
const std = @import("std");
const vk = @import("vulkan");
const sys = @import("sys");
const Context = @import("Context.zig");
const Image = @import("Image.zig");
const Buffer = @import("Buffer.zig");
const Arena = @import("Arena.zig");
const Shaders = @import("Shaders.zig");
const log = std.log.scoped(.gpu);

pub const Kind = enum { image, buffer, shader, timeline, semaphore, ycbcr, command_pool, query_pool };

/// What the registry holds for each kind.
pub fn Value(comptime k: Kind) type {
    return switch (k) {
        .image => Image,
        .buffer => Buffer,
        .shader => Shaders.Entry,
        .timeline, .semaphore => vk.Semaphore,
        .ycbcr => vk.SamplerYcbcrConversion,
        .command_pool => vk.CommandPool,
        .query_pool => vk.QueryPool,
    };
}

fn Entry(comptime T: type) type {
    return struct { value: T, label: []const u8 };
}

fn Map(comptime k: Kind) type {
    return sys.SlotMap(Entry(Value(k)));
}

/// The id type of kind `k`.
pub fn Id(comptime k: Kind) type {
    return Map(k).Id;
}

pub const ImageId = Id(.image);
pub const BufferId = Id(.buffer);
pub const ShaderId = Id(.shader);

gpa: std.mem.Allocator,
maps: struct {
    image: Map(.image) = .{},
    buffer: Map(.buffer) = .{},
    shader: Map(.shader) = .{},
    timeline: Map(.timeline) = .{},
    semaphore: Map(.semaphore) = .{},
    ycbcr: Map(.ycbcr) = .{},
    command_pool: Map(.command_pool) = .{},
    query_pool: Map(.query_pool) = .{},
} = .{},
lock: sys.SpinLock = .{},
/// Device memory behind live images; bytes of live buffers.
image_bytes: u64 = 0,
buffer_bytes: u64 = 0,

pub fn init(gpa: std.mem.Allocator) Resources {
    return .{ .gpa = gpa };
}

fn map(self: *Resources, comptime k: Kind) *Map(k) {
    return &@field(self.maps, @tagName(k));
}

/// Every object must be gone (after `retire.drain`); leftovers are reported by kind,
/// label and id, freed, and fail the assertion.
pub fn deinit(self: *Resources, ctx: *const Context) void {
    var leaked: usize = 0;
    inline for (comptime std.meta.tags(Kind)) |k| {
        const m = self.map(k);
        var it = m.iterator();
        while (it.next()) |e| {
            log.err("leaked {t} {f} '{s}'", .{ k, e.id, e.value.label });
            free(k, ctx, &e.value.value);
            leaked += 1;
        }
        m.deinit(self.gpa);
    }
    std.debug.assert(leaked == 0);
}

fn free(comptime k: Kind, ctx: *const Context, v: *Value(k)) void {
    switch (k) {
        .image => v.deinit(ctx),
        .buffer => v.deinit(ctx),
        .shader => ctx.device.destroyShaderEXT(v.handle, null),
        .timeline, .semaphore => ctx.device.destroySemaphore(v.*, null),
        .ycbcr => ctx.device.destroySamplerYcbcrConversion(v.*, null),
        .command_pool => ctx.device.destroyCommandPool(v.*, null),
        .query_pool => ctx.device.destroyQueryPool(v.*, null),
    }
}

/// Register a created object; `label` (static) names it in leak reports and the
/// debug overlay.
pub fn add(self: *Resources, comptime k: Kind, label: []const u8, value: Value(k)) !Id(k) {
    self.lock.lock();
    defer self.lock.unlock();
    const id = try self.map(k).insert(self.gpa, .{ .value = value, .label = label });
    switch (k) {
        .image => self.image_bytes += value.allocation.size,
        .buffer => self.buffer_bytes += value.size,
        else => {},
    }
    return id;
}

/// The object; the pointer stays valid until it is destroyed. Panics on a stale id.
pub fn get(self: *Resources, comptime k: Kind, id: Id(k)) *Value(k) {
    self.lock.lock();
    defer self.lock.unlock();
    return &self.map(k).get(id).value;
}

/// Null if `id` was destroyed (its generation moved on).
pub fn tryGet(self: *Resources, comptime k: Kind, id: Id(k)) ?*Value(k) {
    self.lock.lock();
    defer self.lock.unlock();
    const e = self.map(k).tryGet(id) orelse return null;
    return &e.value;
}

/// Destroy now (the GPU no longer uses it). The id, and every copy, goes stale.
pub fn destroy(self: *Resources, ctx: *const Context, comptime k: Kind, id: Id(k)) void {
    var e = blk: {
        self.lock.lock();
        defer self.lock.unlock();
        const e = self.map(k).remove(id);
        switch (k) {
            .image => self.image_bytes -= e.value.allocation.size,
            .buffer => self.buffer_bytes -= e.value.size,
            else => {},
        }
        break :blk e;
    };
    free(k, ctx, &e.value);
}

// ── constructors for the kinds built from a description ──

pub fn createImage(self: *Resources, ctx: *const Context, label: []const u8, desc: Image.Desc) !ImageId {
    var img = try Image.create(ctx, desc);
    errdefer img.deinit(ctx);
    return self.add(.image, label, img);
}

/// Mapped storage buffer.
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
    return self.add(.buffer, label, b);
}

// ── views ──

pub const Counts = struct {
    live: std.EnumArray(Kind, u32),
    image_bytes: u64,
    buffer_bytes: u64,
};

pub fn counts(self: *Resources) Counts {
    self.lock.lock();
    defer self.lock.unlock();
    var live: std.EnumArray(Kind, u32) = .initFill(0);
    inline for (comptime std.meta.tags(Kind)) |k| live.set(k, self.map(k).count());
    return .{ .live = live, .image_bytes = self.image_bytes, .buffer_bytes = self.buffer_bytes };
}

/// A copy of every live shader (with driver statistics), sorted by name.
pub fn shaders(self: *Resources, gpa: std.mem.Allocator) ![]Shaders.Entry {
    self.lock.lock();
    const m = self.map(.shader);
    const out = gpa.alloc(Shaders.Entry, m.count()) catch |e| {
        self.lock.unlock();
        return e;
    };
    var it = m.iterator();
    var i: usize = 0;
    while (it.next()) |e| : (i += 1) out[i] = e.value.value;
    self.lock.unlock();
    std.mem.sort(Shaders.Entry, out, {}, struct {
        fn lt(_: void, a: Shaders.Entry, b: Shaders.Entry) bool {
            return std.mem.lessThan(u8, a.info.name, b.info.name);
        }
    }.lt);
    return out;
}
