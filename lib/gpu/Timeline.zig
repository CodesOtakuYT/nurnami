//! A queue's timeline semaphore. Every submission signals the next value; waiting is
//! by value. This is the only GPU→CPU sync primitive we use (no fences).
const Timeline = @This();
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Resources = @import("Resources.zig");

id: Resources.Id(.timeline),
semaphore: vk.Semaphore,
value: u64 = 0,

/// `label` (static) names it in the registry.
pub fn init(ctx: *const Context, label: []const u8) !Timeline {
    const ti: vk.SemaphoreTypeCreateInfo = .{ .semaphore_type = .timeline, .initial_value = 0 };
    const sem = try ctx.device.createSemaphore(&.{ .p_next = &ti }, null);
    errdefer ctx.device.destroySemaphore(sem, null);
    return .{ .id = try ctx.resources.add(.timeline, label, sem), .semaphore = sem };
}

pub fn deinit(self: *Timeline, ctx: *const Context) void {
    ctx.resources.destroy(ctx, .timeline, self.id);
}

/// Highest value the GPU has reached.
pub fn completed(self: *const Timeline, ctx: *const Context) !u64 {
    return ctx.device.getSemaphoreCounterValue(self.semaphore);
}

/// A GPU wait longer than this is a hang (a runaway shader, a lost device), never
/// legitimate work: fail loudly instead of sleeping forever.
pub const hang_ns: u64 = 10 * std.time.ns_per_s;

pub fn wait(self: *const Timeline, ctx: *const Context, value: u64) !void {
    const r = try ctx.device.waitSemaphores(&.{
        .semaphore_count = 1,
        .p_semaphores = @ptrCast(&self.semaphore),
        .p_values = @ptrCast(&value),
    }, hang_ns);
    if (r == .timeout) {
        const reached = ctx.device.getSemaphoreCounterValue(self.semaphore) catch 0;
        std.log.scoped(.gpu).err("GPU hang: waited {d} s for timeline value {d} (reached {d})", .{ hang_ns / std.time.ns_per_s, value, reached });
        return error.GpuHang;
    }
}

const std = @import("std");
