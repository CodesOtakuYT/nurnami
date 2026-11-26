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

pub fn wait(self: *const Timeline, ctx: *const Context, value: u64) !void {
    _ = try ctx.device.waitSemaphores(&.{
        .semaphore_count = 1,
        .p_semaphores = @ptrCast(&self.semaphore),
        .p_values = @ptrCast(&value),
    }, std.math.maxInt(u64));
}

const std = @import("std");
