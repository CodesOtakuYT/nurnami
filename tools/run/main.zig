//! nurnami-run — run a command so that it can never hang its caller.
//!
//!   nurnami-run [options] <log> -- <command> [args...] ['|' <command> ...]
//!   nurnami-run --wait <log> [--cap S]
//!
//! The command runs in its own systemd scope (a cgroup) and process group with
//! stdin closed, away from the desktop (WAYLAND_DISPLAY unset, PipeWire
//! unreachable, pagers and editors off). Every line it prints goes into <log>,
//! stamped with seconds since start.
//!
//!   * stall: no output for --stall S (default 20) → SIGSEGV to the command, so a
//!     Zig program's handler prints the stuck thread's stack into the log;
//!     --grace S (default 3) later everything in the run's scope is killed —
//!     again every second until it's empty. If its output pipe is still held
//!     open 5 s after the kill (a process that escaped the scope), the pipes
//!     are closed and the run ends anyway.
//!   * timeout: --timeout S (default 600) for the whole run, time queued for
//!     room included; handled the same.
//!   * --detach: return at once; `--wait <log>` later blocks (at most --cap S)
//!     until the run ends and prints its summary.
//!   * a log name belongs to one live run: starting a second one under the
//!     name of a run still going is refused.
//!
//! The summary: every line that matters (failures, panics, stalls, error lines,
//! test totals), the last lines of output, how it ended. The last log line is
//! always "== end: …". `--wait` / `--follow` exit with runs.State.exitCode.
//!
//! Before it starts, the build cache is kept under its limit (runs.cache).
const std = @import("std");
const sys = @import("sys");
const runs = @import("runs");
const sysmon = @import("sysmon");
const sched = @import("sched");
const linux = std.os.linux;

const Args = struct {
    pub const about =
        \\nurnami-run — run a command so that it can never hang its caller
        \\  nurnami-run [options] <log> -- <command> [args...] ['|' <command> ...]
        \\  nurnami-run --wait | --follow | --show | --kill | --retry <log>
        \\  nurnami-run --list | --reap [--yes] | --events [<log>...]
        \\<log>: a path, or a name (a run in $XDG_STATE_HOME/nurnami/runs)
    ;
    pub const positional = .{"logs"};
    pub const after_dashes = "command";
    pub const help = .{
        .logs = "the run's log (--events: any number)",
        .stall = "no output for this long (s): stack traces, then the kill",
        .timeout = "the whole run at most (s), queued time included",
        .grace = "from the stack traces to the kill (s)",
        .cap = "--wait / --follow / --events: return after this long (s)",
        .detach = "return at once (the run goes on)",
        .gui = "an app with a window (keeps the display and sound; no stall limit)",
        .needs = "what it reserves: gpu=MB,cpu=CORES,mem=MB (admitted when it fits)",
        .wait = "block until the run ends, then its summary",
        .follow = "every line as it arrives, until the run ends",
        .from_start = "--follow: from the first line",
        .show = "the run's summary, or the lines asked for",
        .failures = "--show: every failure with what follows it",
        .grep = "--show: lines matching",
        .around = "--show --grep: lines of context",
        .last = "--show: the last N lines",
        .list = "every run: state, elapsed, quiet time",
        .kill = "stop a run (its whole scope)",
        .reap = "processes of this repository's builds no run owns",
        .yes = "--reap: kill them",
        .retry = "start a run again as it was first started (detached)",
        .events = "failures, stalls, ends of the named runs (none: those running), one line each",
    };
    logs: sys.cli.Names(32) = .{},
    command: []const [:0]const u8 = &.{},
    stall: u32 = 20,
    timeout: u32 = 600,
    grace: u32 = 3,
    cap: u32 = 600,
    detach: bool = false,
    gui: bool = false,
    needs: ?[:0]const u8 = null,
    wait: bool = false,
    follow: bool = false,
    from_start: bool = false,
    show: bool = false,
    failures: bool = false,
    grep: ?[:0]const u8 = null,
    around: usize = 0,
    last: ?usize = null,
    list: bool = false,
    kill: bool = false,
    reap: bool = false,
    yes: bool = false,
    retry: bool = false,
    events: bool = false,
};

/// How a run is supervised (from the arguments).
const Limits = struct {
    stall_s: i64,
    timeout_s: i64,
    grace_s: i64,
    gui: bool,
    needs: runs.Needs,
};

/// Ended runs kept in the runs directory (older ones are deleted).
const keep_runs = 200;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const a = sys.cli.parse(Args, argv) orelse return sys.cli.exitCode();
    const modes = [_]bool{ a.wait, a.follow, a.show, a.list, a.kill, a.reap, a.retry, a.events };
    var n_modes: usize = 0;
    for (modes) |m| n_modes += @intFromBool(m);
    if (n_modes > 1) return usageError("--wait, --follow, --show, --list, --kill, --reap, --retry and --events are one at a time");
    const dir = try runs.dir(arena, init.environ_map);
    if (a.list) return listRuns(arena, init.io, dir);
    if (a.reap) return reap(arena, init.io, dir, a.yes);
    if (a.events) return events(arena, init.io, dir, a.logs.slice(), a.cap);
    const logs = a.logs.slice();
    if (logs.len != 1) return usageError("one <log>");
    const log_path = try logPath(arena, dir, logs[0]);
    if (a.wait) return waitFor(arena, log_path, a.cap);
    if (a.follow) return follow(arena, log_path, a.cap, a.from_start);
    if (a.show) return show(arena, log_path, .{ .grep = a.grep, .around = a.around, .last = a.last, .failures = a.failures });
    if (a.kill) return killRun(arena, log_path);
    if (a.retry) return retry(arena, log_path);
    if (a.command.len == 0) return usageError("a command to run, after --");
    const limits: Limits = .{
        .stall_s = if (a.gui) std.math.maxInt(i32) else a.stall,
        .timeout_s = if (a.gui) std.math.maxInt(i32) else a.timeout,
        .grace_s = a.grace,
        .gui = a.gui,
        .needs = if (a.needs) |t| runs.Needs.parse(t) catch return usageError("--needs: gpu=MB,cpu=CORES,mem=MB") else .{},
    };
    return start(arena, init, dir, log_path, a, limits);
}

fn usageError(why: []const u8) u8 {
    std.debug.print("nurnami-run: {s} (nurnami-run --help)\n", .{why});
    return 2;
}

/// A bare name is a run in the runs directory (where the dashboard looks).
fn logPath(arena: std.mem.Allocator, dir: []const u8, log: []const u8) ![:0]const u8 {
    if (std.mem.indexOfScalar(u8, log, '/') != null) return arena.dupeSentinel(u8, log, 0);
    try mkdirs(arena, dir);
    return std.fmt.allocPrintSentinel(arena, "{s}/{s}{s}", .{ dir, log, if (std.mem.endsWith(u8, log, ".log")) "" else ".log" }, 0);
}

fn mkdirs(arena: std.mem.Allocator, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |up| try mkdirs(arena, up);
    _ = linux.mkdir(try arena.dupeSentinel(u8, path, 0), 0o755);
}

/// Start a run: the cache under its limit, the log (refused while a live run
/// owns it), how it was started (for --retry), then supervise it — here, or
/// detached.
fn start(arena: std.mem.Allocator, init: std.process.Init, dir: []const u8, log_path: [:0]const u8, a: Args, limits: Limits) !u8 {
    var cmdline: std.ArrayList([]const u8) = .empty;
    for (a.command) |x| try cmdline.append(arena, x);
    try keepCacheUnder(arena, init, cmdline.items);

    // One live run per log.
    {
        var r = try runs.Run.init(arena, log_path);
        defer r.deinit();
        if (try r.update() and r.running()) {
            std.debug.print("nurnami-run: {s} is still running (supervisor {?d}): stop it (--kill) or use another name\n", .{ std.fs.path.stem(log_path), r.supervisor });
            return 2;
        }
    }
    runs.prune(arena, init.io, dir, keep_runs) catch {};

    // The log, fresh (a new file: readers of the old one see it replaced),
    // appended to by everyone writing it.
    _ = linux.unlink(log_path);
    const lfd = try open(log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .APPEND = true, .CLOEXEC = true });
    try saveArgs(arena, log_path, a);

    var o: Supervised = .{ .io = init.io, .dir = dir, .log_path = log_path, .limits = limits };
    if (a.detach) {
        // Detached: a grandchild in its own session supervises; we return.
        const pid = try fork();
        if (pid != 0) {
            var st: i32 = 0;
            _ = linux.wait4(@intCast(pid), &st, 0, null);
            const name = a.logs.slice()[0];
            std.debug.print("running: {s}\n  follow: nurnami-run --follow {s}\n  query:  nurnami-run --show {s} [--failures] [--grep P --around N] [--last N]\n", .{ log_path, name, name });
            return 0;
        }
        _ = linux.setsid();
        if (try fork() != 0) linux.exit(0);
        nullStdio();
        o.detached = true;
        const code = supervise(arena, init.environ_map, lfd, a.command, &o) catch 125;
        linux.exit(code);
    }
    const code = try supervise(arena, init.environ_map, lfd, a.command, &o);
    _ = linux.close(lfd);
    var r = try load(arena, log_path);
    summary(&r);
    return code;
}

/// The build cache of the project the command builds, under its limit.
fn keepCacheUnder(arena: std.mem.Allocator, init: std.process.Init, cmdline: []const []const u8) !void {
    const limit = runs.cache.limit(init.environ_map) catch {
        std.debug.print("nurnami-run: NURNAMI_CACHE_LIMIT_GB must be a whole number of GiB (0: no limit), not '{s}'\n", .{init.environ_map.get("NURNAMI_CACHE_LIMIT_GB").?});
        return error.BadCacheLimit;
    };
    if (limit == 0) return;
    var cwd_buf: [4096]u8 = undefined;
    const n = linux.getcwd(&cwd_buf, cwd_buf.len);
    if (linux.errno(n) != .SUCCESS) return;
    const cwd = std.mem.sliceTo(&cwd_buf, 0);
    const cache = try runs.cache.locate(arena, init.environ_map, cwd, runs.cache.cacheDirArg(cmdline)) orelse return;
    const outcome = try runs.cache.keepUnder(arena, init.io, cache, limit);
    var b: [1024]u8 = undefined;
    if (runs.cache.describe(&b, cache, limit, outcome)) |line| std.debug.print("{s}\n", .{line});
}

/// How the run was started, for --retry: its options and command, NUL-separated
/// (the log as its full path; --detach left out: a retry is detached anyway).
fn saveArgs(arena: std.mem.Allocator, log_path: []const u8, a: Args) !void {
    var out: std.ArrayList(u8) = .empty;
    const w = struct {
        fn arg(list: *std.ArrayList(u8), al: std.mem.Allocator, s: []const u8) !void {
            try list.appendSlice(al, s);
            try list.append(al, 0);
        }
    }.arg;
    var nb: [32]u8 = undefined;
    try w(&out, arena, "--stall");
    try w(&out, arena, std.fmt.bufPrint(&nb, "{d}", .{a.stall}) catch unreachable);
    try w(&out, arena, "--timeout");
    try w(&out, arena, std.fmt.bufPrint(&nb, "{d}", .{a.timeout}) catch unreachable);
    try w(&out, arena, "--grace");
    try w(&out, arena, std.fmt.bufPrint(&nb, "{d}", .{a.grace}) catch unreachable);
    if (a.gui) try w(&out, arena, "--gui");
    if (a.needs) |nd| {
        try w(&out, arena, "--needs");
        try w(&out, arena, nd);
    }
    try w(&out, arena, log_path);
    try w(&out, arena, "--");
    for (a.command) |x| try w(&out, arena, x);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}.args", .{log_path}, 0);
    const fd = try open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true });
    defer _ = linux.close(fd);
    writeAll(fd, out.items);
}

// ── supervising ──

/// What the supervisor knows of its run beside the command.
const Supervised = struct {
    io: std.Io,
    dir: []const u8,
    log_path: [:0]const u8,
    limits: Limits,
    detached: bool = false,
};

/// One stage of the pipeline: its process, its output (read by us), its input
/// (written by us from the previous stage's output — every byte seen).
const Stage = struct {
    argv: []const ?[*:0]const u8,
    candidates: []const [*:0]const u8,
    pid: i32 = 0,
    out: i32 = -1,
    in: i32 = -1,
    /// Bytes from the previous stage not yet taken by this one (bounded: the
    /// previous stage isn't read while this holds `max_pending`).
    pending: std.ArrayList(u8) = .empty,
    /// Its output ended (and the previous one's: close our input once drained).
    out_open: bool = true,
    prev_done: bool = false,
    status: ?u32 = null,
    log: Out,
};

const max_pending = 1 << 20;
/// After the kill: how long the output may stay open (held by a process that
/// escaped the scope) before the run ends without it, and how often the kill
/// is repeated meanwhile.
const eof_grace_ns = 5 * std.time.ns_per_s;
const rekill_ns = std.time.ns_per_s;

/// Where the supervisor is with its run: every transition in `step`.
const Phase = union(enum) {
    /// Going; watched for stalls and the timeout.
    running,
    /// Stalled or timed out: SIGSEGV sent (stack traces), the kill at `kill_at`.
    stacks: struct { kill_at: i64 },
    /// Killed (the scope, the group); repeated every second until the output
    /// ends, given up at `give_up_at`.
    killed: struct { again_at: i64, give_up_at: i64 },
};

fn supervise(arena: std.mem.Allocator, map: *const std.process.Environ.Map, lfd: i32, cmd: []const [:0]const u8, o: *const Supervised) !u8 {
    const gpa = std.heap.c_allocator; // pipeline buffers grow and shrink
    const env = try childEnv(arena, map, o.limits.gui);
    // The stages: the command line split at "|" arguments.
    var stages: std.ArrayList(Stage) = .empty;
    const start_ns = now();
    {
        var first: usize = 0;
        for (0..cmd.len + 1) |k| {
            if (k < cmd.len and !std.mem.eql(u8, cmd[k], "|")) continue;
            if (k == first) return error.EmptyStage;
            const sa = try arena.alloc(?[*:0]const u8, k - first + 1);
            for (cmd[first..k], sa[0 .. k - first]) |x, *y| y.* = x.ptr;
            sa[k - first] = null;
            try stages.append(arena, .{ .argv = sa, .candidates = try candidatesFor(arena, map, sa[0].?), .log = .{ .fd = lfd, .start = start_ns } });
            first = k + 1;
        }
    }
    const many = stages.items.len > 1;
    var head: Out = .{ .fd = lfd, .start = start_ns };
    head.note("== supervisor: {d} start {d}", .{ linux.getpid(), runs.startTime(linux.getpid()) orelse 0 });
    for (stages.items, 0..) |*st, k| {
        if (many) st.log.tag = @intCast(k);
        var line: std.ArrayList(u8) = .empty;
        for (st.argv) |x| if (x) |y| {
            if (line.items.len > 0) try line.append(arena, ' ');
            try line.appendSlice(arena, std.mem.span(y));
        };
        if (many) head.note("== stage {d}: {s}", .{ k, line.items }) else head.note("== run: {s}", .{line.items});
    }
    const deadline = start_ns + o.limits.timeout_s * std.time.ns_per_s;
    // Room: wait (queued) until what it reserves fits beside the runs going.
    var needs = o.limits.needs;
    if (needs.any()) {
        var why: []const u8 = "";
        needs = sched.reservation(arena, o.io, o.dir, o.log_path, o.limits.needs, &why) catch |e| switch (e) {
            error.Impossible => {
                head.note("== end: refused: --needs asks for {s}, code 2", .{why});
                return 2;
            },
            else => return e,
        };
        // What it reserves (others count this), not merely what it declared.
        head.note("== needs: gpu={d:.0},cpu={d},mem={d:.0}", .{ needs.gpu_mb, needs.cpu, needs.mem_mb });
        sched.admit(arena, o.io, o.dir, o.log_path, needs, deadline, &head, struct {
            fn wait(h: *Out, w: []const u8) void {
                h.note("== queued: waiting for {s}", .{w});
            }
        }.wait, struct {
            fn go(h: *Out) void {
                h.note("== admitted", .{});
            }
        }.go) catch |e| switch (e) {
            error.Timeout => {
                head.note("== timeout: queued for {d} s", .{o.limits.timeout_s});
                head.note("== end: timed out while queued, code 124, {d:.1} s, 0 stall(s)", .{secondsSince(start_ns)});
                return 124;
            },
            else => return e,
        };
    }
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
            // Our start code ignores SIGPIPE, and an ignored signal stays
            // ignored across exec: the command gets the default back (a
            // pipeline's writer dies when its reader goes, as in a shell).
            const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
            _ = linux.sigaction(linux.SIG.PIPE, &dfl, null);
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
    const scope = sched.startScope(arena, std.fs.path.stem(o.log_path), pids.items, needs) catch |e| {
        head.note("== end: no systemd scope ({t}), code 125", .{e});
        _ = linux.kill(-pgid, linux.SIG.KILL);
        return 125;
    };
    head.note("== cgroup: {s}", .{scope.cgroup});
    for (pids.items) |p| _ = linux.kill(p, linux.SIG.CONT);

    var last_output = now();
    // What the run uses at most (sampled; recorded at the end — admission
    // learns from it).
    var monitor = sysmon.Monitor.init();
    var peak: runs.Needs = .{};
    var sampled_at: i64 = 0;
    var stalls: u32 = 0;
    var phase: Phase = .running;
    var why: []const u8 = "exited";
    var buf: [16384]u8 = undefined;
    const n_st = stages.items.len;
    while (true) {
        const t = now();
        if (t - sampled_at > 500 * std.time.ns_per_ms) {
            sampled_at = t;
            const u = monitor.sample(scope.cgroup);
            peak = peak.max(.{ .gpu_mb = u.get(.gpu_memory) / 1e6, .cpu = u.get(.cpu) / 100, .mem_mb = u.get(.memory) / 1e6 });
        }
        // The phase: stalls and the timeout, then the kill, repeated, then
        // giving up on an output held open.
        switch (phase) {
            .running => {
                const timed_out = t >= deadline;
                if (timed_out or t - last_output > o.limits.stall_s * std.time.ns_per_s) {
                    stalls += 1;
                    if (timed_out)
                        head.note("== timeout: still running after {d} s — SIGSEGV for a stack trace", .{o.limits.timeout_s})
                    else
                        head.note("== stall: no output for {d} s — SIGSEGV for a stack trace", .{@divTrunc(t - last_output, std.time.ns_per_s)});
                    why = if (timed_out) "timed out" else "stalled";
                    for (stages.items) |st| if (st.status == null) {
                        _ = linux.kill(st.pid, linux.SIG.SEGV);
                    };
                    phase = .{ .stacks = .{ .kill_at = t + o.limits.grace_s * std.time.ns_per_s } };
                }
            },
            .stacks => |s| if (t >= s.kill_at) {
                head.note("== killing the run (its scope and group)", .{});
                killAll(scope.cgroup, pgid);
                phase = .{ .killed = .{ .again_at = t + rekill_ns, .give_up_at = t + eof_grace_ns } };
            },
            .killed => |*s| if (t >= s.give_up_at) {
                head.note("== end of waiting: the output is held open by a process that escaped the run; closing it", .{});
                for (stages.items) |*st| if (st.out_open) {
                    st.out_open = false;
                    st.log.flushLine();
                    _ = linux.close(st.out);
                };
                break;
            } else if (t >= s.again_at) {
                killAll(scope.cgroup, pgid);
                s.again_at = t + rekill_ns;
            },
        }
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
        // Output from every stage (unless the next one is still full of it);
        // input to every stage waiting for it.
        var pfds: [32]linux.pollfd = undefined;
        var who: [32]struct { k: usize, out: bool } = undefined;
        var np: usize = 0;
        for (stages.items, 0..) |st, k| {
            const next_full = k + 1 < n_st and stages.items[k + 1].pending.items.len >= max_pending;
            if (st.out_open and !next_full and np < pfds.len) {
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
            sleepMs(100);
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
                    if (w.k + 1 < n_st) try stages.items[w.k + 1].pending.appendSlice(gpa, buf[0..n]);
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
                    if (st.pending.items.len == 0) st.pending.clearAndFree(gpa);
                } else if (linux.errno(n) != .AGAIN) {
                    st.pending.clearAndFree(gpa); // it stopped reading
                }
            }
        }
        // A stage's input ends once the previous output ended and all of it went in.
        for (stages.items) |*st| if (st.in >= 0 and st.prev_done and st.pending.items.len == 0) {
            _ = linux.close(st.in);
            st.in = -1;
        };
    }
    for (stages.items) |*st| st.pending.deinit(gpa);
    // What it used at most: the scope's own memory peak (each page once).
    if (sysmon.memoryPeak(scope.cgroup)) |m| peak.mem_mb = @as(f64, @floatFromInt(m)) / 1e6;
    head.note("== peak: gpu={d:.0},cpu={d:.1},mem={d:.0}", .{ peak.gpu_mb, peak.cpu, peak.mem_mb });
    // Held to its limits? (the kernel says so in the scope's events)
    if (sched.oomKills(scope.cgroup) > 0) why = "killed at its memory limit";
    // Whatever the commands left running goes too: everything in the scope
    // (even what left the group).
    killAll(scope.cgroup, pgid);
    // The pipeline's code: the first stage that failed, else the last's. A
    // stage never reaped (given up on) counts as killed.
    var code: u8 = 0;
    var codes: std.ArrayList(u8) = .empty;
    for (stages.items) |*st| {
        if (st.status == null) {
            var ws: i32 = 0;
            if (linux.wait4(st.pid, &ws, 0, null) == st.pid) st.status = @bitCast(ws);
        }
        const c: u8 = if (st.status) |s_| (if (linux.W.IFEXITED(s_)) linux.W.EXITSTATUS(s_) else 128 + @as(u8, @intCast(@backingInt(linux.W.TERMSIG(s_))))) else 137;
        if (c != 0 and code == 0) code = c;
        if (codes.items.len > 0) try codes.append(arena, ',');
        try codes.print(arena, "{d}", .{c});
        if (st.status) |s_| if (linux.W.IFSIGNALED(s_) and std.mem.eql(u8, why, "exited")) {
            why = "killed by a signal";
        };
    }
    if (many) head.note("== end: {s}, code {d}, {d:.1} s, {d} stall(s), stage codes {s}", .{ why, code, secondsSince(start_ns), stalls, codes.items }) else head.note("== end: {s}, code {d}, {d:.1} s, {d} stall(s)", .{ why, code, secondsSince(start_ns), stalls });
    return code;
}

/// Everything of the run: its scope (every process, even ones that left the
/// group), and the group (in case the scope's kill can't be written).
fn killAll(cgroup: []const u8, pgid: i32) void {
    _ = sched.kill(cgroup);
    _ = linux.kill(-pgid, linux.SIG.KILL);
}

fn secondsSince(t: i64) f64 {
    return @as(f64, @floatFromInt(now() - t)) / 1e9;
}

/// Where a command may be: as given, else along PATH (resolved before forking).
fn candidatesFor(arena: std.mem.Allocator, map: *const std.process.Environ.Map, cmd: [*:0]const u8) ![]const [*:0]const u8 {
    var cands: std.ArrayList([*:0]const u8) = .empty;
    const name = std.mem.span(cmd);
    try cands.append(arena, cmd);
    if (std.mem.indexOfScalar(u8, name, '/') == null) {
        var it = std.mem.tokenizeScalar(u8, map.get("PATH") orelse "/usr/bin:/bin", ':');
        while (it.next()) |d| try cands.append(arena, (try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ d, name }, 0)).ptr);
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
    /// The line went past `line`: the rest of it is dropped, and said so.
    cut: bool = false,

    fn feed(o: *Out, bytes: []const u8) void {
        for (bytes) |b| {
            if (b == '\n') {
                o.flushLine();
            } else if (o.len < o.line.len) {
                o.line[o.len] = b;
                o.len += 1;
            } else o.cut = true;
        }
    }

    fn flushLine(o: *Out) void {
        if (o.len == 0) return;
        if (o.cut) {
            const mark = " …[line cut at 8 KiB]";
            @memcpy(o.line[o.line.len - mark.len ..], mark);
        }
        o.write(o.line[0..o.len]);
        o.len = 0;
        o.cut = false;
    }

    fn write(o: *Out, text: []const u8) void {
        // One write per line (the log is appended to: lines never interleave).
        var b: [8192 + 64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&b);
        w.print("{d:>7.2} ", .{@as(f64, @floatFromInt(now() - o.start)) / 1e9}) catch {};
        if (o.tag) |k| w.print("[{d}] ", .{k}) catch {};
        w.writeAll(text[0..@min(text.len, b.len - w.end - 1)]) catch {};
        w.writeAll("\n") catch {};
        writeAll(o.fd, w.buffered());
    }

    /// A supervisor line; one too long for its buffer is cut, and says so.
    fn note(o: *Out, comptime f: []const u8, args: anytype) void {
        o.flushLine();
        var b: [4096]u8 = undefined;
        const mark = " …";
        const text = std.fmt.bufPrint(&b, f, args) catch blk: {
            var w: std.Io.Writer = .fixed(b[0 .. b.len - mark.len]);
            w.print(f, args) catch {};
            @memcpy(b[w.end..][0..mark.len], mark);
            break :blk b[0 .. w.end + mark.len];
        };
        o.write(text);
    }
};

// ── managing runs ──

/// Every run: name, state, elapsed, quiet time, its process group.
/// (stdout: it's for scripts too — name state elapsed …)
fn listRuns(arena: std.mem.Allocator, io: std.Io, d: []const u8) !u8 {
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

/// Stop a run: everything in its scope (cgroup.kill) — by the scope the run
/// recorded, never by a name pattern. A queued run: its supervisor goes, then
/// whatever it started in between (it may have been admitted meanwhile).
fn killRun(arena: std.mem.Allocator, log: []const u8) !u8 {
    const name = std.fs.path.stem(log);
    var r = try load(arena, log);
    if (r.state == .queued) {
        if (r.supervisor) |sp| {
            _ = linux.kill(sp, linux.SIG.TERM);
            var w: u32 = 0;
            while (r.supervised() and w < 50) : (w += 1) sleepMs(100);
        }
        r = try load(arena, log);
        if (r.state == .queued or r.state == .lost) {
            // Admitted in between: its processes, stopped or running.
            if (r.cgroup) |cg| _ = sched.kill(cg);
            if (r.pid) |pg| _ = linux.kill(-pg, linux.SIG.KILL);
            const lr = linux.open((try arena.dupeSentinel(u8, log, 0)).ptr, .{ .ACCMODE = .WRONLY, .APPEND = true }, 0);
            if (linux.errno(lr) == .SUCCESS) {
                const fd: i32 = @intCast(lr);
                writeAll(fd, "   0.00 == end: cancelled while queued, code 130, 0.0 s, 0 stall(s)\n");
                _ = linux.close(fd);
            }
            std.debug.print("{s}: cancelled (was queued)\n", .{name});
            return 0;
        }
    }
    const cg = r.cgroup orelse {
        std.debug.print("{s}: no scope recorded: nothing it started is running\n", .{name});
        return if (r.running()) 1 else 0;
    };
    if (!sched.populated(cg)) {
        std.debug.print("{s}: nothing running\n", .{name});
        return 0;
    }
    _ = sched.kill(cg);
    // Killed processes can take a moment to go (a GPU driver's teardown).
    var w: u32 = 0;
    while (sched.populated(cg) and w < 50) : (w += 1) sleepMs(100);
    const left = sched.populated(cg);
    std.debug.print("{s}: scope {s}\n", .{ name, if (left) "still has processes" else "emptied" });
    return if (left) 1 else 0;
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
    // Every saved argument as it was (empty ones too: "" is an argument).
    var it = std.mem.splitScalar(u8, bytes.items, 0);
    while (it.next()) |x| {
        if (it.index == null and x.len == 0) break; // after the last NUL
        try argv.append(arena, (try arena.dupeSentinel(u8, x, 0)).ptr);
    }
    try argv.append(arena, null);
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    _ = linux.execve("/proc/self/exe", @ptrCast(argv.items.ptr), envp);
    return 127;
}

/// Processes left behind by runs whose supervisor is gone: test binaries and
/// build programs running from this repository's cache, and this repository's
/// zig-out programs inside a run's scope — none of them in a live run's scope.
/// Programs the user started by hand (a zig-out app outside any run) are
/// never touched. Listed; killed with --yes.
fn reap(arena: std.mem.Allocator, io: std.Io, d: []const u8, yes: bool) !u8 {
    var cwd_buf: [4096]u8 = undefined;
    const cwd_n = linux.getcwd(&cwd_buf, cwd_buf.len);
    if (linux.errno(cwd_n) != .SUCCESS) return 1;
    const root = std.mem.sliceTo(&cwd_buf, 0);
    const cache = try std.fmt.allocPrint(arena, "{s}/.zig-cache/", .{root});
    const out = try std.fmt.allocPrint(arena, "{s}/zig-out/", .{root});
    // The scopes of live runs.
    var owned: std.ArrayList([]const u8) = .empty;
    for (try runs.list(arena, io, d)) |p| {
        const r = try load(arena, p);
        if (r.running()) if (r.cgroup) |cg| try owned.append(arena, cg);
    }
    const me = linux.getpid();
    var found: usize = 0;
    const pfd_r = linux.open("/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(pfd_r) != .SUCCESS) return 1;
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
            const raw = eb[0..en];
            const exe = if (std.mem.endsWith(u8, raw, " (deleted)")) raw[0 .. raw.len - " (deleted)".len] else raw;
            const in_cache = std.mem.startsWith(u8, exe, cache);
            if (!in_cache and !std.mem.startsWith(u8, exe, out)) continue;
            // A run's supervisor belongs to its run.
            if (std.mem.eql(u8, std.fs.path.basename(exe), "nurnami-run")) continue;
            const cg = sysmon.cgroupOf(arena, pid) orelse continue;
            const in_scope = std.mem.indexOf(u8, cg, "/nurnami-") != null and std.mem.endsWith(u8, cg, ".scope");
            if (!in_cache and !in_scope) continue; // the user's own program
            const is_owned = for (owned.items) |o| {
                if (std.mem.eql(u8, o, cg)) break true;
            } else false;
            if (is_owned) continue;
            found += 1;
            std.debug.print("{s} pid {d}: {s}\n", .{ if (yes) "killing" else "orphan", pid, exe[root.len + 1 ..] });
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
fn events(arena: std.mem.Allocator, io: std.Io, d: []const u8, named: []const [:0]const u8, cap_s: u32) !u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (named) |x| try names.append(arena, x);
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
    const until = now() + @as(i64, cap_s) * std.time.ns_per_s;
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
    try out.print("still running after {d} s\n", .{cap_s});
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
fn waitFor(gpa: std.mem.Allocator, log: []const u8, cap_s: u32) !u8 {
    var r = try runs.Run.init(gpa, log);
    defer r.deinit();
    const until = now() + @as(i64, cap_s) * std.time.ns_per_s;
    while (now() < until) {
        _ = try r.update();
        if (!r.running()) break;
        sleepMs(250);
    }
    summary(&r);
    return r.state.exitCode(r.code);
}

/// Every line as it arrives, until the run ends (at most `cap_s`): what tail -f
/// shows, ending with the run.
fn follow(gpa: std.mem.Allocator, log: []const u8, cap_s: u32, from_start: bool) !u8 {
    var r = try runs.Run.init(gpa, log);
    defer r.deinit();
    _ = try r.update();
    var shown: usize = if (from_start) 0 else r.lines.items.len -| 10;
    const until = now() + @as(i64, cap_s) * std.time.ns_per_s;
    while (true) {
        for (r.lines.items[shown..]) |l| printLine(l);
        shown = r.lines.items.len;
        if (!r.running() or now() >= until) break;
        sleepMs(200);
        _ = try r.update();
    }
    statusLine(&r);
    return r.state.exitCode(r.code);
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
    for (r.lines.items[r.lines.items.len -| 12..]) |l| printLine(l);
}

const Query = struct { grep: ?[]const u8 = null, around: usize = 0, last: ?usize = null, failures: bool = false };

test "pipeline buffers and long lines: supervisor notes are cut, not lost" {
    var fds: [2]i32 = undefined;
    _ = linux.pipe2(&fds, .{ .CLOEXEC = true });
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    var o: Out = .{ .fd = fds[1], .start = now() };
    const long: [5000]u8 = @splat('x');
    o.note("== run: {s}", .{&long});
    var b: [8192]u8 = undefined;
    const n = linux.read(fds[0], &b, b.len);
    const line = b[0..n];
    try std.testing.expect(std.mem.indexOf(u8, line, "== run: xxx") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, " …\n"));
}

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
    if (q.last) |n| for (ls[ls.len -| n..]) |l| printLine(l);
    return 0;
}

// ── syscalls ──

fn now() i64 {
    return sys.time.realNs();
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
