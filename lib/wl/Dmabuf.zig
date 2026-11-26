//! Default dmabuf feedback: the compositor's main DRM device and the
//! (format, modifier) pairs it can scan out / sample. `present` intersects
//! this with what Vulkan can export.
const Dmabuf = @This();
const std = @import("std");
const c = @import("c");
const listener = @import("listener.zig");

pub const FormatModifier = struct { format: u32, modifier: u64, device: u64 };

gpa: std.mem.Allocator,
feedback: *c.struct_zwp_linux_dmabuf_feedback_v1,
table: []align(std.heap.page_size_min) const u8 = &.{},
main_device: u64 = 0,
tranche_device: u64 = 0,
/// All tranches, tagged with their target device (dev_t). Optimus laptops list
/// several devices; `present` picks the NVIDIA one.
formats: std.ArrayList(FormatModifier) = .empty,
done: bool = false,

pub fn init(self: *Dmabuf, gpa: std.mem.Allocator, mgr: *c.struct_zwp_linux_dmabuf_v1) !void {
    self.* = .{ .gpa = gpa, .feedback = c.zwp_linux_dmabuf_v1_get_default_feedback(mgr).? };
    _ = c.zwp_linux_dmabuf_feedback_v1_add_listener(self.feedback, &feedback_l, self);
}

pub fn deinit(self: *Dmabuf, gpa: std.mem.Allocator) void {
    self.formats.deinit(gpa);
    if (self.table.len > 0) std.posix.munmap(self.table);
    c.zwp_linux_dmabuf_feedback_v1_destroy(self.feedback);
}

pub fn modifiersFor(self: *const Dmabuf, gpa: std.mem.Allocator, device: u64, format: u32) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    for (self.formats.items) |f| if (f.format == format and f.device == device) try out.append(gpa, f.modifier);
    return out.toOwnedSlice(gpa);
}

fn from(data: ?*anyopaque) *Dmabuf {
    return @ptrCast(@alignCast(data));
}

fn devT(arr: [*c]c.struct_wl_array) u64 {
    var d: u64 = 0;
    @memcpy(std.mem.asBytes(&d)[0..@min(8, arr.*.size)], @as([*]const u8, @ptrCast(arr.*.data))[0..@min(8, arr.*.size)]);
    return d;
}

const feedback_l = listener.fill(c.struct_zwp_linux_dmabuf_feedback_v1_listener, struct {
    pub fn format_table(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, fd: i32, size: u32) callconv(.c) void {
        const self = from(data);
        defer _ = std.os.linux.close(fd);
        if (self.table.len > 0) std.posix.munmap(self.table);
        self.table = std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0) catch @panic("wl: dmabuf table mmap");
    }
    pub fn main_device(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, dev: [*c]c.struct_wl_array) callconv(.c) void {
        from(data).main_device = devT(dev);
    }
    pub fn tranche_target_device(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, dev: [*c]c.struct_wl_array) callconv(.c) void {
        from(data).tranche_device = devT(dev);
    }
    pub fn tranche_formats(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1, indices: [*c]c.struct_wl_array) callconv(.c) void {
        const self = from(data);
        const idx: [*]const u16 = @ptrCast(@alignCast(indices.*.data));
        for (idx[0 .. indices.*.size / 2]) |i| {
            // table entry: u32 format, u32 pad, u64 modifier
            const e = self.table[@as(usize, i) * 16 ..][0..16];
            const fm: FormatModifier = .{ .format = std.mem.readInt(u32, e[0..4], .little), .modifier = std.mem.readInt(u64, e[8..16], .little), .device = self.tranche_device };
            for (self.formats.items) |f| {
                if (f.format == fm.format and f.modifier == fm.modifier and f.device == fm.device) break;
            } else self.formats.append(self.gpa, fm) catch @panic("oom");
        }
    }
    pub fn done(data: ?*anyopaque, _: ?*c.struct_zwp_linux_dmabuf_feedback_v1) callconv(.c) void {
        from(data).done = true;
    }
});
