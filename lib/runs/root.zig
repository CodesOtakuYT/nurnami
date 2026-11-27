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
    /// Something failed: a test, a panic, an error line, a leak.
    failure,
    /// A stack frame (a source location) — after a failure or a stall.
    frame,
    /// A diagnostic about held virtual time or a waiting player.
    held,
};

pub const State = enum { running, passed, failed, stalled, timed_out };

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
    /// A pipeline's stage commands (empty: a single command).
    stages: std.ArrayList([]const u8) = .empty,
    /// The command's process (and group), from "== pid: N".
    pid: ?i32 = null,
    /// When the log last grew (monotonic ns, as seen by `update`).
    grew_at: i64 = 0,
    /// The group's resource use, sampled (`sample`), and its recent history.
    usage: Usage = .{},
    history: History = .{},
    prev_ticks: ?struct { ticks: u64, at: i64 } = null,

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

    /// Read what was appended since the last call; true if anything was.
    pub fn update(r: *Run) !bool {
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

    pub fn running(r: *const Run) bool {
        return r.state == .running;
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
        const u = sampleGroup(pid);
        const now = monotonic();
        if (r.prev_ticks) |p| {
            const dt = @as(f32, @floatFromInt(now - p.at)) / 1e9;
            if (dt > 0) r.usage.cpu = @as(f32, @floatFromInt(u.ticks -| p.ticks)) / clock_ticks / dt * 100;
        }
        r.prev_ticks = .{ .ticks = u.ticks, .at = now };
        r.usage.rss = u.rss;
        r.usage.threads = u.threads;
        r.usage.procs = u.procs;
        r.history.push(r.usage.cpu, @floatFromInt(u.rss));
    }
};

/// A process group's resource use.
pub const Usage = struct {
    /// CPU, percent of one core (summed over threads: 400 = four cores busy).
    cpu: f32 = 0,
    /// Resident memory, bytes.
    rss: u64 = 0,
    threads: u32 = 0,
    procs: u32 = 0,
};

/// The last samples (oldest first via `ordered`).
pub const History = struct {
    pub const len = 240;
    cpu: [len]f32 = @splat(0),
    rss: [len]f32 = @splat(0),
    n: usize = 0,

    fn push(h: *History, cpu: f32, rss: f32) void {
        h.cpu[h.n % len] = cpu;
        h.rss[h.n % len] = rss;
        h.n += 1;
    }

    /// Sample `i` of the last `count()` (0 = oldest).
    pub fn at(h: *const History, series: enum { cpu, rss }, i: usize) f32 {
        const start = h.n - h.count();
        const k = (start + i) % len;
        return switch (series) {
            .cpu => h.cpu[k],
            .rss => h.rss[k],
        };
    }

    pub fn count(h: *const History) usize {
        return @min(h.n, len);
    }
};

const clock_ticks: f32 = 100; // USER_HZ

fn monotonic() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Every process in group `pgid` (/proc/<pid>/stat): CPU ticks, memory, threads.
fn sampleGroup(pgid: i32) struct { ticks: u64 = 0, rss: u64 = 0, threads: u32 = 0, procs: u32 = 0 } {
    var out: @TypeOf(sampleGroup(0)) = .{};
    const fd_r = linux.open("/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(fd_r) != .SUCCESS) return out;
    const fd: i32 = @intCast(fd_r);
    defer _ = linux.close(fd);
    var buf: [16384]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            off += d.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&d.name)), 0);
            _ = std.fmt.parseInt(u32, name, 10) catch continue;
            var pb: [64]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&pb, "/proc/{s}/stat", .{name}, 0) catch continue;
            const sfd_r = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (linux.errno(sfd_r) != .SUCCESS) continue;
            const sfd: i32 = @intCast(sfd_r);
            var sb: [1024]u8 = undefined;
            const sn = linux.read(sfd, &sb, sb.len);
            _ = linux.close(sfd);
            if (linux.errno(sn) != .SUCCESS) continue;
            const st = statFields(sb[0..sn]) orelse continue;
            if (st.pgrp != pgid) continue;
            out.ticks += st.ticks;
            out.rss += st.rss_pages * 4096;
            out.threads += st.threads;
            out.procs += 1;
        }
    }
    return out;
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

test "stat fields: group, ticks, threads, memory" {
    const s = "1234 (my (odd) prog) S 1 1234 1234 0 -1 4194560 100 0 0 0 250 50 0 0 20 0 7 0 1000 100000 300 18446744073709551615";
    const f = statFields(s).?;
    try std.testing.expectEqual(@as(i32, 1234), f.pgrp);
    try std.testing.expectEqual(@as(u64, 300), f.ticks);
    try std.testing.expectEqual(@as(u32, 7), f.threads);
    try std.testing.expectEqual(@as(u64, 300), f.rss_pages);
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
    const fails = [_][]const u8{ "FAIL", "panic:", "error:", "Segmentation fault", "leaked", "failed command", "expected ", "error(" };
    for (fails) |f| if (std.mem.indexOf(u8, text, f) != null) {
        // Test totals mention "failed" too: "17 passed; 0 skipped; 1 failed."
        return .failure;
    };
    if (std.mem.indexOf(u8, text, "virtual time held") != null or std.mem.indexOf(u8, text, "held: ") != null) return .held;
    if (std.mem.endsWith(u8, text, "...OK") or std.mem.indexOf(u8, text, "tests passed") != null) return .ok;
    if (std.mem.indexOf(u8, text, ".zig:") != null and std.mem.indexOf(u8, text, ": 0x") != null) return .frame;
    return .output;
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
