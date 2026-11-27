//! nurnami-run — run a command so that it can never hang its caller.
//!
//!   nurnami-run [options] <log> -- <command> [args...]
//!   nurnami-run --wait <log> [--cap S]
//!
//! The command runs in its own process group with stdin closed, away from the
//! desktop (WAYLAND_DISPLAY unset, PipeWire unreachable, pagers and editors
//! off). Every line it prints goes into <log>, stamped with seconds since start.
//!
//!   * stall: no output for --stall S (default 20) → SIGSEGV to the command, so a
//!     Zig program's handler prints the stuck thread's stack into the log; 3 s
//!     later the whole group is killed. Then the run goes on (a test binary
//!     prints its next tests) unless the command is gone.
//!   * timeout: --timeout S (default 600) for the whole run, handled the same.
//!   * --detach: return at once; `--wait <log>` later blocks (at most --cap S)
//!     until the run ends and prints its summary.
//!
//! The summary: every line that matters (failures, panics, stalls, error lines,
//! test totals), the last lines of output, how it ended. The last log line is
//! always "== end: …".
const std = @import("std");
const runs = @import("runs");
const sysmon = @import("sysmon");
const sched = @import("sched");
const linux = std.os.linux;
const posix = std.posix;

const Options = struct {
    stall_s: i64 = 20,
    timeout_s: i64 = 600,
    cap_s: i64 = 600,
    detach: bool = false,
    wait: bool = false,
    follow: bool = false,
    show: bool = false,
    from_start: bool = false,
    query: Query = .{},
    /// An app with a window (and sound): the display stays, no stall limit.
    gui: bool = false,
    list: bool = false,
    kill: bool = false,
    reap: bool = false,
    yes: bool = false,
    retry: bool = false,
    events: bool = false,
    /// What the run reserves (admitted only while it fits; its scope's limits).
    needs: runs.Needs = .{},
    /// Set by main: the run's log, the runs directory, the process's io.
    log_path: []const u8 = "",
    dir: []const u8 = "",
    io: ?std.Io = null,
    /// Further runs named after the first (--events).
    more: std.ArrayList([]const u8) = .empty,
    log: []const u8 = "",
    argv: []const [*:0]const u8 = &.{},
};

const usage =
    \\usage: nurnami-run [--stall S] [--timeout S] [--detach] <log> -- <command> [args...]
    \\       nurnami-run --wait <log> [--cap S]
    \\       nurnami-run --follow <log> [--from-start] [--cap S]
    \\       nurnami-run --show <log> [--failures] [--grep P] [--around N] [--last N]
    \\       nurnami-run --list | --reap [--yes] | --kill <log> | --retry <log>
    \\       nurnami-run --events [<log>...] [--cap S]   (failures, stalls, ends: one line each)
    \\  --gui: an app with a window (keeps the display and sound; no stall limit)
    \\  <log>: a path, or a name (a run in $XDG_STATE_HOME/nurnami/runs)
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var o: Options = .{};
    var i: usize = 1;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            for (args[i + 1 ..]) |x| try argv.append(arena, x.ptr);
            break;
        } else if (std.mem.eql(u8, a, "--stall")) {
            i += 1;
            o.stall_s = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--timeout")) {
            i += 1;
            o.timeout_s = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--cap")) {
            i += 1;
            o.cap_s = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--detach")) {
            o.detach = true;
        } else if (std.mem.eql(u8, a, "--gui")) {
            o.gui = true;
            o.stall_s = std.math.maxInt(i32);
            o.timeout_s = std.math.maxInt(i32);
        } else if (std.mem.eql(u8, a, "--list")) {
            o.list = true;
        } else if (std.mem.eql(u8, a, "--kill")) {
            o.kill = true;
        } else if (std.mem.eql(u8, a, "--reap")) {
            o.reap = true;
        } else if (std.mem.eql(u8, a, "--yes")) {
            o.yes = true;
        } else if (std.mem.eql(u8, a, "--retry")) {
            o.retry = true;
        } else if (std.mem.eql(u8, a, "--events")) {
            o.events = true;
        } else if (std.mem.eql(u8, a, "--needs")) {
            i += 1;
            o.needs = runs.Needs.parse(args[i]) catch {
                std.debug.print("--needs: gpu=MB,cpu=CORES,mem=MB\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--wait")) {
            o.wait = true;
        } else if (std.mem.eql(u8, a, "--follow")) {
            o.follow = true;
        } else if (std.mem.eql(u8, a, "--from-start")) {
            o.from_start = true;
        } else if (std.mem.eql(u8, a, "--show")) {
            o.show = true;
        } else if (std.mem.eql(u8, a, "--failures")) {
            o.query.failures = true;
        } else if (std.mem.eql(u8, a, "--grep")) {
            i += 1;
            o.query.grep = args[i];
        } else if (std.mem.eql(u8, a, "--around")) {
            i += 1;
            o.query.around = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--last")) {
            i += 1;
            o.query.last = try std.fmt.parseInt(usize, args[i], 10);
        } else if (o.log.len == 0) {
            o.log = a;
        } else if (o.events) {
            try o.more.append(arena, a);
        } else {
            std.debug.print(usage, .{});
            return 2;
        }
    }
    if (o.list) return listRuns(arena, init.io, init.environ_map);
    if (o.reap) return reap(arena, init.io, init.environ_map, o.yes);
    if (o.events) return events(arena, init.io, init.environ_map, o);
    if (o.log.len == 0) {
        std.debug.print(usage, .{});
        return 2;
    }
    // A bare name is a run in the runs directory (where the dashboard looks).
    const log_path = if (std.mem.indexOfScalar(u8, o.log, '/') != null) o.log else blk: {
        const d = try runs.dir(arena, init.environ_map);
        _ = linux.mkdir((try arena.dupeSentinel(u8, std.fs.path.dirname(std.fs.path.dirname(d).?).?, 0)).ptr, 0o755);
        _ = linux.mkdir((try arena.dupeSentinel(u8, std.fs.path.dirname(d).?, 0)).ptr, 0o755);
        _ = linux.mkdir((try arena.dupeSentinel(u8, d, 0)).ptr, 0o755);
        break :blk try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ d, o.log, if (std.mem.endsWith(u8, o.log, ".log")) "" else ".log" });
    };
    const logz = try arena.dupeSentinel(u8, log_path, 0);
    o.log_path = log_path;
    o.dir = try runs.dir(arena, init.environ_map);
    o.io = init.io;
    if (o.wait) return waitFor(arena, logz, o.cap_s);
    if (o.follow) return follow(arena, logz, o.cap_s, o.from_start);
    if (o.show) return show(arena, logz, o.query);
    if (o.kill) return killRun(arena, logz);
    if (o.retry) return retry(arena, logz);
    if (argv.items.len == 0) {
        std.debug.print(usage, .{});
        return 2;
    }
    try argv.append(arena, null);

    // The build cache kept under its limit (runs/root.zig: trimCache).
    if (runs.trimCache(arena, init.io, ".zig-cache", runs.cacheLimit(init.environ_map)) catch null) |t|
        std.debug.print("build cache: {d} old entries removed, {d} → {d} MB\n", .{ t.removed, t.before >> 20, t.after >> 20 });

    // The log, fresh; beside it how it was started (for --retry): our
    // arguments, NUL-separated.
    const lfd = try open(logz, linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true });
    {
        const afd = try open((try std.fmt.allocPrintSentinel(arena, "{s}.args", .{log_path}, 0)).ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true });
        defer _ = linux.close(afd);
        for (args[1..]) |a| if (!std.mem.eql(u8, a, "--detach")) {
            writeAll(afd, if (std.mem.eql(u8, a, o.log)) log_path else a);
            writeAll(afd, "\x00");
        };
    }

    if (o.detach) {
        // Detached: a grandchild in its own session supervises; we return.
        const pid = try fork();
        if (pid != 0) {
            var st: i32 = 0;
            _ = linux.wait4(@intCast(pid), &st, 0, null);
            std.debug.print("running: {s}\n  follow: nurnami-run --follow {s}\n  query:  nurnami-run --show {s} [--failures] [--grep P --around N] [--last N]\n", .{ log_path, o.log, o.log });
            return 0;
        }
        _ = linux.setsid();
        if (try fork() != 0) linux.exit(0);
        nullStdio();
        const code = supervise(arena, init.environ_map, lfd, argv.items, o) catch 125;
        linux.exit(code);
    }
    const code = try supervise(arena, init.environ_map, lfd, argv.items, o);
    _ = linux.close(lfd);
    var r = try load(arena, logz);
    summary(&r);
    return code;
}

// ── supervising ──

/// One stage of the pipeline: its process, its output (read by us), its input
/// (written by us from the previous stage's output — every byte seen).
const Stage = struct {
    argv: []const ?[*:0]const u8,
    candidates: []const [*:0]const u8,
    pid: i32 = 0,
    out: i32 = -1,
    in: i32 = -1,
    /// Bytes from the previous stage not yet taken by this one.
    pending: std.ArrayList(u8) = .empty,
    /// Its output ended (and the previous one's: close our input once drained).
    out_open: bool = true,
    prev_done: bool = false,
    status: ?u32 = null,
    log: Out,
};

fn supervise(arena: std.mem.Allocator, map: *const std.process.Environ.Map, lfd: i32, argv: []const ?[*:0]const u8, o: Options) !u8 {
    const env = try childEnv(arena, map, o.gui);
    // The stages: the command line split at "|" arguments.
    var stages: std.ArrayList(Stage) = .empty;
    var first: usize = 0;
    const start = now();
    for (argv, 0..) |a, k| {
        const end = a == null or std.mem.eql(u8, std.mem.span(a.?), "|");
        if (!end) continue;
        const sa = try arena.alloc(?[*:0]const u8, k - first + 1);
        @memcpy(sa[0 .. k - first], argv[first..k]);
        sa[k - first] = null;
        try stages.append(arena, .{ .argv = sa, .candidates = try candidatesFor(arena, map, sa[0].?), .log = .{ .fd = lfd, .start = start } });
        first = k + 1;
        if (a == null) break;
    }
    const many = stages.items.len > 1;
    var head: Out = .{ .fd = lfd, .start = start };
    head.note("== supervisor: {d}", .{linux.getpid()});
    for (stages.items, 0..) |*st, k| {
        if (many) st.log.tag = @intCast(k);
        var line: std.ArrayList(u8) = .empty;
        for (st.argv) |a| if (a) |x| {
            if (line.items.len > 0) try line.append(arena, ' ');
            try line.appendSlice(arena, std.mem.span(x));
        };
        if (many) head.note("== stage {d}: {s}", .{ k, line.items }) else head.note("== run: {s}", .{line.items});
    }
    // Room: wait (queued) until what it needs fits beside the runs going.
    if (o.needs.any()) {
        head.note("== needs: gpu={d:.0},cpu={d},mem={d:.0}", .{ o.needs.gpu_mb, o.needs.cpu, o.needs.mem_mb });
        try sched.admit(arena, o.io.?, o.dir, o.log_path, o.needs, &head, struct {
            fn wait(h: *Out, why: []const u8) void {
                h.note("== queued: waiting for {s}", .{why});
            }
        }.wait, struct {
            fn go(h: *Out) void {
                h.note("== admitted", .{});
            }
        }.go);
    }
    const run_start = now();
    // Spawn: one process group (the first stage's), stdin closed for the first.
    // Each stage stops itself before running anything: it goes into the run's
    // systemd scope first, then is continued.
    var pgid: i32 = 0;
    for (stages.items, 0..) |*st, k| {
        var ofd: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&ofd, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
        var ifd: [2]i32 = .{ -1, -1 };
        if (k > 0 and linux.errno(linux.pipe2(&ifd, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
        const pid = try fork();
        if (pid == 0) {
            _ = linux.setpgid(0, pgid);
            if (k == 0) {
                const devnull = open("/dev/null", .{ .ACCMODE = .RDONLY }) catch linux.exit(127);
                _ = linux.dup2(devnull, 0);
            } else _ = linux.dup2(ifd[0], 0);
            _ = linux.dup2(ofd[1], 1);
            _ = linux.dup2(ofd[1], 2);
            _ = linux.kill(linux.getpid(), linux.SIG.STOP);
            for (st.candidates) |c| _ = linux.execve(c, @ptrCast(st.argv.ptr), @ptrCast(env.ptr));
            linux.exit(127);
        }
        st.pid = @intCast(pid);
        if (pgid == 0) pgid = st.pid;
        _ = linux.setpgid(st.pid, pgid);
        _ = linux.close(ofd[1]);
        st.out = ofd[0];
        if (k > 0) {
            _ = linux.close(ifd[0]);
            st.in = ifd[1];
            const fl = linux.fcntl(st.in, linux.F.GETFL, 0);
            _ = linux.fcntl(st.in, linux.F.SETFL, fl | @as(u32, @bitCast(linux.O{ .NONBLOCK = true })));
        }
    }
    head.note("== pid: {d}", .{pgid});
    // Into the scope (limits, exact accounting, cgroup.kill), then go.
    var pids: std.ArrayList(i32) = .empty;
    for (stages.items) |st| {
        var ws: i32 = 0;
        _ = linux.wait4(st.pid, &ws, linux.W.UNTRACED, null); // stopped
        try pids.append(arena, st.pid);
    }
    const scope = sched.startScope(arena, std.fs.path.stem(o.log_path), pids.items, o.needs) catch |e| {
        head.note("== end: no systemd scope ({t}), code 125", .{e});
        _ = linux.kill(-pgid, linux.SIG.KILL);
        return 125;
    };
    head.note("== cgroup: {s}", .{scope.cgroup});
    for (pids.items) |p| _ = linux.kill(p, linux.SIG.CONT);

    var last_output = run_start;
    // What the run uses at most (sampled; recorded at the end — admission
    // learns from it).
    var monitor = sysmon.Monitor.init();
    var peak: runs.Needs = .{};
    var sampled_at: i64 = 0;
    var stalls: u32 = 0;
    var kill_at: ?i64 = null;
    var why: []const u8 = "exited";
    var buf: [16384]u8 = undefined;
    const n_st = stages.items.len;
    while (true) {
        const t = now();
        if (t - sampled_at > 500 * std.time.ns_per_ms) {
            sampled_at = t;
            const u = monitor.sample(pgid);
            peak = peak.max(.{ .gpu_mb = u.get(.gpu_memory) / 1e6, .cpu = u.get(.cpu) / 100, .mem_mb = u.get(.memory) / 1e6 });
        }
        // Stall / timeout: stacks first, the group a little later.
        if (kill_at == null and (t - last_output > o.stall_s * std.time.ns_per_s or t - run_start > o.timeout_s * std.time.ns_per_s)) {
            const timed_out = t - run_start > o.timeout_s * std.time.ns_per_s;
            stalls += 1;
            head.note("== {s}: no output for {d} s — SIGSEGV for a stack trace", .{ if (timed_out) "timeout" else "stall", @divTrunc(t - last_output, std.time.ns_per_s) });
            why = if (timed_out) "timed out" else "stalled";
            for (stages.items) |st| if (st.status == null) {
                _ = linux.kill(st.pid, linux.SIG.SEGV);
            };
            kill_at = t + 3 * std.time.ns_per_s;
        }
        if (kill_at) |k| if (t >= k) {
            head.note("== killing the process group", .{});
            _ = linux.kill(-pgid, linux.SIG.KILL);
            kill_at = std.math.maxInt(i64);
        };
        // Exits.
        var all_done = true;
        for (stages.items) |*st| {
            if (st.status == null) {
                var ws: i32 = 0;
                if (linux.wait4(st.pid, &ws, linux.W.NOHANG, null) == st.pid) st.status = @bitCast(ws);
            }
            if (st.status == null or st.out_open) all_done = false;
        }
        if (all_done) break;
        // Output from every stage; input to every stage waiting for it.
        var pfds: [32]linux.pollfd = undefined;
        var who: [32]struct { k: usize, out: bool } = undefined;
        var np: usize = 0;
        for (stages.items, 0..) |st, k| {
            if (st.out_open and np < pfds.len) {
                pfds[np] = .{ .fd = st.out, .events = linux.POLL.IN, .revents = 0 };
                who[np] = .{ .k = k, .out = true };
                np += 1;
            }
            if (st.in >= 0 and st.pending.items.len > 0 and np < pfds.len) {
                pfds[np] = .{ .fd = st.in, .events = linux.POLL.OUT, .revents = 0 };
                who[np] = .{ .k = k, .out = false };
                np += 1;
            }
        }
        if (np == 0) {
            var ts: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
            continue;
        }
        const pr = linux.poll(&pfds, np, 250);
        if (linux.errno(pr) != .SUCCESS or pr == 0) continue;
        for (pfds[0..np], who[0..np]) |pf, w| {
            if (pf.revents == 0) continue;
            const st = &stages.items[w.k];
            if (w.out) {
                const n = linux.read(st.out, &buf, buf.len);
                if (linux.errno(n) == .SUCCESS and n > 0) {
                    st.log.feed(buf[0..n]);
                    last_output = now();
                    if (w.k + 1 < n_st) try stages.items[w.k + 1].pending.appendSlice(arena, buf[0..n]);
                } else {
                    st.out_open = false;
                    st.log.flushLine();
                    _ = linux.close(st.out);
                    if (w.k + 1 < n_st) stages.items[w.k + 1].prev_done = true;
                }
            } else {
                const n = linux.write(st.in, st.pending.items.ptr, st.pending.items.len);
                if (linux.errno(n) == .SUCCESS) {
                    std.mem.copyForwards(u8, st.pending.items, st.pending.items[n..]);
                    st.pending.items.len -= n;
                } else if (linux.errno(n) != .AGAIN) {
                    st.pending.clearRetainingCapacity(); // it stopped reading
                }
            }
        }
        // A stage's input ends once the previous output ended and all of it went in.
        for (stages.items) |*st| if (st.in >= 0 and st.prev_done and st.pending.items.len == 0) {
            _ = linux.close(st.in);
            st.in = -1;
        };
    }
    // Whatever the commands left running goes too: the group, and everything
    // in the scope (even what left the group).
    head.note("== peak: gpu={d:.0},cpu={d:.1},mem={d:.0}", .{ peak.gpu_mb, peak.cpu, peak.mem_mb });
    // Held to its limits? (the kernel says so in the scope's events)
    if (sched.oomKills(scope.cgroup) > 0) why = "killed at its memory limit";
    _ = linux.kill(-pgid, linux.SIG.KILL);
    _ = sched.kill(scope.cgroup);
    // The pipeline's code: the first stage that failed, else the last's.
    var code: u8 = 0;
    var codes: std.ArrayList(u8) = .empty;
    for (stages.items) |st| {
        const s_ = st.status.?;
        const c: u8 = if (linux.W.IFEXITED(s_)) linux.W.EXITSTATUS(s_) else 128 + @as(u8, @intCast(@intFromEnum(linux.W.TERMSIG(s_))));
        if (c != 0 and code == 0) code = c;
        if (codes.items.len > 0) try codes.append(arena, ',');
        try codes.print(arena, "{d}", .{c});
        if (linux.W.IFSIGNALED(s_) and std.mem.eql(u8, why, "exited")) why = "killed by a signal";
    }
    if (many) head.note("== end: {s}, code {d}, {d:.1} s, {d} stall(s), stage codes {s}", .{ why, code, @as(f64, @floatFromInt(now() - start)) / 1e9, stalls, codes.items }) else head.note("== end: {s}, code {d}, {d:.1} s, {d} stall(s)", .{ why, code, @as(f64, @floatFromInt(now() - start)) / 1e9, stalls });
    return code;
}

/// Where a command may be: as given, else along PATH (resolved before forking).
fn candidatesFor(arena: std.mem.Allocator, map: *const std.process.Environ.Map, cmd: [*:0]const u8) ![]const [*:0]const u8 {
    var cands: std.ArrayList([*:0]const u8) = .empty;
    const name = std.mem.span(cmd);
    try cands.append(arena, cmd);
    if (std.mem.indexOfScalar(u8, name, '/') == null) {
        var it = std.mem.tokenizeScalar(u8, map.get("PATH") orelse "/usr/bin:/bin", ':');
        while (it.next()) |dir| try cands.append(arena, (try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, name }, 0)).ptr);
    }
    return cands.items;
}

/// The command's environment: ours, away from the desktop, nothing interactive.
fn childEnv(arena: std.mem.Allocator, map: *const std.process.Environ.Map, gui: bool) ![]?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    const drop = [_][]const u8{ "WAYLAND_DISPLAY", "DISPLAY", "PIPEWIRE_REMOTE", "PAGER", "GIT_PAGER", "GIT_EDITOR", "EDITOR", "VISUAL" };
    outer: for (map.keys(), map.values()) |k, v| {
        if (!gui) for (drop) |d| if (std.mem.eql(u8, k, d)) continue :outer;
        try list.append(arena, (try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ k, v }, 0)).ptr);
    }
    if (!gui) try list.append(arena, "PIPEWIRE_REMOTE=/nonexistent");
    for ([_][:0]const u8{ "PAGER=cat", "GIT_PAGER=cat", "GIT_EDITOR=true", "EDITOR=true", "VISUAL=true" }) |x| try list.append(arena, x.ptr);
    try list.append(arena, null);
    return list.items;
}

/// Lines into the log, each stamped with seconds since the start.
const Out = struct {
    fd: i32,
    start: i64,
    /// Pipeline stage (lines tagged "[k] "); null: a single command.
    tag: ?u8 = null,
    line: [8192]u8 = undefined,
    len: usize = 0,

    fn feed(o: *Out, bytes: []const u8) void {
        for (bytes) |b| {
            if (b == '\n') {
                o.flushLine();
            } else if (o.len < o.line.len) {
                o.line[o.len] = b;
                o.len += 1;
            }
        }
    }

    fn flushLine(o: *Out) void {
        if (o.len == 0) return;
        o.write(o.line[0..o.len]);
        o.len = 0;
    }

    fn write(o: *Out, text: []const u8) void {
        var stamp: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&stamp, "{d:>7.2} ", .{@as(f64, @floatFromInt(now() - o.start)) / 1e9}) catch unreachable;
        writeAll(o.fd, s);
        if (o.tag) |k| {
            var tb: [8]u8 = undefined;
            writeAll(o.fd, std.fmt.bufPrint(&tb, "[{d}] ", .{k}) catch "");
        }
        writeAll(o.fd, text);
        writeAll(o.fd, "\n");
    }

    fn note(o: *Out, comptime f: []const u8, args: anytype) void {
        o.flushLine();
        var b: [512]u8 = undefined;
        o.write(std.fmt.bufPrint(&b, f, args) catch f);
    }
};

// ── managing runs ──

/// Every run: name, state, elapsed, quiet time, its process group.
/// (stdout: it's for scripts too — name state elapsed …)
fn listRuns(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !u8 {
    const d = try runs.dir(arena, env);
    const paths = try runs.list(arena, io, d);
    var w = std.Io.File.stdout().writer(io, &.{});
    const out = &w.interface;
    for (paths) |p| {
        var r = try load(arena, p);
        try out.print("{s:<24} {t:<10} {d:>8.1} s", .{ std.fs.path.stem(p), r.state, r.elapsed });
        if (r.running()) try out.print("  quiet {d:.0} s  pgid {?d}", .{ r.quiet(), r.pid });
        if (r.test_total > 0) try out.print("  test {d}/{d}", .{ r.test_at, r.test_total });
        if (r.failures > 0) try out.print("  {d} failure line(s)", .{r.failures});
        try out.writeAll("\n");
    }
    return 0;
}

/// Processes in group `pgid` now.
fn groupAlive(pgid: i32) usize {
    var m = sysmon.Monitor{};
    return @intFromFloat(m.sample(pgid).get(.processes));
}

/// Stop a run: its whole process group (TERM, then KILL) — by the group the
/// run recorded, never by a name pattern.
fn killRun(arena: std.mem.Allocator, log: []const u8) !u8 {
    const r = try load(arena, log);
    if (r.state == .queued) {
        // Waiting for room: no processes yet; its supervisor goes.
        if (r.supervisor) |sp| _ = linux.kill(sp, linux.SIG.TERM);
        const lr = linux.open((try arena.dupeSentinel(u8, log, 0)).ptr, .{ .ACCMODE = .WRONLY, .APPEND = true }, 0);
        if (linux.errno(lr) == .SUCCESS) {
            const fd: i32 = @intCast(lr);
            writeAll(fd, "   0.00 == end: cancelled while queued, code 130, 0.0 s, 0 stall(s)\n");
            _ = linux.close(fd);
        }
        std.debug.print("{s}: cancelled (was queued)\n", .{std.fs.path.stem(log)});
        return 0;
    }
    if (r.cgroup) |cg| {
        // Its scope: every process in it, at once.
        if (!sched.populated(cg)) {
            std.debug.print("{s}: nothing running\n", .{std.fs.path.stem(log)});
            return 0;
        }
        _ = sched.kill(cg);
        var w: u32 = 0;
        while (sched.populated(cg) and w < 50) : (w += 1) sleepMs(100);
        const left = sched.populated(cg);
        std.debug.print("{s}: scope {s}\n", .{ std.fs.path.stem(log), if (left) "still has processes" else "emptied" });
        return if (left) 1 else 0;
    }
    const pgid = r.pid orelse {
        std.debug.print("{s}: no process recorded\n", .{log});
        return 1;
    };
    if (groupAlive(pgid) == 0) {
        std.debug.print("{s}: nothing running (group {d})\n", .{ std.fs.path.stem(log), pgid });
        return 0;
    }
    _ = linux.kill(-pgid, linux.SIG.TERM);
    var waited: u32 = 0;
    while (groupAlive(pgid) > 0 and waited < 20) : (waited += 1) sleepMs(100);
    if (groupAlive(pgid) > 0) _ = linux.kill(-pgid, linux.SIG.KILL);
    // Killed processes can take a moment to go (a GPU driver's teardown).
    waited = 0;
    while (groupAlive(pgid) > 0 and waited < 50) : (waited += 1) sleepMs(100);
    const left = groupAlive(pgid);
    std.debug.print("{s}: group {d} {s}\n", .{ std.fs.path.stem(log), pgid, if (left == 0) "stopped" else "still has processes" });
    return if (left == 0) 0 else 1;
}

/// Start a run again as it was first started (detached).
fn retry(arena: std.mem.Allocator, log: []const u8) !u8 {
    const saved = (try std.fmt.allocPrintSentinel(arena, "{s}.args", .{log}, 0));
    const fd = open(saved.ptr, .{ .ACCMODE = .RDONLY }) catch {
        std.debug.print("{s}: no saved command\n", .{log});
        return 1;
    };
    var bytes: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        try bytes.appendSlice(arena, buf[0..n]);
    }
    _ = linux.close(fd);
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    try argv.append(arena, "/proc/self/exe");
    try argv.append(arena, "--detach");
    var it = std.mem.splitScalar(u8, bytes.items, 0);
    while (it.next()) |a| if (a.len > 0) try argv.append(arena, (try arena.dupeSentinel(u8, a, 0)).ptr);
    try argv.append(arena, null);
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    _ = linux.execve("/proc/self/exe", @ptrCast(argv.items.ptr), envp);
    return 127;
}

/// Processes running a binary of this repository's build (its cache, its
/// zig-out) that no live run owns: left behind by killed parents. Listed;
/// killed with --yes. The dashboard and the editor launched as runs are owned.
fn reap(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, yes: bool) !u8 {
    var cwd_buf: [4096]u8 = undefined;
    const cwd_n = linux.getcwd(&cwd_buf, cwd_buf.len);
    if (linux.errno(cwd_n) != .SUCCESS) return 1;
    const root = std.mem.sliceTo(&cwd_buf, 0);
    const cache = try std.fmt.allocPrint(arena, "{s}/.zig-cache/", .{root});
    const out = try std.fmt.allocPrint(arena, "{s}/zig-out/", .{root});
    // Groups that belong to live runs.
    var owned: std.ArrayList(i32) = .empty;
    const d = try runs.dir(arena, env);
    for (try runs.list(arena, io, d)) |p| {
        const r = try load(arena, p);
        if (r.pid) |g| if (groupAlive(g) > 0) try owned.append(arena, g);
    }
    const me = linux.getpid();
    var found: usize = 0;
    const pfd_r = linux.open("/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    const pfd: i32 = @intCast(pfd_r);
    defer _ = linux.close(pfd);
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
            const link = std.fmt.bufPrintSentinel(&lb, "/proc/{d}/exe", .{pid}, 0) catch continue;
            var eb: [4096]u8 = undefined;
            const en = linux.readlink(link, &eb, eb.len);
            if (linux.errno(en) != .SUCCESS) continue;
            const exe = eb[0..en];
            if (!std.mem.startsWith(u8, exe, cache) and !std.mem.startsWith(u8, exe, out)) continue;
            // A run's supervisor (its own session, apart from the group it
            // watches) belongs to that run.
            const base = std.fs.path.basename(std.mem.trimEnd(u8, exe, " (deleted)"));
            if (std.mem.eql(u8, base, "nurnami-run")) continue;
            const pg: i32 = @intCast(linux.getpgid(pid));
            const is_owned = for (owned.items) |g| {
                if (g == pg) break true;
            } else false;
            if (is_owned) continue;
            found += 1;
            std.debug.print("{s} pid {d} group {d}: {s}\n", .{ if (yes) "killing" else "orphan", pid, pg, exe[root.len + 1 ..] });
            if (yes) _ = linux.kill(pid, linux.SIG.KILL);
        }
    }
    if (found == 0) std.debug.print("no orphans\n", .{}) else if (!yes) std.debug.print("(nurnami-run --reap --yes kills them)\n", .{});
    return 0;
}

/// The moments to act on, one line each, for the named runs (none named: every
/// run running now): a failure, a stall, held virtual time, the end. Exits when
/// all of them ended (at most --cap). For an agent's monitor: it wakes on
/// these, not on every line.
fn events(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, o: Options) !u8 {
    const d = try runs.dir(arena, env);
    var names: std.ArrayList([]const u8) = .empty;
    if (o.log.len > 0) try names.append(arena, o.log);
    try names.appendSlice(arena, o.more.items);
    var watched: std.ArrayList(runs.Run) = .empty;
    if (names.items.len == 0) {
        for (try runs.list(arena, io, d)) |p| {
            const r = try load(arena, p);
            if (r.running()) try watched.append(arena, try runs.Run.init(arena, p));
        }
    } else for (names.items) |n| {
        const p = if (std.mem.indexOfScalar(u8, n, '/') != null) n else try std.fmt.allocPrint(arena, "{s}/{s}.log", .{ d, n });
        try watched.append(arena, try runs.Run.init(arena, p));
    }
    if (watched.items.len == 0) {
        std.debug.print("nothing running\n", .{});
        return 0;
    }
    const seen = try arena.alloc(usize, watched.items.len);
    @memset(seen, 0);
    const until = now() + o.cap_s * std.time.ns_per_s;
    var w = std.Io.File.stdout().writer(io, &.{});
    const out = &w.interface;
    while (now() < until) {
        var all_ended = true;
        for (watched.items, seen) |*r, *k| {
            _ = try r.update();
            const name = std.fs.path.stem(r.path);
            for (r.lines.items[k.*..]) |l| {
                const say = switch (l.kind) {
                    .failure, .held => true,
                    .supervisor => std.mem.startsWith(u8, l.text, "== stall") or std.mem.startsWith(u8, l.text, "== timeout") or std.mem.startsWith(u8, l.text, "== end"),
                    else => false,
                };
                if (say) try out.print("{s} {d:.1}s: {s}\n", .{ name, l.t, l.text[0..@min(l.text.len, 300)] });
            }
            k.* = r.lines.items.len;
            if (r.running()) all_ended = false;
        }
        if (all_ended) return 0;
        sleepMs(300);
    }
    try out.print("still running after {d} s\n", .{o.cap_s});
    return 124;
}

// ── reading runs (lib/runs) ──

fn load(gpa: std.mem.Allocator, log: []const u8) !runs.Run {
    var r = try runs.Run.init(gpa, log);
    _ = try r.update();
    return r;
}

fn sleepMs(ms: u32) void {
    var ts: linux.timespec = .{ .sec = 0, .nsec = @as(isize, ms) * std.time.ns_per_ms };
    _ = linux.nanosleep(&ts, null);
}

fn statusLine(r: *const runs.Run) void {
    std.debug.print("── {s}: {t} · {d:.1} s", .{ r.command, r.state, r.elapsed });
    if (r.test_total > 0) std.debug.print(" · test {d}/{d}", .{ r.test_at, r.test_total });
    std.debug.print(" · {d} failure line(s) · {d} stall(s)", .{ r.failures, r.stalls });
    if (r.code) |c| std.debug.print(" · code {d}", .{c});
    std.debug.print(" ── {s}\n", .{r.path});
}

fn printLine(l: runs.Line) void {
    const mark: []const u8 = switch (l.kind) {
        .failure, .detail => "✗ ",
        .supervisor => "▶ ",
        .held => "⏸ ",
        else => "  ",
    };
    if (l.stage) |k| std.debug.print("{d:>7.2} {s}[{d}] {s}\n", .{ l.t, mark, k, l.text[0..@min(l.text.len, 400)] }) else std.debug.print("{d:>7.2} {s}{s}\n", .{ l.t, mark, l.text[0..@min(l.text.len, 400)] });
}

/// Block until the run ends (at most `cap_s`), then its summary.
fn waitFor(gpa: std.mem.Allocator, log: []const u8, cap_s: i64) !u8 {
    var r = try runs.Run.init(gpa, log);
    defer r.deinit();
    const until = now() + cap_s * std.time.ns_per_s;
    while (now() < until) {
        _ = try r.update();
        if (!r.running()) break;
        sleepMs(250);
    }
    summary(&r);
    return if (r.running()) 124 else r.code orelse 0;
}

/// Every line as it arrives, until the run ends (at most `cap_s`): what tail -f
/// shows, ending with the run.
fn follow(gpa: std.mem.Allocator, log: []const u8, cap_s: i64, from_start: bool) !u8 {
    var r = try runs.Run.init(gpa, log);
    defer r.deinit();
    _ = try r.update();
    var shown: usize = if (from_start) 0 else r.lines.items.len -| 10;
    const until = now() + cap_s * std.time.ns_per_s;
    while (true) {
        for (r.lines.items[shown..]) |l| printLine(l);
        shown = r.lines.items.len;
        if (!r.running() or now() >= until) break;
        sleepMs(200);
        _ = try r.update();
    }
    statusLine(&r);
    return if (r.running()) 124 else r.code orelse 0;
}

/// The status, every failure with the stack frames after it, the last lines.
fn summary(r: *const runs.Run) void {
    statusLine(r);
    var after: usize = 0;
    var printed: usize = 0;
    for (r.lines.items) |l| {
        const keep = l.kind == .failure or l.kind == .supervisor or l.kind == .held or (after > 0 and l.kind == .frame);
        if (l.kind == .failure or (l.kind == .supervisor and std.mem.indexOf(u8, l.text, "stall") != null)) after = 12;
        if (keep and printed < 120) {
            printLine(l);
            printed += 1;
        }
        after -|= 1;
    }
    std.debug.print("── last lines ──\n", .{});
    for (r.lines.items[r.lines.items.len -| 12 ..]) |l| printLine(l);
}

const Query = struct { grep: ?[]const u8 = null, around: usize = 0, last: ?usize = null, failures: bool = false };

/// A run's lines, asked for: matching a pattern (with context), the last N, or
/// the failures; the status first.
fn show(gpa: std.mem.Allocator, log: []const u8, q: Query) !u8 {
    var r = try load(gpa, log);
    defer r.deinit();
    if (q.grep == null and q.last == null and !q.failures) {
        summary(&r);
        return 0;
    }
    statusLine(&r);
    const ls = r.lines.items;
    if (q.failures) {
        for (ls, 0..) |l, k| if (l.kind == .failure) {
            const end = @min(ls.len, k + 1 + @max(q.around, 12));
            for (ls[k..end]) |x| if (x.kind == .failure or x.kind == .detail or x.kind == .frame or x.kind == .output) printLine(x);
            std.debug.print("  ·\n", .{});
        };
    }
    if (q.grep) |pat| {
        var last_end: usize = 0;
        for (ls, 0..) |l, k| if (std.mem.indexOf(u8, l.text, pat) != null) {
            const a = @max(last_end, k -| q.around);
            const b = @min(ls.len, k + q.around + 1);
            if (a > last_end and last_end != 0) std.debug.print("  ·\n", .{});
            for (ls[a..b]) |x| printLine(x);
            last_end = b;
        };
    }
    if (q.last) |n| for (ls[ls.len -| n ..]) |l| printLine(l);
    return 0;
}

// ── syscalls ──

fn now() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn fork() !usize {
    const r = linux.fork();
    if (linux.errno(r) != .SUCCESS) return error.Fork;
    return r;
}

fn open(path: [*:0]const u8, flags: linux.O) !i32 {
    const r = linux.open(path, flags, 0o644);
    if (linux.errno(r) != .SUCCESS) return error.Open;
    return @intCast(r);
}

fn nullStdio() void {
    const fd = open("/dev/null", .{ .ACCMODE = .RDWR }) catch return;
    _ = linux.dup2(fd, 0);
    _ = linux.dup2(fd, 1);
    _ = linux.dup2(fd, 2);
}

fn writeAll(fd: i32, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = linux.write(fd, bytes[off..].ptr, bytes.len - off);
        if (linux.errno(n) != .SUCCESS or n == 0) return;
        off += n;
    }
}
