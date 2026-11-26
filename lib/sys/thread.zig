//! The one way to start a thread. Every thread the runtime or its libraries create
//! goes through `spawn`, which:
//!   * blocks SIGINT/SIGTERM in the new thread (they're consumed through a signalfd
//!     on the runtime thread; a stray delivery to a worker would kill the process),
//!   * names it (visible in top/gdb/perf as `nur:<name>`),
//!   * tears down per-thread state on exit (the BlockingIo ring),
//!   * logs start/exit under the `thread` scope.
const std = @import("std");
const linux = std.os.linux;
const BlockingIo = @import("BlockingIo.zig");
const log = std.log.scoped(.thread);

pub const Thread = std.Thread;

/// Start `f(args...)` on a new thread named `name` (≤ 11 chars shown).
pub fn spawn(comptime name: []const u8, comptime f: anytype, args: anytype) !Thread {
    // Spawn with the signals blocked so the thread inherits the mask from birth (no
    // window where it could take one), then restore ours.
    var block = linux.sigemptyset();
    linux.sigaddset(&block, .INT);
    linux.sigaddset(&block, .TERM);
    var old: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &block, &old);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    const Wrap = struct {
        fn run(a: @TypeOf(args)) void {
            var buf: [16]u8 = @splat(0);
            const full = "nur:" ++ name;
            @memcpy(buf[0..@min(full.len, 15)], full[0..@min(full.len, 15)]);
            _ = linux.prctl(@intFromEnum(linux.PR.SET_NAME), @intFromPtr(&buf), 0, 0, 0);
            log.debug("{s} started (tid {d})", .{ name, linux.gettid() });
            defer {
                BlockingIo.deinitThread();
                log.debug("{s} exited", .{name});
            }
            @call(.auto, f, a);
        }
    };
    return Thread.spawn(.{}, Wrap.run, .{args});
}

test "spawned threads run with SIGINT/SIGTERM blocked and are named" {
    const Probe = struct {
        fn f(out: *[2]bool) void {
            var cur: linux.sigset_t = undefined;
            _ = linux.sigprocmask(linux.SIG.BLOCK, null, &cur);
            out[0] = linux.sigismember(&cur, .INT) and linux.sigismember(&cur, .TERM);
            var name: [16]u8 = undefined;
            _ = linux.prctl(@intFromEnum(linux.PR.GET_NAME), @intFromPtr(&name), 0, 0, 0);
            out[1] = std.mem.eql(u8, std.mem.sliceTo(&name, 0), "nur:probe");
        }
    };
    var out: [2]bool = .{ false, false };
    const t = try spawn("probe", Probe.f, .{&out});
    t.join();
    try std.testing.expect(out[0] and out[1]);
}
