//! Binary semaphore that moves fences across the process boundary as sync_files:
//! export after a signaling submit (render done → compositor), or import before a
//! waiting submit (compositor release → GPU waits, CPU never blocks).
//! Both directions use copy/temporary transference, so one semaphore is reusable.
const SyncFileSemaphore = @This();
const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");

semaphore: vk.Semaphore,

pub fn init(ctx: *const Context) !SyncFileSemaphore {
    const ex: vk.ExportSemaphoreCreateInfo = .{ .handle_types = .{ .sync_fd = true } };
    return .{ .semaphore = try ctx.device.createSemaphore(&.{ .p_next = &ex }, null) };
}

pub fn deinit(self: *SyncFileSemaphore, ctx: *const Context) void {
    ctx.device.destroySemaphore(self.semaphore, null);
}

pub fn signal(self: *const SyncFileSemaphore) vk.SemaphoreSubmitInfo {
    return .{ .semaphore = self.semaphore, .value = 0, .stage_mask = .{ .all_commands = true }, .device_index = 0 };
}

/// Call after the signaling submission. Caller owns the fd.
pub fn exportSyncFile(self: *const SyncFileSemaphore, ctx: *const Context) !std.posix.fd_t {
    return ctx.device.getSemaphoreFdKHR(&.{ .semaphore = self.semaphore, .handle_type = .{ .sync_fd = true } });
}

/// Wait for the imported fence before `stage` (the first stage touching the guarded
/// resource), not before everything.
pub fn wait(self: *const SyncFileSemaphore, stage: vk.PipelineStageFlags2) vk.SemaphoreSubmitInfo {
    return .{ .semaphore = self.semaphore, .value = 0, .stage_mask = stage, .device_index = 0 };
}

/// Temporarily import `fd`'s fence; the next submit waiting on this semaphore
/// consumes it. Takes ownership of `fd`.
pub fn importSyncFile(self: *const SyncFileSemaphore, ctx: *const Context, fd: std.posix.fd_t) !void {
    try ctx.device.importSemaphoreFdKHR(&.{
        .semaphore = self.semaphore,
        .flags = .{ .temporary = true },
        .handle_type = .{ .sync_fd = true },
        .fd = fd,
    });
}
