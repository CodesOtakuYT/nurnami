//! Runs: what `nurnami-run` writes and everyone reads.
//!
//! A run is a command supervised by nurnami-run; its log is one line per output
//! line, stamped with seconds since the start, with the supervisor's own lines
//! ("== run: …", "== stall: …", "== end: …") among them. The log is written as it
//! happens — nothing is held back until the end — and `Run.update` reads what was
//! appended since last time, so a viewer follows a run live.
//!
//! `Run` publishes one status (state, elapsed, test progress, failures, stalls,
//! the exit code) computed here, once, from the lines; the runner's summary and
//! the dashboard only read it.
const std = @import("std");
const sysmon = @import("sysmon");
const linux = std.os.linux;

/// The runs directory: $XDG_STATE_HOME/nurnami/runs (or ~/.local/state/…).
pub fn dir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("XDG_STATE_HOME")) |s| return std.fs.path.join(gpa, &.{ s, "nurnami", "runs" });
    return std.fs.path.join(gpa, &.{ env.get("HOME") orelse return error.NoHome, ".local", "state", "nurnami", "runs" });
}

pub const Kind = enum {
    output,
    /// The supervisor: started, stalled, killed, ended.
    supervisor,
    /// A test passed ("N/M name...OK").
    ok,
    /// Something failed: a test, a panic, a compiler error, a leak.
    failure,
    /// What a failure says about itself ("expected 0, found 2").
    detail,
    /// A stack frame (a source location) — after a failure or a stall.
    frame,
    /// A diagnostic about held virtual time or a waiting player.
    held,
};

/// lost: its supervisor is gone without an end (killed, crashed).
pub const State = enum { queued, running, passed, failed, stalled, timed_out, lost };

/// What a run reserved (nurnami-run --needs): GPU memory and memory in MB,
/// CPU in cores. Runs start only while the reservations fit the machine.
pub const Needs = struct {
    gpu_mb: f64 = 0,
    cpu: f64 = 0,
    mem_mb: f64 = 0,

    /// "gpu=1500,cpu=2,mem=2000" (any subset).
    pub fn parse(text: []const u8) !Needs {
        var n: Needs = .{};
        var it = std.mem.tokenizeAny(u8, text, ", ");
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return error.BadNeeds;
            const v = try std.fmt.parseFloat(f64, kv[eq + 1 ..]);
            const k = kv[0..eq];
            if (std.mem.eql(u8, k, "gpu")) n.gpu_mb = v else if (std.mem.eql(u8, k, "cpu")) n.cpu = v else if (std.mem.eql(u8, k, "mem")) n.mem_mb = v else return error.BadNeeds;
        }
        return n;
    }

    pub fn add(a: Needs, b: Needs) Needs {
        return .{ .gpu_mb = a.gpu_mb + b.gpu_mb, .cpu = a.cpu + b.cpu, .mem_mb = a.mem_mb + b.mem_mb };
    }

    pub fn max(a: Needs, b: Needs) Needs {
        return .{ .gpu_mb = @max(a.gpu_mb, b.gpu_mb), .cpu = @max(a.cpu, b.cpu), .mem_mb = @max(a.mem_mb, b.mem_mb) };
    }

    pub fn any(n: Needs) bool {
        return n.gpu_mb > 0 or n.cpu > 0 or n.mem_mb > 0;
    }
};

pub const Line = struct {
    /// Seconds since the run started.
    t: f32,
    /// The pipeline stage that printed it (null: a single command, or the
    /// supervisor).
    stage: ?u8 = null,
    text: []const u8,
    kind: Kind,
};

pub const Run = struct {
    gpa: std.mem.Allocator,
    path: []u8,
    /// Owns the lines' text.
    arena: std.heap.ArenaAllocator,
    lines: std.ArrayList(Line) = .empty,
    /// Bytes of the log read so far; a partial last line waits in `partial`.
    read: u64 = 0,
    partial: std.ArrayList(u8) = .empty,
    // ── the status ──
    command: []const u8 = "",
    state: State = .running,
    elapsed: f32 = 0,
    /// Tests seen: "N/M" lines (the latest N and M), and how many failed.
    test_at: u32 = 0,
    test_total: u32 = 0,
    failures: u32 = 0,
    stalls: u32 = 0,
    code: ?u8 = null,
    /// Index of the last failure / supervisor line (to jump to).
    last_failure: ?usize = null,
    /// Its systemd scope's cgroup (limits, exact accounting, cgroup.kill).
    cgroup: ?[]const u8 = null,
    /// What it reserved, and whether it has been let in (else waiting for room).
    needs: Needs = .{},
    /// What it used at most (measured by its supervisor; set at the end).
    peak: ?Needs = null,
    admitted: bool = true,
    /// A pipeline's stage commands (empty: a single command).
    stages: std.ArrayList([]const u8) = .empty,
    /// The nurnami-run process supervising it (from "== supervisor: N").
    supervisor: ?i32 = null,
    /// The command's process (and group), from "== pid: N".
    pid: ?i32 = null,
    /// When the log last grew (monotonic ns, as seen by `update`).
    grew_at: i64 = 0,
    /// The group's resource use, sampled (`sample`), and its recent history.
    monitor: ?sysmon.Monitor = null,
    usage: sysmon.Sample = sysmon.Sample.initFill(0),
    history: sysmon.History = .{},

    pub fn init(gpa: std.mem.Allocator, path: []const u8) !Run {
        return .{ .gpa = gpa, .path = try gpa.dupe(u8, path), .arena = .init(gpa) };
    }

    pub fn deinit(r: *Run) void {
        r.lines.deinit(r.gpa);
        r.stages.deinit(r.gpa);
        r.partial.deinit(r.gpa);
        r.arena.deinit();
        r.gpa.free(r.path);
    }

    /// Read what was appended since the last call; true if anything was. A run
    /// whose supervisor is gone without an end becomes `lost`.
    pub fn update(r: *Run) !bool {
        const any = try r.read_();
        if (r.running()) {
            // Its supervisor (or, in logs without one, its process group).
            const who: ?i32 = if (r.supervisor) |sp| sp else if (r.pid) |pg| -pg else null;
            if (who) |w| if (linux.errno(linux.kill(w, @enumFromInt(0))) == .SRCH) {
                _ = try r.read_(); // its last words, if it wrote them as it went
                if (r.running()) r.state = .lost;
            };
        }
        return any;
    }

    fn read_(r: *Run) !bool {
        const pz = try r.gpa.dupeSentinel(u8, r.path, 0);
        defer r.gpa.free(pz);
        const fd_r = linux.open(pz, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(fd_r) != .SUCCESS) return false;
        const fd: i32 = @intCast(fd_r);
        defer _ = linux.close(fd);
        var buf: [65536]u8 = undefined;
        var any = false;
        while (true) {
            const n = linux.pread(fd, &buf, buf.len, @intCast(r.read));
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            r.read += n;
            any = true;
            r.grew_at = monotonic();
            for (buf[0..n]) |b| {
                if (b == '\n') {
                    try r.addLine(r.partial.items);
                    r.partial.clearRetainingCapacity();
                } else try r.partial.append(r.gpa, b);
            }
        }
        return any;
    }

    fn addLine(r: *Run, raw: []const u8) !void {
        // "  12.34 text"
        const trimmed = std.mem.trimStart(u8, raw, " ");
        const sp = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
        const t = std.fmt.parseFloat(f32, trimmed[0..sp]) catch 0;
        var body = if (sp < trimmed.len) trimmed[sp + 1 ..] else "";
        // "[k] " — a pipeline stage's line.
        var from: ?u8 = null;
        if (body.len > 3 and body[0] == '[') if (std.mem.indexOf(u8, body, "] ")) |close| {
            if (std.fmt.parseInt(u8, body[1..close], 10)) |k| {
                from = k;
                body = body[close + 2 ..];
            } else |_| {}
        };
        const text = try r.arena.allocator().dupe(u8, body);
        const kind = classify(text);
        try r.lines.append(r.gpa, .{ .t = t, .stage = from, .text = text, .kind = kind });
        r.elapsed = @max(r.elapsed, t);
        r.fold(text, kind, from);
    }

    /// The status follows each line (a pipeline's progress and failures from its
    /// first stage: the later ones see copies of it).
    fn fold(r: *Run, text: []const u8, kind: Kind, from: ?u8) void {
        if (from != null and from.? != 0) return;
        switch (kind) {
            .failure => {
                r.failures += 1;
                r.last_failure = r.lines.items.len - 1;
            },
            .supervisor => {
                if (std.mem.startsWith(u8, text, "== run: ")) r.command = text["== run: ".len..];
                if (std.mem.startsWith(u8, text, "== stage ")) if (std.mem.indexOf(u8, text, ": ")) |c| {
                    const cmd = text[c + 2 ..];
                    r.stages.append(r.gpa, cmd) catch {};
                    if (r.command.len == 0) r.command = cmd;
                };
                if (std.mem.startsWith(u8, text, "== pid: ")) r.pid = std.fmt.parseInt(i32, text["== pid: ".len..], 10) catch null;
                if (std.mem.startsWith(u8, text, "== supervisor: ")) r.supervisor = std.fmt.parseInt(i32, text["== supervisor: ".len..], 10) catch null;
                if (std.mem.startsWith(u8, text, "== needs: ")) {
                    r.needs = Needs.parse(text["== needs: ".len..]) catch .{};
                    r.admitted = false;
                    r.state = .queued;
                }
                if (std.mem.startsWith(u8, text, "== cgroup: ")) r.cgroup = text["== cgroup: ".len..];
                if (std.mem.startsWith(u8, text, "== peak: ")) r.peak = Needs.parse(text["== peak: ".len..]) catch null;
                if (std.mem.startsWith(u8, text, "== admitted")) {
                    r.admitted = true;
                    r.state = .running;
                }
                if (std.mem.startsWith(u8, text, "== stall") or std.mem.startsWith(u8, text, "== timeout")) {
                    r.stalls += 1;
                    r.last_failure = r.lines.items.len - 1;
                }
                if (std.mem.startsWith(u8, text, "== end: ")) {
                    r.code = codeOf(text);
                    r.state = if (std.mem.indexOf(u8, text, "timed out") != null) .timed_out else if (std.mem.indexOf(u8, text, "stalled") != null) .stalled else if (r.code == 0) .passed else .failed;
                }
            },
            else => {},
        }
        if (progress(text)) |p| {
            r.test_at = p[0];
            r.test_total = p[1];
        }
    }

    /// Not ended yet (running, or queued for room).
    pub fn running(r: *const Run) bool {
        return r.state == .running or r.state == .queued;
    }

    /// Seconds since the log last grew (while running: how long it's been quiet).
    pub fn quiet(r: *const Run) f32 {
        if (r.grew_at == 0) return 0;
        return @as(f32, @floatFromInt(monotonic() - r.grew_at)) / 1e9;
    }

    /// The last line that isn't the supervisor's: where the run is.
    pub fn stage(r: *const Run) []const u8 {
        var i = r.lines.items.len;
        while (i > 0) {
            i -= 1;
            const l = r.lines.items[i];
            if (l.kind != .supervisor and l.kind != .frame) return l.text;
        }
        return "";
    }

    /// Sample the process group's use now (while running).
    pub fn sample(r: *Run) void {
        const pid = r.pid orelse return;
        if (!r.running()) return;
        if (r.monitor == null) r.monitor = sysmon.Monitor.init();
        r.usage = r.monitor.?.sample(pid);
        r.history.push(r.usage);
    }
};

fn monotonic() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn codeOf(end: []const u8) ?u8 {
    const at = std.mem.indexOf(u8, end, "code ") orelse return null;
    var j = at + 5;
    while (j < end.len and std.ascii.isDigit(end[j])) j += 1;
    return std.fmt.parseInt(u8, end[at + 5 .. j], 10) catch null;
}

/// "N/M " at the start of a test runner's line.
fn progress(text: []const u8) ?[2]u32 {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return null;
    const space = std.mem.indexOfScalar(u8, text, ' ') orelse return null;
    if (slash == 0 or space < slash + 2) return null;
    const n = std.fmt.parseInt(u32, text[0..slash], 10) catch return null;
    const m = std.fmt.parseInt(u32, text[slash + 1 .. space], 10) catch return null;
    return .{ n, m };
}

pub fn classify(text: []const u8) Kind {
    if (std.mem.startsWith(u8, text, "== ")) return .supervisor;
    // What the test runner, the compiler or the runtime call a failure — not any
    // line with "error" in it (tests print expected errors).
    // (zig build's "failed command:" heads any step's stderr, passing ones too.)
    const fails = [_][]const u8{ "FAIL (", "panic:", "Segmentation fault", "leaked" };
    for (fails) |f| if (std.mem.indexOf(u8, text, f) != null) return .failure;
    if (compileError(text)) return .failure;
    if (std.mem.startsWith(u8, text, "error(") or std.mem.indexOf(u8, text, "] error(") != null) return .failure;
    if (totals(text)) |t| return if (t.failed > 0) .failure else .ok;
    if (std.mem.indexOf(u8, text, "expected ") != null and std.mem.indexOf(u8, text, ", found ") != null) return .detail;
    if (std.mem.indexOf(u8, text, "virtual time held") != null or std.mem.indexOf(u8, text, "held: ") != null) return .held;
    if (std.mem.endsWith(u8, text, "...OK") or std.mem.indexOf(u8, text, "tests passed") != null) return .ok;
    if (std.mem.indexOf(u8, text, ".zig:") != null and std.mem.indexOf(u8, text, ": 0x") != null) return .frame;
    return .output;
}

/// "path.zig:12:5: error: …" (a compiler diagnostic).
fn compileError(text: []const u8) bool {
    const at = std.mem.indexOf(u8, text, ": error: ") orelse return false;
    const loc = text[0..at];
    const zig = std.mem.indexOf(u8, loc, ".zig:") orelse return false;
    for (loc[zig + 5 ..]) |c| if (!std.ascii.isDigit(c) and c != ':') return false;
    return true;
}

/// "17 passed; 0 skipped; 1 failed." (the test runner's totals).
fn totals(text: []const u8) ?struct { failed: u32 } {
    const p = std.mem.indexOf(u8, text, " passed; ") orelse return null;
    _ = p;
    const f = std.mem.indexOf(u8, text, " failed") orelse return null;
    var b = f;
    while (b > 0 and std.ascii.isDigit(text[b - 1])) b -= 1;
    return .{ .failed = std.fmt.parseInt(u32, text[b..f], 10) catch return null };
}

/// The runs in `path`, newest first (caller frees each and the list).
pub fn list(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![][]u8 {
    var d = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    const Entry = struct { name: []u8, mtime: i96 };
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(gpa);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".log")) continue;
        const st = d.statFile(io, e.name, .{}) catch continue;
        try entries.append(gpa, .{ .name = try std.fs.path.join(gpa, &.{ path, e.name }), .mtime = st.mtime.nanoseconds });
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn f(_: void, a: Entry, b: Entry) bool {
            return a.mtime > b.mtime;
        }
    }.f);
    const out = try gpa.alloc([]u8, entries.items.len);
    for (out, entries.items) |*o, e| o.* = e.name;
    return out;
}

test "a run's status follows its lines, read as they're appended" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buf);
    const path = try std.fs.path.join(gpa, &.{ buf[0..n], "t.log" });
    defer gpa.free(path);
    var r = try Run.init(gpa, path);
    defer r.deinit();
    try std.testing.expect(!try r.update()); // not there yet
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "t.log", .data = "   0.00 == run: zig\n   0.10 1/3 a...OK\n   0.20 2/3 b...FAIL (TestExpectedEqual)\n   0.30 3/3 c..." });
    try std.testing.expect(try r.update());
    try std.testing.expectEqual(State.running, r.state);
    try std.testing.expectEqual(@as(u32, 2), r.test_at);
    try std.testing.expectEqual(@as(u32, 1), r.failures);
    try std.testing.expectEqualStrings("zig", r.command);
    // The rest arrives: the partial line completes, the run ends.
    const f = try tmp.dir.openFile(std.testing.io, "t.log", .{ .mode = .write_only });
    defer f.close(std.testing.io);
    var w = f.writer(std.testing.io, &.{});
    try w.seekTo(r.read);
    try w.interface.writeAll("OK\n   0.40 == end: exited, code 1, 0.4 s, 0 stall(s)\n");
    try std.testing.expect(try r.update());
    try std.testing.expectEqual(@as(u32, 3), r.test_at);
    try std.testing.expectEqual(State.failed, r.state);
    try std.testing.expectEqual(@as(?u8, 1), r.code);
    try std.testing.expectEqual(Kind.ok, r.lines.items[3].kind);
    try std.testing.expectEqual(Kind.supervisor, r.lines.items[4].kind);
}

test "needs: parsed, added" {
    const n = try Needs.parse("gpu=1500,cpu=2");
    try std.testing.expectEqual(@as(f64, 1500), n.gpu_mb);
    try std.testing.expectEqual(@as(f64, 2), n.cpu);
    try std.testing.expectEqual(@as(f64, 0), n.mem_mb);
    try std.testing.expectEqual(@as(f64, 3000), n.add(n).gpu_mb);
    try std.testing.expectError(error.BadNeeds, Needs.parse("disk=3"));
}

test "failures are what the runner and compiler call failures" {
    try std.testing.expectEqual(Kind.output, classify("16/21 cli.test.subcommands...error: unknown command 'nope'"));
    try std.testing.expectEqual(Kind.output, classify("error: unexpected argument 'c'"));
    try std.testing.expectEqual(Kind.failure, classify("FAIL (TestExpectedEqual)"));
    try std.testing.expectEqual(Kind.failure, classify("lib/x/root.zig:12:5: error: expected type 'u8'"));
    try std.testing.expectEqual(Kind.failure, classify("17 passed; 0 skipped; 1 failed."));
    try std.testing.expectEqual(Kind.ok, classify("17 passed; 0 skipped; 0 failed."));
    try std.testing.expectEqual(Kind.detail, classify("5/18 a...expected 0, found 2000000000"));
    try std.testing.expectEqual(Kind.failure, classify("thread 1 panic: index out of bounds"));
}

// ── the build cache ──

/// Zig's build cache keeps every build it ever made (each a full debug binary):
/// left alone it fills the disk. Before work starts, the oldest entries of
/// `<cache>/o` are deleted until it's under `limit` (to ¾ of it, so this isn't
/// every run); entries touched in the last hour are kept (a build may be using
/// them). The limit: `NURNAMI_CACHE_LIMIT_GB` (default 20; 0 turns this off).
pub const CacheTrim = struct { before: u64, after: u64, removed: usize };

pub fn cacheLimit(env: *const std.process.Environ.Map) u64 {
    const gb = if (env.get("NURNAMI_CACHE_LIMIT_GB")) |v| std.fmt.parseInt(u64, v, 10) catch 20 else 20;
    return gb << 30;
}

/// Trim `cache` (a `.zig-cache` directory) to `limit` bytes; null when it was
/// already under (or absent, or the limit is 0).
pub fn trimCache(gpa: std.mem.Allocator, io: std.Io, cache: []const u8, limit: u64) !?CacheTrim {
    if (limit == 0) return null;
    const o_path = try std.fs.path.join(gpa, &.{ cache, "o" });
    defer gpa.free(o_path);
    var o = std.Io.Dir.cwd().openDir(io, o_path, .{ .iterate = true }) catch return null;
    defer o.close(io);
    const Entry = struct { name: []u8, mtime: i96, size: u64 };
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| gpa.free(e.name);
        entries.deinit(gpa);
    }
    var total: u64 = 0;
    var it = o.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory) continue;
        var sub = o.openDir(io, e.name, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var size: u64 = 0;
        var newest: i96 = 0;
        var walker = try sub.walk(gpa);
        defer walker.deinit(io);
        while (try walker.next(io)) |f| {
            if (f.kind != .file) continue;
            const st = sub.statFile(io, f.path, .{}) catch continue;
            size += st.size;
            newest = @max(newest, st.mtime.nanoseconds);
        }
        total += size;
        try entries.append(gpa, .{ .name = try gpa.dupe(u8, e.name), .mtime = newest, .size = size });
    }
    if (total <= limit) return null;
    std.mem.sort(Entry, entries.items, {}, struct {
        fn f(_: void, a: Entry, b: Entry) bool {
            return a.mtime < b.mtime;
        }
    }.f);
    const target = limit / 4 * 3;
    const recent = @as(i96, now_wall()) - std.time.ns_per_hour;
    var left = total;
    var removed: usize = 0;
    for (entries.items) |e| {
        if (left <= target) break;
        if (e.mtime > recent) break; // the rest are newer still
        o.deleteTree(io, e.name) catch continue;
        left -= e.size;
        removed += 1;
    }
    return .{ .before = total, .after = left, .removed = removed };
}

fn now_wall() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

test "cache limit from the environment" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(u64, 20 << 30), cacheLimit(&env));
    try env.put("NURNAMI_CACHE_LIMIT_GB", "0");
    try std.testing.expectEqual(@as(u64, 0), cacheLimit(&env));
}
