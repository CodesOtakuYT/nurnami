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
const sys = @import("sys");
const sysmon = @import("sysmon");
const linux = std.os.linux;
pub const cache = @import("cache.zig");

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
pub const State = enum {
    queued,
    running,
    passed,
    failed,
    stalled,
    timed_out,
    lost,

    /// What `--wait` / `--follow` exit with for a run in this state (`code`:
    /// the one its end line gave) — the one mapping, here.
    pub fn exitCode(s: State, code: ?u8) u8 {
        return switch (s) {
            .queued, .running => 124, // still going after the cap
            .passed => 0,
            .failed => if (code) |c| (if (c == 0) 1 else c) else 1,
            .stalled, .timed_out => 124,
            .lost => 125, // its supervisor died: nobody knows how it ended
        };
    }
};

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
    /// The nurnami-run process supervising it (from "== supervisor: N start
    /// T": T its start time in clock ticks since boot, so a reused pid isn't
    /// taken for it).
    supervisor: ?i32 = null,
    supervisor_start: ?u64 = null,
    /// The log file read (a rerun replaces it: then this run starts over).
    inode: u64 = 0,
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
        if (r.running() and !r.supervised()) {
            _ = try r.read_(); // its last words, if it wrote them as it went
            if (r.running()) r.state = .lost;
        }
        return any;
    }

    /// Its supervisor is alive (the same process: pid and start time). A log
    /// that names none yet counts as supervised.
    pub fn supervised(r: *const Run) bool {
        const sp = r.supervisor orelse return true;
        const st = startTime(sp) orelse return false;
        return if (r.supervisor_start) |want| st == want else true;
    }

    /// Forget everything read (the log was replaced by a rerun).
    fn reset(r: *Run) void {
        r.lines.deinit(r.gpa);
        r.stages.deinit(r.gpa);
        r.partial.deinit(r.gpa);
        _ = r.arena.reset(.free_all);
        r.* = .{ .gpa = r.gpa, .path = r.path, .arena = r.arena, .monitor = r.monitor };
    }

    fn read_(r: *Run) !bool {
        const pz = try r.gpa.dupeSentinel(u8, r.path, 0);
        defer r.gpa.free(pz);
        const fd_r = linux.open(pz, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(fd_r) != .SUCCESS) return false;
        const fd: i32 = @intCast(fd_r);
        defer _ = linux.close(fd);
        // Replaced (a rerun of the same name) or truncated: start over.
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true, .SIZE = true }, &st)) == .SUCCESS) {
            if ((r.inode != 0 and st.ino != r.inode) or st.size < r.read) r.reset();
            r.inode = st.ino;
        }
        var buf: [65536]u8 = undefined;
        var any = false;
        while (true) {
            const n = linux.pread(fd, &buf, buf.len, @intCast(r.read));
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            r.read += n;
            any = true;
            r.grew_at = sys.time.realNs();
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
                if (std.mem.startsWith(u8, text, "== supervisor: ")) {
                    var it = std.mem.tokenizeScalar(u8, text["== supervisor: ".len..], ' ');
                    r.supervisor = std.fmt.parseInt(i32, it.next() orelse "", 10) catch null;
                    if (it.next()) |w| if (std.mem.eql(u8, w, "start")) {
                        r.supervisor_start = std.fmt.parseInt(u64, it.next() orelse "", 10) catch null;
                    };
                }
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
        return @as(f32, @floatFromInt(sys.time.realNs() - r.grew_at)) / 1e9;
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

    /// Sample its scope's use now (while running; a run without a scope —
    /// queued, or an old log — has nothing to sample).
    pub fn sample(r: *Run) void {
        const cg = r.cgroup orelse return;
        if (!r.running()) return;
        if (r.monitor == null) r.monitor = sysmon.Monitor.init();
        r.usage = r.monitor.?.sample(cg);
        r.history.push(r.usage);
    }
};

/// A process's start time (clock ticks since boot, /proc/<pid>/stat field 22);
/// null: no such process.
pub fn startTime(pid: i32) ?u64 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/stat", .{pid}, 0) catch return null;
    const r = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(r) != .SUCCESS) return null;
    const fd: i32 = @intCast(r);
    defer _ = linux.close(fd);
    var b: [1024]u8 = undefined;
    const n = linux.read(fd, &b, b.len);
    if (linux.errno(n) != .SUCCESS) return null;
    const s = b[0..n];
    const close = std.mem.lastIndexOfScalar(u8, s, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, s[close + 1 ..], ' ');
    var i: usize = 3; // the first field after ')' is field 3
    while (it.next()) |tok| : (i += 1) if (i == 22) return std.fmt.parseInt(u64, tok, 10) catch null;
    return null;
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
    if (std.mem.indexOf(u8, text, "FAIL (") != null or panicLine(text)) return .failure;
    // The runtime's, the test runner's and the allocator's own words.
    for ([_][]const u8{ "Segmentation fault at address", "leaked memory", " leaked: " }) |f| if (std.mem.indexOf(u8, text, f) != null) return .failure;
    if (compileError(text)) return .failure;
    if (std.mem.startsWith(u8, text, "error(") or std.mem.indexOf(u8, text, "] error(") != null) return .failure;
    if (totals(text)) |t| return if (t.failed > 0) .failure else .ok;
    if (std.mem.indexOf(u8, text, "expected ") != null and std.mem.indexOf(u8, text, ", found ") != null) return .detail;
    if (std.mem.indexOf(u8, text, "virtual time held") != null or std.mem.indexOf(u8, text, "held: ") != null) return .held;
    if (std.mem.endsWith(u8, text, "...OK") or std.mem.indexOf(u8, text, "tests passed") != null) return .ok;
    if (std.mem.indexOf(u8, text, ".zig:") != null and std.mem.indexOf(u8, text, ": 0x") != null) return .frame;
    return .output;
}

/// "panic: …" or "thread 123 panic: …" at the start of a line.
fn panicLine(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "panic: ")) return true;
    if (!std.mem.startsWith(u8, text, "thread ")) return false;
    var j: usize = "thread ".len;
    while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
    return j > "thread ".len and std.mem.startsWith(u8, text[j..], " panic: ");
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
    try std.testing.expectEqual(Kind.failure, classify("1 tests leaked memory."));
    try std.testing.expectEqual(Kind.failure, classify("Segmentation fault at address 0x0"));
    // Lines that merely mention the words.
    try std.testing.expectEqual(Kind.ok, classify("3/9 sys.test.leaked handles are reported...OK"));
    try std.testing.expectEqual(Kind.output, classify("checking that panic: is printed"));
}

test "exit codes by state" {
    try std.testing.expectEqual(@as(u8, 125), State.lost.exitCode(null));
    try std.testing.expectEqual(@as(u8, 0), State.passed.exitCode(0));
    try std.testing.expectEqual(@as(u8, 3), State.failed.exitCode(3));
    try std.testing.expectEqual(@as(u8, 1), State.failed.exitCode(null));
    try std.testing.expectEqual(@as(u8, 124), State.running.exitCode(null));
}

test "a rerun replacing the log starts the run over" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const path = try std.fs.path.join(gpa, &.{ buf[0..n], "t.log" });
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "t.log", .data = "   0.00 == run: zig\n   0.10 x...FAIL (E)\n   0.20 == end: exited, code 1, 0.2 s, 0 stall(s)\n" });
    var r = try Run.init(gpa, path);
    defer r.deinit();
    _ = try r.update();
    try std.testing.expectEqual(State.failed, r.state);
    // The rerun: a fresh file under the same name.
    try tmp.dir.deleteFile(io, "t.log");
    try tmp.dir.writeFile(io, .{ .sub_path = "t.log", .data = "   0.00 == run: zig\n" });
    _ = try r.update();
    try std.testing.expectEqual(State.running, r.state);
    try std.testing.expectEqual(@as(u32, 0), r.failures);
    try std.testing.expectEqual(@as(usize, 1), r.lines.items.len);
}

test "a supervisor is known by its pid and start time" {
    const me = linux.getpid();
    const st = startTime(me).?;
    var r = try Run.init(std.testing.allocator, "/nonexistent");
    defer r.deinit();
    r.supervisor = me;
    r.supervisor_start = st;
    try std.testing.expect(r.supervised());
    r.supervisor_start = st + 1; // the pid, reused by another process
    try std.testing.expect(!r.supervised());
}

/// Keep the runs directory to the newest `keep` ended runs (their logs and
/// saved arguments); running ones always stay.
pub fn prune(gpa: std.mem.Allocator, io: std.Io, path: []const u8, keep: usize) !void {
    const paths = try list(gpa, io, path);
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }
    var ended: usize = 0;
    for (paths) |p| { // newest first
        var r = try Run.init(gpa, p);
        defer r.deinit();
        _ = r.update() catch continue;
        if (r.running()) continue;
        ended += 1;
        if (ended <= keep) continue;
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
        const args = try std.fmt.allocPrint(gpa, "{s}.args", .{p});
        defer gpa.free(args);
        std.Io.Dir.cwd().deleteFile(io, args) catch {};
    }
}

test {
    _ = cache;
}
