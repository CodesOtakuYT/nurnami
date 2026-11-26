//! The one log sink. Every library logs through `std.log.scoped(.<lib>)`; executables
//! install it with `pub const std_options = sys.log.options;`.
//!
//! err/warn always print. info/debug print only for scopes listed in NURNAMI_LOG
//! (comma separated, `all` for everything), e.g. NURNAMI_LOG=layer,video,audio.
//! Lines carry a monotonic ms timestamp and the thread id, so traces from the
//! runtime and decode threads interleave readably.
const std = @import("std");
const time = @import("time.zig");
const SpinLock = @import("SpinLock.zig");

pub const options: std.Options = .{ .log_level = .debug, .logFn = logFn };

var lock: SpinLock = .{};
var parsed: std.atomic.Value(bool) = .init(false);
var enabled_buf: [256]u8 = undefined;
var enabled: []const u8 = "";

fn wanted(scope: []const u8) bool {
    if (!parsed.load(.acquire)) {
        const env = std.c.getenv("NURNAMI_LOG");
        if (env) |e| {
            const s = std.mem.sliceTo(e, 0);
            const n = @min(s.len, enabled_buf.len);
            @memcpy(enabled_buf[0..n], s[0..n]);
            enabled = enabled_buf[0..n];
        }
        parsed.store(true, .release);
    }
    var it = std.mem.tokenizeScalar(u8, enabled, ',');
    while (it.next()) |x| if (std.mem.eql(u8, x, "all") or std.mem.eql(u8, x, scope)) return true;
    return false;
}

/// Is debug output enabled for `scope`? (Lets callers skip building expensive traces.)
pub fn on(comptime scope: @EnumLiteral()) bool {
    return wanted(@tagName(scope));
}

fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    if (@intFromEnum(level) > @intFromEnum(std.log.Level.warn) and !wanted(@tagName(scope))) return;
    lock.lock();
    defer lock.unlock();
    std.debug.print("[{d:>12.3} {d}] {s}({s}): " ++ fmt ++ "\n", .{
        @as(f64, @floatFromInt(time.monotonicNs())) / 1e6,
        std.os.linux.gettid(),
        level.asText(),
        @tagName(scope),
    } ++ args);
}
