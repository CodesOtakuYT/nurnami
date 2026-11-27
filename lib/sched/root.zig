//! sched: sharing the machine between runs.
//!
//!   * admission — a run declares what it needs (runs.Needs: GPU memory, cores,
//!     memory); what it reserves is that, or what the same command used last
//!     time if more (`reservation`). It starts only while the reservations of
//!     the runs going (plus its own) fit the machine (sysmon.capacity), else it
//!     waits, queued — until its deadline. A request the machine can never
//!     meet is refused at once. The decision is taken under a lock on the runs
//!     directory: two runs can't both take the last room.
//!   * enforcement — each run's processes go into a systemd transient scope
//!     (D-Bus StartTransientUnit on the user's manager): its own cgroup, with
//!     MemoryMax / CPUQuota from the needs. The kernel holds the run to them;
//!     `kill` empties the cgroup (cgroup.kill: every process, even ones that
//!     left the process group); sysmon reads the cgroup's own accounting. GPU
//!     memory has no cgroup controller (NVIDIA): it is admitted by reservation
//!     and measured (sysmon), not enforced.
const std = @import("std");
const sys = @import("sys");
const dbus = @import("dbus");
const runs = @import("runs");
const sysmon = @import("sysmon");
const linux = std.os.linux;

// ── admission ──

/// Of the GPU memory free now, what runs may reserve (the desktop's use
/// moves; some slack for it).
pub const gpu_share = 0.9;
/// Of the machine's memory, what runs may reserve (the desktop, the page
/// cache).
pub const mem_share = 0.8;

/// What a run reserves: what it declares, or what the same command line used
/// at its peak in its latest finished run, whichever is more (a learned peak
/// above the machine is held to the machine: it ran, so it fits). A
/// declaration the machine can never meet is `error.Impossible` (`why` says
/// which).
pub fn reservation(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, self_log: []const u8, declared: runs.Needs, why: *[]const u8) !runs.Needs {
    const cap = sysmon.capacity();
    if (declared.cpu > cap.cpus) {
        why.* = "more cores than the machine has";
        return error.Impossible;
    }
    if (cap.mem > 0 and declared.mem_mb * 1e6 > cap.mem * mem_share) {
        why.* = "more memory than runs may reserve on this machine";
        return error.Impossible;
    }
    if (declared.gpu_mb > 0 and declared.gpu_mb * 1e6 > cap.gpu_mem * gpu_share) {
        why.* = "more GPU memory than the card has";
        return error.Impossible;
    }
    const l = try learned(gpa, io, dir, self_log);
    const fit: runs.Needs = .{
        .cpu = @min(l.cpu, cap.cpus),
        .mem_mb = if (cap.mem > 0) @min(l.mem_mb, cap.mem * mem_share / 1e6) else l.mem_mb,
        .gpu_mb = @min(l.gpu_mb, cap.gpu_mem * gpu_share / 1e6),
    };
    return declared.max(fit);
}

/// Wait until `want` (a `reservation`) fits beside the runs already admitted,
/// then admit (call `admitted` under the lock: it records the admission, e.g.
/// in the run's log). `on_wait` is told once when it has to wait, and why.
/// Still waiting at `deadline` (monotonic ns): `error.Timeout`.
pub fn admit(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    self_log: []const u8,
    want: runs.Needs,
    deadline: i64,
    ctx: anytype,
    comptime on_wait: fn (@TypeOf(ctx), []const u8) void,
    comptime admitted: fn (@TypeOf(ctx)) void,
) !void {
    const cap = sysmon.capacity();
    const lock_path = try std.fmt.allocPrintSentinel(gpa, "{s}/.admission.lock", .{dir}, 0);
    defer gpa.free(lock_path);
    const lr = linux.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(lr) != .SUCCESS) return error.Lock;
    const lfd: i32 = @intCast(lr);
    defer _ = linux.close(lfd);
    var told = false;
    while (true) {
        while (true) switch (linux.errno(linux.flock(lfd, linux.LOCK.EX))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.Lock,
        };
        const in_use = reserved(gpa, io, dir, self_log) catch |e| {
            _ = linux.flock(lfd, linux.LOCK.UN);
            return e;
        };
        const short = shortOf(in_use.add(want), cap, in_use, want);
        if (short == null) {
            admitted(ctx);
            _ = linux.flock(lfd, linux.LOCK.UN);
            return;
        }
        _ = linux.flock(lfd, linux.LOCK.UN);
        if (!told) {
            told = true;
            var b: [256]u8 = undefined;
            on_wait(ctx, std.fmt.bufPrint(&b, "{s}: wants {d:.0} MB GPU; {d:.0} MB free on the card, {d:.0} MB of it reserved by runs going; {d:.1}/{d:.0} cores reserved", .{ short.?, want.gpu_mb, sysmon.gpuFree() / 1e6, in_use.gpu_untaken, in_use.sum.cpu, cap.cpus }) catch "waiting for room");
        }
        if (sys.time.realNs() >= deadline) return error.Timeout;
        var ts: linux.timespec = .{ .sec = 0, .nsec = 500 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
}

/// What would not fit, or null. GPU memory: what's free on the card now (the
/// desktop uses it too) minus what admitted runs reserved but haven't taken yet.
fn shortOf(total: runs.Needs, cap: sysmon.Capacity, in_use: Reserved, want: runs.Needs) ?[]const u8 {
    if (cap.gpu_mem > 0 and want.gpu_mb > 0) {
        const headroom = sysmon.gpuFree() - in_use.gpu_untaken * 1e6;
        if (want.gpu_mb * 1e6 > headroom * gpu_share) return "GPU memory";
    }
    if (total.cpu > cap.cpus) return "cores";
    if (cap.mem > 0 and total.mem_mb * 1e6 > cap.mem * mem_share) return "memory";
    return null;
}

/// The reservations of the runs admitted and still going (but `self`), and of
/// their GPU reservations the part not taken yet (reserved − in use now).
const Reserved = struct {
    sum: runs.Needs = .{},
    gpu_untaken: f64 = 0,
    fn add(r: Reserved, n: runs.Needs) runs.Needs {
        return r.sum.add(n);
    }
};

/// The peak the same command line reached in its latest finished run (or
/// none).
fn learned(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, self_log: []const u8) !runs.Needs {
    var me = try runs.Run.init(gpa, self_log);
    defer me.deinit();
    _ = me.update() catch {};
    if (me.command.len == 0) return .{};
    const paths = try runs.list(gpa, io, dir);
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }
    for (paths) |p| { // newest first
        if (std.mem.eql(u8, p, self_log)) continue;
        var r = try runs.Run.init(gpa, p);
        defer r.deinit();
        _ = r.update() catch continue;
        if (r.peak == null or !std.mem.eql(u8, r.command, me.command)) continue;
        return r.peak.?;
    }
    return .{};
}

fn reserved(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, self_log: []const u8) !Reserved {
    var res: Reserved = .{};
    const paths = try runs.list(gpa, io, dir);
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }
    for (paths) |p| {
        if (std.mem.eql(u8, p, self_log)) continue;
        var r = try runs.Run.init(gpa, p);
        defer r.deinit();
        _ = r.update() catch continue; // (a lost run is no longer running)
        if (!r.running() or !r.admitted or !r.needs.any()) continue;
        res.sum = res.sum.add(r.needs);
        if (r.cgroup) |cg| {
            var m = sysmon.Monitor.init();
            const used = m.sample(cg).get(.gpu_memory) / 1e6;
            res.gpu_untaken += @max(0, r.needs.gpu_mb - used);
        } else res.gpu_untaken += r.needs.gpu_mb;
    }
    return res;
}

// ── systemd scopes ──

pub const Scope = struct {
    /// The unit ("nurnami-<name>-<pid>.scope") and its cgroup directory.
    unit: [:0]u8,
    cgroup: []u8,
};

/// Put `pids` (stopped, not yet running anything) into a new transient scope
/// limited by `needs`; returns once they are in it.
pub fn startScope(gpa: std.mem.Allocator, name: []const u8, pids: []const i32, needs: runs.Needs) !Scope {
    var loop = sys.Loop.init(16);
    defer loop.deinit();
    var bus = try dbus.Bus.openSession();
    defer bus.deinit();
    bus.attach(&loop);
    const unit = try unitName(gpa, name, pids[0]);
    errdefer gpa.free(unit);
    const m = try bus.method("org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager", "StartTransientUnit");
    try m.string(unit);
    try m.string("fail");
    try m.open('a', "(sv)");
    try prop(m, "Description", "s");
    try m.string(unit);
    try m.close();
    try m.close();
    try prop(m, "CollectMode", "s");
    try m.string("inactive-or-failed");
    try m.close();
    try m.close();
    try prop(m, "PIDs", "au");
    try m.open('a', "u");
    for (pids) |p| try m.u32_(@intCast(p));
    try m.close();
    try m.close();
    try m.close();
    if (needs.mem_mb > 0) {
        try prop(m, "MemoryMax", "t");
        try m.u64_(@intFromFloat(needs.mem_mb * 1e6));
        try m.close();
        try m.close();
        // Not into swap either (zram would let it run past the limit).
        try prop(m, "MemorySwapMax", "t");
        try m.u64_(0);
        try m.close();
        try m.close();
    }
    if (needs.cpu > 0) {
        try prop(m, "CPUQuotaPerSecUSec", "t");
        try m.u64_(@intFromFloat(needs.cpu * 1e6));
        try m.close();
        try m.close();
    }
    try m.close(); // a(sv)
    try m.open('a', "(sa(sv))");
    try m.close();
    const Reply = struct {
        done: bool = false,
        err: ?[]const u8 = null,
        fn f(ctx: *anyopaque, r: dbus.Reader) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.err = r.errorName();
            self.done = true;
        }
    };
    var reply: Reply = .{};
    const call = try bus.call(m, Reply.f, &reply);
    defer call.release();
    const until = sys.time.realNs() + 5 * std.time.ns_per_s;
    while (!reply.done and sys.time.realNs() < until) {
        bus.dispatch();
        loop.wakeAt(sys.time.realNs() + 50 * std.time.ns_per_ms);
        loop.run(1);
    }
    if (!reply.done) return error.ScopeTimeout;
    if (reply.err) |e| {
        std.log.err("systemd scope: {s}", .{e});
        return error.Scope;
    }
    // systemd moves the processes as the unit starts: wait until they're in.
    var cg: ?[]u8 = null;
    while (sys.time.realNs() < until) {
        if (sysmon.cgroupOf(gpa, pids[0])) |p| {
            if (std.mem.endsWith(u8, p, unit)) {
                cg = p;
                break;
            }
            gpa.free(p);
        }
        var ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
    return .{ .unit = unit, .cgroup = cg orelse return error.ScopeTimeout };
}

/// "nurnami-<name>-<pid>.scope", the name escaped as systemd-escape does
/// (anything but [A-Za-z0-9:_.] as \xHH; '/' as '-').
fn unitName(gpa: std.mem.Allocator, name: []const u8, pid: i32) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "nurnami-");
    for (name, 0..) |ch, i| {
        if (ch == '/') {
            try out.append(gpa, '-');
        } else if (std.ascii.isAlphanumeric(ch) or ch == ':' or ch == '_' or (ch == '.' and i > 0)) {
            try out.append(gpa, ch);
        } else try out.print(gpa, "\\x{x:0>2}", .{ch});
    }
    try out.print(gpa, "-{d}.scope", .{pid});
    return out.toOwnedSliceSentinel(gpa, 0);
}

test "unit names are escaped" {
    const gpa = std.testing.allocator;
    const u = try unitName(gpa, "stop check/é", 42);
    defer gpa.free(u);
    try std.testing.expectEqualStrings("nurnami-stop\\x20check-\\xc3\\xa9-42.scope", u);
}

/// One (sv) property of StartTransientUnit opened up to its value: the caller
/// appends the value, then closes twice (variant, struct).
fn prop(m: dbus.Msg, key: [:0]const u8, sig: [:0]const u8) !void {
    try m.open('r', "sv");
    try m.string(key);
    try m.open('v', sig);
}

/// Every process in the cgroup, at once (cgroup.kill).
pub fn kill(cgroup: []const u8) bool {
    var pb: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "{s}/cgroup.kill", .{cgroup}, 0) catch return false;
    const r = linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(r) != .SUCCESS) return false;
    const fd: i32 = @intCast(r);
    defer _ = linux.close(fd);
    return linux.errno(linux.write(fd, "1", 1)) == .SUCCESS;
}

/// Processes the kernel killed for the memory limit (memory.events oom_kill).
pub fn oomKills(cgroup: []const u8) u64 {
    var pb: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "{s}/memory.events", .{cgroup}, 0) catch return 0;
    var b: [512]u8 = undefined;
    const t = readFile(path, &b) orelse return 0;
    const at = std.mem.indexOf(u8, t, "oom_kill ") orelse return 0;
    const rest = t[at + "oom_kill ".len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    return std.fmt.parseInt(u64, rest[0..end], 10) catch 0;
}

/// Any process still in it.
pub fn populated(cgroup: []const u8) bool {
    var pb: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "{s}/cgroup.events", .{cgroup}, 0) catch return false;
    var b: [256]u8 = undefined;
    const t = readFile(path, &b) orelse return false; // gone
    return std.mem.indexOf(u8, t, "populated 1") != null;
}

fn readFile(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const r = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(r) != .SUCCESS) return null;
    const fd: i32 = @intCast(r);
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}
