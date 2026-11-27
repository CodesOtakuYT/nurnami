//! Zig's build cache, kept under a limit.
//!
//! Zig keeps every build it ever made (each a full debug binary): left alone the
//! cache fills the disk. It can't be trimmed piece by piece: an artifact in `o/`
//! is written once and never touched again on a cache hit (hits are recorded in
//! the `h/` manifests), so the most reused artifacts look the oldest, and a
//! manifest left pointing at a deleted artifact breaks every later build. So the
//! policy is whole: when the cache is over its limit and no build is using it,
//! it is renamed aside (atomically: a build starting now gets a fresh cache) and
//! deleted. The next build starts from scratch.
//!
//! The limit: `NURNAMI_CACHE_LIMIT_GB` (default 20; 0 turns this off). Sizes are
//! what the disk holds (allocated blocks, as `du` shows), not apparent sizes.
const std = @import("std");
const linux = std.os.linux;

pub const default_limit_gb = 20;

/// The limit in bytes (0: off). A value that isn't a whole number of GiB is an
/// error, not a silent default.
pub fn limit(env: *const std.process.Environ.Map) error{BadCacheLimit}!u64 {
    const v = env.get("NURNAMI_CACHE_LIMIT_GB") orelse return default_limit_gb << 30;
    const gb = std.fmt.parseInt(u32, std.mem.trim(u8, v, " "), 10) catch return error.BadCacheLimit;
    return @as(u64, gb) << 30;
}

/// Where a build in `cwd` keeps its cache: `ZIG_LOCAL_CACHE_DIR`, else
/// `<project>/.zig-cache` where <project> is the nearest directory up from
/// `cwd` holding a build.zig (null: not in a Zig project). `cache_dir_arg`: a
/// `--cache-dir` the command passes (it wins).
pub fn locate(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, cwd: []const u8, cache_dir_arg: ?[]const u8) !?[]u8 {
    if (cache_dir_arg) |d| return try std.fs.path.resolve(gpa, &.{ cwd, d });
    if (env.get("ZIG_LOCAL_CACHE_DIR")) |d| return try std.fs.path.resolve(gpa, &.{ cwd, d });
    var dir: []const u8 = cwd;
    while (true) {
        const build = try std.fs.path.joinZ(gpa, &.{ dir, "build.zig" });
        defer gpa.free(build);
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, build, 0, .{ .TYPE = true }, &st)) == .SUCCESS)
            return try std.fs.path.join(gpa, &.{ dir, ".zig-cache" });
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

/// The `--cache-dir` value in a command line, if any.
pub fn cacheDirArg(argv: []const []const u8) ?[]const u8 {
    for (argv, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--cache-dir") and i + 1 < argv.len) return argv[i + 1];
        if (std.mem.startsWith(u8, a, "--cache-dir=")) return a["--cache-dir=".len..];
    }
    return null;
}

pub const Outcome = union(enum) {
    /// Off (limit 0), or no cache there.
    none,
    under: u64,
    /// Over, but a build is using it (that process): left for next time.
    busy: struct { size: u64, pid: i32 },
    /// Over: renamed aside and deleted.
    cleared: u64,
    /// Over, and renaming it aside or deleting it failed.
    clear_failed: struct { size: u64, err: anyerror },
};

/// Keep `cache` under `limit_bytes` (see the file's header).
pub fn keepUnder(gpa: std.mem.Allocator, io: std.Io, cache: []const u8, limit_bytes: u64) !Outcome {
    if (limit_bytes == 0) return .none;
    const cz = try gpa.dupeSentinel(u8, cache, 0);
    defer gpa.free(cz);
    const size = du(cz) orelse return .none;
    if (size <= limit_bytes) return .{ .under = size };
    const project = std.fs.path.dirname(cache) orelse cache;
    if (userOf(project, cache)) |pid| return .{ .busy = .{ .size = size, .pid = pid } };
    const aside = try std.fmt.allocPrintSentinel(gpa, "{s}.old-{d}", .{ cache, linux.getpid() }, 0);
    defer gpa.free(aside);
    const rr = linux.renameat2(linux.AT.FDCWD, cz, linux.AT.FDCWD, aside, .{ .NOREPLACE = true });
    if (linux.errno(rr) != .SUCCESS) return .{ .clear_failed = .{ .size = size, .err = error.Rename } };
    std.Io.Dir.cwd().deleteTree(io, aside) catch |e| return .{ .clear_failed = .{ .size = size, .err = e } };
    return .{ .cleared = size };
}

/// One line about it for the user (null: nothing worth saying).
pub fn describe(buf: []u8, cache: []const u8, limit_bytes: u64, o: Outcome) ?[]const u8 {
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    return switch (o) {
        .none, .under => null,
        .busy => |x| std.fmt.bufPrint(buf, "build cache {s}: {s}, over its {s} limit; a build is using it (pid {d}), left for now", .{ cache, fmtSize(&a, x.size), fmtSize(&b, limit_bytes), x.pid }) catch null,
        .cleared => |s| std.fmt.bufPrint(buf, "build cache {s}: {s}, over its {s} limit; cleared (this build starts from scratch)", .{ cache, fmtSize(&a, s), fmtSize(&b, limit_bytes) }) catch null,
        .clear_failed => |x| std.fmt.bufPrint(buf, "build cache {s}: {s}, over its {s} limit; clearing it failed ({t})", .{ cache, fmtSize(&a, x.size), fmtSize(&b, limit_bytes), x.err }) catch null,
    };
}

/// "812 MiB", "21.4 GiB".
pub fn fmtSize(buf: []u8, bytes: u64) []const u8 {
    const f: f64 = @floatFromInt(bytes);
    if (bytes >= 1 << 30) return std.fmt.bufPrint(buf, "{d:.1} GiB", .{f / (1 << 30)}) catch "";
    return std.fmt.bufPrint(buf, "{d:.0} MiB", .{f / (1 << 20)}) catch "";
}

/// Bytes allocated on disk under `path` (null: not there). Entries that vanish
/// while it walks (a build renaming its temporaries) are skipped, not fatal.
pub fn du(path: [*:0]const u8) ?u64 {
    const r = linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(r) != .SUCCESS) return null;
    return duFd(@intCast(r));
}

fn duFd(fd: i32) u64 {
    defer _ = linux.close(fd);
    var total: u64 = 0;
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            off += d.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&d.name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(fd, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .BLOCKS = true }, &st)) != .SUCCESS) continue;
            total += st.blocks * 512;
            if (st.mode & linux.S.IFMT == linux.S.IFDIR) {
                const sr = linux.openat(fd, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
                if (linux.errno(sr) == .SUCCESS) total += duFd(@intCast(sr));
            }
        }
    }
    return total;
}

/// A process using the cache: a `zig` whose working directory is in `project`,
/// or a program built into the cache (the build runner, a test binary).
fn userOf(project: []const u8, cache: []const u8) ?i32 {
    const pfd_r = linux.open("/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(pfd_r) != .SUCCESS) return null;
    const pfd: i32 = @intCast(pfd_r);
    defer _ = linux.close(pfd);
    const me = linux.getpid();
    var buf: [16384]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(pfd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const de: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            off += de.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&de.name)), 0);
            const pid = std.fmt.parseInt(i32, name, 10) catch continue;
            if (pid == me) continue;
            var lb: [64]u8 = undefined;
            var eb: [4096]u8 = undefined;
            const exe = readLink(std.fmt.bufPrintSentinel(&lb, "/proc/{d}/exe", .{pid}, 0) catch continue, &eb) orelse continue;
            if (under(exe, cache)) return pid;
            if (!std.mem.eql(u8, std.fs.path.basename(exe), "zig")) continue;
            var cb: [4096]u8 = undefined;
            const cwd = readLink(std.fmt.bufPrintSentinel(&lb, "/proc/{d}/cwd", .{pid}, 0) catch continue, &cb) orelse continue;
            if (under(cwd, project)) return pid;
        }
    }
    return null;
}

fn readLink(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const n = linux.readlink(path, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}

/// `path` is `dir` or inside it.
fn under(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or path[dir.len] == '/';
}

test "limit from the environment: default, off, malformed is an error" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(u64, 20 << 30), try limit(&env));
    try env.put("NURNAMI_CACHE_LIMIT_GB", "0");
    try std.testing.expectEqual(@as(u64, 0), try limit(&env));
    try env.put("NURNAMI_CACHE_LIMIT_GB", "5");
    try std.testing.expectEqual(@as(u64, 5 << 30), try limit(&env));
    try env.put("NURNAMI_CACHE_LIMIT_GB", "20GB");
    try std.testing.expectError(error.BadCacheLimit, limit(&env));
    try env.put("NURNAMI_CACHE_LIMIT_GB", "-1");
    try std.testing.expectError(error.BadCacheLimit, limit(&env));
}

test "sizes in MiB / GiB" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("812 MiB", fmtSize(&b, 812 << 20));
    try std.testing.expectEqualStrings("20.0 GiB", fmtSize(&b, 20 << 30));
}

test "a cache over its limit is cleared whole; under it, left alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [4096]u8 = undefined;
    const root = pb[0..try tmp.dir.realPath(io, &pb)];
    try tmp.dir.createDirPath(io, "proj/.zig-cache/o/abc");
    try tmp.dir.createDirPath(io, "proj/.zig-cache/h");
    const big: [256 << 10]u8 = @splat(1);
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.zig-cache/o/abc/big", .data = &big });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.zig-cache/h/m.txt", .data = "o/abc/big" });
    const cache = try std.fs.path.join(gpa, &.{ root, "proj", ".zig-cache" });
    defer gpa.free(cache);
    const under_ = try keepUnder(gpa, io, cache, 1 << 30);
    try std.testing.expect(under_ == .under and under_.under >= 256 << 10);
    const o = try keepUnder(gpa, io, cache, 64 << 10);
    try std.testing.expect(o == .cleared);
    // Gone, with nothing left aside.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "proj/.zig-cache", .{}));
    var d = try tmp.dir.openDir(io, "proj", .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    try std.testing.expect(try it.next(io) == null);
    try std.testing.expect(try keepUnder(gpa, io, cache, 64 << 10) == .none); // absent
}

test "the cache is found from a subdirectory, or named" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [4096]u8 = undefined;
    const root = pb[0..try tmp.dir.realPath(io, &pb)];
    try tmp.dir.createDirPath(io, "proj/lib/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/build.zig", .data = "" });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const sub = try std.fs.path.join(gpa, &.{ root, "proj", "lib", "x" });
    defer gpa.free(sub);
    const c = (try locate(gpa, &env, sub, null)).?;
    defer gpa.free(c);
    const want = try std.fs.path.join(gpa, &.{ root, "proj", ".zig-cache" });
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, c);
    const named = (try locate(gpa, &env, sub, cacheDirArg(&.{ "zig", "build", "--cache-dir", "/tmp/c" }))).?;
    defer gpa.free(named);
    try std.testing.expectEqualStrings("/tmp/c", named);
}
