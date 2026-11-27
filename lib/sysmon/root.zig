//! sysmon: what a cgroup's processes use — CPU, memory, threads, open files,
//! disk traffic, and the GPU (utilization, memory, video encode / decode).
//!
//! One `Monitor` per watched cgroup (a run's systemd scope: every process the
//! run started, even ones that left its process group); `sample(cgroup)`
//! measures it now and publishes one `Sample` (a value per `Metric`, rates
//! computed against the previous sample); `History` keeps the recent ones.
//! Sources:
//!
//!   * the cgroup's own accounting — memory.current (each page once, not RSS
//!     summed over processes), cpu.stat usage_usec, cgroup.procs (its members);
//!   * /proc/<pid>/stat, /fd, /io of the members — threads, open files, bytes
//!     read / written from storage;
//!   * NVML (libnvidia-ml, loaded at runtime when present) — per-process GPU
//!     utilization (SM, memory controller, encoder, decoder) and GPU memory,
//!     matched against the members. Without it the GPU metrics read 0 and
//!     `gpu_available` is false.
//!
//! Metrics are data: consumers iterate `Metric` and format by `unit`.
const std = @import("std");
const sys = @import("sys");
const linux = std.os.linux;

pub const Metric = enum {
    cpu,
    memory,
    threads,
    processes,
    open_files,
    disk_read,
    disk_write,
    gpu,
    gpu_memory,
    gpu_encode,
    gpu_decode,

    pub fn unit(m: Metric) Unit {
        return switch (m) {
            .cpu, .gpu, .gpu_encode, .gpu_decode => .percent,
            .memory, .gpu_memory => .bytes,
            .threads, .processes, .open_files => .count,
            .disk_read, .disk_write => .bytes_per_s,
        };
    }

    pub fn label(m: Metric) []const u8 {
        return switch (m) {
            .cpu => "CPU",
            .memory => "Memory",
            .threads => "Threads",
            .processes => "Processes",
            .open_files => "Open files",
            .disk_read => "Disk read",
            .disk_write => "Disk write",
            .gpu => "GPU",
            .gpu_memory => "GPU memory",
            .gpu_encode => "Video encode",
            .gpu_decode => "Video decode",
        };
    }
};

pub const Unit = enum {
    /// Of one core (CPU: 400 = four busy) or of the device (GPU).
    percent,
    bytes,
    count,
    bytes_per_s,

    /// "12%", "340 MB", "7", "2.1 MB/s".
    pub fn format(u: Unit, v: f64, buf: []u8) []const u8 {
        return switch (u) {
            .percent => std.fmt.bufPrint(buf, "{d:.0}%", .{v}),
            .count => std.fmt.bufPrint(buf, "{d:.0}", .{v}),
            .bytes => fmtBytes(buf, v, ""),
            .bytes_per_s => fmtBytes(buf, v, "/s"),
        } catch "";
    }

    fn fmtBytes(buf: []u8, v: f64, suffix: []const u8) ![]const u8 {
        if (v >= 1e9) return std.fmt.bufPrint(buf, "{d:.1} GB{s}", .{ v / 1e9, suffix });
        if (v >= 1e6) return std.fmt.bufPrint(buf, "{d:.0} MB{s}", .{ v / 1e6, suffix });
        if (v >= 1e3) return std.fmt.bufPrint(buf, "{d:.0} kB{s}", .{ v / 1e3, suffix });
        return std.fmt.bufPrint(buf, "{d:.0} B{s}", .{ v, suffix });
    }
};

pub const Sample = std.EnumArray(Metric, f64);

pub const History = struct {
    pub const len = 240;
    ring: [len]Sample = undefined,
    n: usize = 0,

    pub fn push(h: *History, s: Sample) void {
        h.ring[h.n % len] = s;
        h.n += 1;
    }

    pub fn count(h: *const History) usize {
        return @min(h.n, len);
    }

    /// `m` in sample `i` of the last `count()` (0 = oldest).
    pub fn at(h: *const History, m: Metric, i: usize) f64 {
        return h.ring[(h.n - h.count() + i) % len].get(m);
    }

    pub fn max(h: *const History, m: Metric) f64 {
        var top: f64 = 0;
        for (0..h.count()) |i| top = @max(top, h.at(m, i));
        return top;
    }
};

/// What this machine has (what runs can reserve): cores, memory, GPU memory.
pub const Capacity = struct { cpus: f64, mem: f64, gpu_mem: f64 };

/// GPU memory free on the devices now (NVML; 0 without it).
pub fn gpuFree() f64 {
    var free: f64 = 0;
    if (Nvml.get()) |nv| for (nv.devices[0..nv.count]) |d| {
        var m: NvmlMemory = undefined;
        if (nv.memory(d, &m) == 0) free += @floatFromInt(m.free);
    };
    return free;
}

pub fn capacity() Capacity {
    var c: Capacity = .{ .cpus = @floatFromInt(std.Thread.getCpuCount() catch 1), .mem = 0, .gpu_mem = 0 };
    var b: [4096]u8 = undefined;
    if (readFile("/proc/meminfo", &b)) |t| c.mem = @floatFromInt(field(t, "MemTotal:") * 1024);
    if (Nvml.get()) |nv| for (nv.devices[0..nv.count]) |d| {
        var m: NvmlMemory = undefined;
        if (nv.memory(d, &m) == 0) c.gpu_mem += @floatFromInt(m.total);
    };
    return c;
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

pub const Monitor = struct {
    prev: ?struct { at: i64, cpu_us: u64, read: u64, written: u64 } = null,
    gpu: ?*Nvml = null,
    gpu_available: bool = false,
    /// NVML's utilization samples since this time (µs) are new.
    gpu_seen_us: u64 = 0,

    pub fn init() Monitor {
        const g = Nvml.get();
        return .{ .gpu = g, .gpu_available = g != null };
    }

    /// Every process of `cgroup` (its /sys/fs/cgroup directory), now.
    pub fn sample(m: *Monitor, cgroup: []const u8) Sample {
        var s = Sample.initFill(0);
        var pids: [max_procs]i32 = undefined;
        const g = members(cgroup, &pids);
        s.set(.memory, @floatFromInt(cgroupValue(cgroup, "memory.current", "") orelse 0));
        s.set(.threads, @floatFromInt(g.threads));
        s.set(.processes, @floatFromInt(g.n));
        s.set(.open_files, @floatFromInt(g.fds));
        const cpu_us = cgroupValue(cgroup, "cpu.stat", "usage_usec ") orelse 0;
        const now = sys.time.realNs();
        if (m.prev) |p| {
            const dt = @as(f64, @floatFromInt(now - p.at)) / 1e9;
            if (dt > 0) {
                s.set(.cpu, @as(f64, @floatFromInt(cpu_us -| p.cpu_us)) / 1e6 / dt * 100);
                s.set(.disk_read, @as(f64, @floatFromInt(g.read -| p.read)) / dt);
                s.set(.disk_write, @as(f64, @floatFromInt(g.written -| p.written)) / dt);
            }
        }
        m.prev = .{ .at = now, .cpu_us = cpu_us, .read = g.read, .written = g.written };
        if (m.gpu) |nv| nv.sample(pids[0..@min(g.n, pids.len)], &s, &m.gpu_seen_us);
        return s;
    }
};

/// The most memory the cgroup used at once (memory.peak), bytes.
pub fn memoryPeak(cgroup: []const u8) ?u64 {
    return cgroupValue(cgroup, "memory.peak", "");
}

/// Processes of a cgroup looked at, at most (more are counted, not inspected).
pub const max_procs = 1024;

/// A number in a cgroup file: the file's first number (`key` ""), or the one
/// after `key` ("usage_usec ").
fn cgroupValue(cgroup: []const u8, file: []const u8, key: []const u8) ?u64 {
    var pb: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ cgroup, file }, 0) catch return null;
    var b: [2048]u8 = undefined;
    const t = readFile(path, &b) orelse return null;
    const at = if (key.len == 0) 0 else (std.mem.indexOf(u8, t, key) orelse return null) + key.len;
    var end = at;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    return std.fmt.parseInt(u64, t[at..end], 10) catch null;
}

// ── /proc ──

const Group = struct { n: usize = 0, threads: u32 = 0, fds: u32 = 0, read: u64 = 0, written: u64 = 0 };

/// The cgroup's members (cgroup.procs) and what /proc says of each.
fn members(cgroup: []const u8, pids: []i32) Group {
    var g: Group = .{};
    var pb: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "{s}/cgroup.procs", .{cgroup}, 0) catch return g;
    const r = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(r) != .SUCCESS) return g;
    const fd: i32 = @intCast(r);
    defer _ = linux.close(fd);
    var buf: [4096]u8 = undefined;
    var carry: usize = 0;
    while (true) {
        const n = linux.read(fd, buf[carry..].ptr, buf.len - carry);
        if (linux.errno(n) != .SUCCESS) break;
        const have = carry + n;
        var start: usize = 0;
        for (buf[0..have], 0..) |ch, i| if (ch == '\n') {
            if (std.fmt.parseInt(i32, buf[start..i], 10)) |pid| member(&g, pid, pids) else |_| {}
            start = i + 1;
        };
        if (n == 0) break;
        carry = have - start;
        std.mem.copyForwards(u8, buf[0..carry], buf[start..have]);
    }
    return g;
}

fn member(g: *Group, pid: i32, pids: []i32) void {
    if (g.n < pids.len) pids[g.n] = pid;
    g.n += 1;
    var sb: [1024]u8 = undefined;
    if (statFields(readProc(pid, "stat", &sb) orelse "")) |st| g.threads += st.threads;
    g.fds += countFds(pid);
    var ib: [1024]u8 = undefined;
    if (readProc(pid, "io", &ib)) |io| {
        g.read += field(io, "read_bytes: ");
        g.written += field(io, "write_bytes: ");
    }
}

fn readProc(pid: i32, what: []const u8, buf: []u8) ?[]const u8 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/{s}", .{ pid, what }, 0) catch return null;
    const r = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(r) != .SUCCESS) return null;
    const fd: i32 = @intCast(r);
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}

fn field(text: []const u8, key: []const u8) u64 {
    const at = std.mem.indexOf(u8, text, key) orelse return 0;
    const rest = std.mem.trimStart(u8, text[at + key.len ..], " ");
    var end: usize = 0; // the number ("32768 kB": the digits)
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    return std.fmt.parseInt(u64, rest[0..end], 10) catch 0;
}

fn countFds(pid: i32) u32 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/fd", .{pid}, 0) catch return 0;
    const r = linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(r) != .SUCCESS) return 0;
    const fd: i32 = @intCast(r);
    defer _ = linux.close(fd);
    var buf: [8192]u8 align(8) = undefined;
    var count: u32 = 0;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            off += d.reclen;
            if (@as([*]const u8, @ptrCast(&d.name))[0] != '.') count += 1;
        }
    }
    return count;
}

/// /proc/<pid>/stat after the command name: field 5 pgrp, 14/15 utime/stime,
/// 20 threads, 24 rss (pages).
fn statFields(s: []const u8) ?struct { pgrp: i32, ticks: u64, threads: u32, rss_pages: u64 } {
    const close = std.mem.lastIndexOfScalar(u8, s, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, s[close + 1 ..], ' ');
    var f: [25]u64 = @splat(0);
    var i: usize = 3; // the first field after ')' is field 3 (state)
    while (it.next()) |tok| : (i += 1) {
        if (i >= f.len) break;
        f[i] = std.fmt.parseInt(u64, tok, 10) catch 0;
    }
    return .{ .pgrp = @intCast(f[5]), .ticks = f[14] + f[15], .threads = @intCast(f[20]), .rss_pages = f[24] };
}

// ── NVML (NVIDIA's management library), loaded when present ──

const NvmlMemory = extern struct { total: u64, free: u64, used: u64 };

const Nvml = struct {
    lib: std.DynLib,
    devices: [8]?*anyopaque = @splat(null),
    count: u32 = 0,
    utilization: *const fn (?*anyopaque, ?[*]ProcSample, *u32, u64) callconv(.c) c_int,
    memory: *const fn (?*anyopaque, *NvmlMemory) callconv(.c) c_int,
    graphics: *const fn (?*anyopaque, *u32, ?[*]ProcInfo) callconv(.c) c_int,
    compute: *const fn (?*anyopaque, *u32, ?[*]ProcInfo) callconv(.c) c_int,

    const ProcSample = extern struct { pid: u32, time_us: u64, sm: u32, mem: u32, enc: u32, dec: u32 };
    const ProcInfo = extern struct { pid: u32, used_memory: u64, gpu_instance: u32, compute_instance: u32 };

    var instance: ?Nvml = null;
    var tried = false;

    /// The process-wide NVML (null: not installed, or no GPU).
    fn get() ?*Nvml {
        if (!tried) {
            tried = true;
            instance = load() catch null;
        }
        return if (instance) |*n| n else null;
    }

    fn load() !Nvml {
        var lib = try std.DynLib.open("libnvidia-ml.so.1");
        errdefer lib.close();
        const init = lib.lookup(*const fn () callconv(.c) c_int, "nvmlInit_v2") orelse return error.Nvml;
        if (init() != 0) return error.Nvml;
        const count_fn = lib.lookup(*const fn (*u32) callconv(.c) c_int, "nvmlDeviceGetCount_v2") orelse return error.Nvml;
        const handle = lib.lookup(*const fn (u32, *?*anyopaque) callconv(.c) c_int, "nvmlDeviceGetHandleByIndex_v2") orelse return error.Nvml;
        var n: Nvml = .{
            .lib = lib,
            .utilization = lib.lookup(@FieldType(Nvml, "utilization"), "nvmlDeviceGetProcessUtilization") orelse return error.Nvml,
            .memory = lib.lookup(@FieldType(Nvml, "memory"), "nvmlDeviceGetMemoryInfo") orelse return error.Nvml,
            .graphics = lib.lookup(@FieldType(Nvml, "graphics"), "nvmlDeviceGetGraphicsRunningProcesses_v3") orelse return error.Nvml,
            .compute = lib.lookup(@FieldType(Nvml, "compute"), "nvmlDeviceGetComputeRunningProcesses_v3") orelse return error.Nvml,
        };
        var c: u32 = 0;
        if (count_fn(&c) != 0) return error.Nvml;
        n.count = @min(c, n.devices.len);
        for (0..n.count) |i| _ = handle(@intCast(i), &n.devices[i]);
        return n;
    }

    fn mine(pids: []const i32, pid: u32) bool {
        for (pids) |p| if (p == @as(i32, @intCast(pid))) return true;
        return false;
    }

    /// The group's GPU use, summed over devices.
    fn sample(nv: *Nvml, pids: []const i32, s: *Sample, seen_us: *u64) void {
        var newest = seen_us.*;
        for (nv.devices[0..nv.count]) |dev| {
            var samples: [max_procs]ProcSample = undefined;
            var n: u32 = samples.len;
            if (nv.utilization(dev, &samples, &n, seen_us.*) == 0) {
                for (samples[0..n]) |x| if (mine(pids, x.pid)) {
                    s.set(.gpu, s.get(.gpu) + @as(f64, @floatFromInt(x.sm)));
                    s.set(.gpu_encode, s.get(.gpu_encode) + @as(f64, @floatFromInt(x.enc)));
                    s.set(.gpu_decode, s.get(.gpu_decode) + @as(f64, @floatFromInt(x.dec)));
                    newest = @max(newest, x.time_us);
                };
            }
            // Memory: graphics and compute users (a process may be both).
            var infos: [max_procs]ProcInfo = undefined;
            var seen: [max_procs]u32 = undefined;
            var ns: usize = 0;
            for ([_]@TypeOf(nv.graphics){ nv.graphics, nv.compute }) |f| {
                var c: u32 = infos.len;
                if (f(dev, &c, &infos) != 0) continue;
                for (infos[0..c]) |x| if (mine(pids, x.pid)) {
                    const dup = for (seen[0..ns]) |p| {
                        if (p == x.pid) break true;
                    } else false;
                    if (dup or x.used_memory == std.math.maxInt(u64)) continue;
                    if (ns < seen.len) {
                        seen[ns] = x.pid;
                        ns += 1;
                    }
                    s.set(.gpu_memory, s.get(.gpu_memory) + @as(f64, @floatFromInt(x.used_memory)));
                };
            }
        }
        seen_us.* = newest;
    }
};

test "stat fields: group, ticks, threads, memory" {
    const s = "1234 (my (odd) prog) S 1 1234 1234 0 -1 4194560 100 0 0 0 250 50 0 0 20 0 7 0 1000 100000 300 18446744073709551615";
    const f = statFields(s).?;
    try std.testing.expectEqual(@as(i32, 1234), f.pgrp);
    try std.testing.expectEqual(@as(u64, 300), f.ticks);
    try std.testing.expectEqual(@as(u32, 7), f.threads);
    try std.testing.expectEqual(@as(u64, 300), f.rss_pages);
}

/// /sys/fs/cgroup/… of `pid` (caller frees).
pub fn cgroupOf(gpa: std.mem.Allocator, pid: i32) ?[]u8 {
    var b: [1024]u8 = undefined;
    const t = readProc(pid, "cgroup", &b) orelse return null;
    const at = std.mem.indexOf(u8, t, "0::") orelse return null;
    const rel = std.mem.trimEnd(u8, t[at + 3 ..], "\n");
    return std.fmt.allocPrint(gpa, "/sys/fs/cgroup{s}", .{rel}) catch null;
}

test "a cgroup's sample: this process's" {
    const gpa = std.testing.allocator;
    const cg = cgroupOf(gpa, linux.getpid()).?;
    defer gpa.free(cg);
    var m = Monitor.init();
    _ = m.sample(cg);
    const s = m.sample(cg);
    try std.testing.expect(s.get(.processes) >= 1);
    try std.testing.expect(s.get(.memory) > 0);
    try std.testing.expect(s.get(.open_files) >= 1);
    try std.testing.expect(memoryPeak(cg).? >= @as(u64, @intFromFloat(s.get(.memory))) / 2);
}

test "units format" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("340 MB", Unit.bytes.format(340e6, &b));
    try std.testing.expectEqualStrings("2.1 GB/s", Unit.bytes_per_s.format(2.1e9, &b));
    try std.testing.expectEqualStrings("12%", Unit.percent.format(12.2, &b));
}
