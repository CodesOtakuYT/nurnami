# Review: lib/sys, lib/sched, lib/runs, lib/sysmon, lib/rundash, lib/dbus, lib/portal, tools/, build.zig

Read-only review at bef1083. Every finding below was checked against the code. Where I ran
something to check it, I say so.

Counts: **1 critical, 11 major, 27 minor.**

---

## The trimCache size question ("3177 MB for a ~2.1 GB tree")

I re-ran trimCache's exact accounting loop as a scratch program on the current tree: the same
`o.iterate()`, then `sub.walk()`, then `statFile().size` sum. It returned **2054 MiB over 3033
files and 552 entries**. `find .zig-cache/o -type f -printf %s` returns 2154 MB for the same
3033 files. **The sum is correct**: it does not count anything twice, there are no hard links
(`-links +1` finds 0), and there are no symlinks. The gaps people see come from three places:

1. **The unit label.** `before >> 20` is MiB, but it is printed as "MB" (lib/runs/root.zig is
   called from tools/run/main.zig:174 and tools/guard/main.zig:39). 2054 MiB is 2154 MB.
2. **Apparent size vs. disk use.** `st.size` is the apparent size. `du -sh` reports allocated
   blocks: 1.7 G here, against 2.1 G apparent (btrfs compression and sparse linker output). The
   trim measures a number that `du` and `df` never show. Use `st.blocks * 512` (allocated) if the
   point is to protect the disk.
3. **The printed figure is the "before" size.** The line only prints when `total > limit`, so
   3177 is the size *before* trimming. With a limit around 3 GB (3072 MiB), trimming toward ¾ of
   the limit (2304 MiB) and stopping at the one-hour cutoff leaves about 2.1 GB, which is the
   tree being compared against. The numbers are consistent: nothing was overcounted, and the
   trim did its job.

Fix: report allocated bytes in MiB, labeled "MiB", and print `removed` and `after` clearly, so
"before" is not read as the current size. The real problem with trimCache is C1 below.

---

## Critical

### C1. trimCache deletes cache entries that are still referenced, breaking later and concurrent builds
`lib/runs/root.zig:438-472`
- **Issue:** An entry's age is the newest **mtime** of the files under `o/<hash>`. Zig writes an
  `o/` artifact once and never touches it again on a cache hit. Hits are recorded in the `h/`
  manifests, not in `o/`. So the artifacts reused most (vendored thorvg/yoga/sheenbidi static
  libs, translate-c output, glslc SPIR-V, the ffmpeg-generated test clips, lucide/icon modules,
  unchanged test binaries) have the **oldest** mtimes, and they are deleted first. Their `h/`
  manifests stay behind (`h/` is never trimmed) and still point at the deleted `o/` paths. The
  next build gets a cache hit on a manifest whose output is gone, and fails with
  FileNotFound-style errors on e.g. `h264.mkv`, `libthorvg.a` or `spirv.zig` until someone runs
  `rm -rf .zig-cache`. The "touched in the last hour" guard does not protect a build that is
  running now: that build may be using a hit from weeks ago.
- **Scenario:** Two agents run `nurnami-run a -- zig build test` and
  `nurnami-run b -- zig build harness` in parallel. The second trim removes the thorvg `.a` that
  the first build's link step is about to read.
- **Fix:** Take Zig's lock-free rule seriously and evict whole cache generations. Either delete
  `o/` together with every `h/` manifest that references it (parse the manifests), or, simpler
  and safe, trim by **atime** with the whole `.zig-cache` under an exclusive `flock` that every
  nurnami-run takes shared for the duration of its command. The best option is to stop
  hand-trimming and point `--cache-dir` at a per-generation directory, deleting old generations
  wholesale.

---

## Major

### M1. `--wait` / `--follow` report success (exit 0) for a run whose supervisor died
`tools/run/main.zig:764`, `:783`
- **Issue:** `return if (r.running()) 124 else r.code orelse 0;`. A `lost` run has `code == null`,
  so this returns **0**.
- **Scenario:** A detached run's supervisor is OOM-killed or killed by `--reap`. An agent calls
  `nurnami-run --wait test` and gets exit 0, "green".
- **Fix:** Map each state to an exit code in one place (`runs.State.exitCode()`): passed→code,
  lost→125, stalled/timed_out→124…

### M2. The supervisor can hang forever: one kill attempt only, by process group, never re-armed
`tools/run/main.zig:340-364`
- **Issue:** After the first stall or timeout, `kill_at` becomes `maxInt` (line 353). From then on
  no stall or timeout is ever detected again. The kill is `kill(-pgid)`. Any descendant that left
  the group (`setsid`, a daemonizing helper, a nested `nurnami-run --detach`) keeps the
  stdout/stderr pipe open, so `out_open` never goes false, `all_done` stays false, and the loop
  never ends. The cgroup kill (`sched.kill(scope.cgroup)`, line 425) only runs *after* the loop.
  This breaks the tool's one promise: "can never hang its caller".
- **Scenario:** A test spawns a helper with `setsid`. Its parent hangs. The stall fires and kills
  the group. The helper holds the pipe, and the guard's stop hook sits until Claude Code kills it
  at 900 s.
- **Fix:** Kill with `sched.kill(scope.cgroup)`, which reaches every process in the scope. After
  a kill, give EOF a bounded grace period (for example 5 s), then close the fds and end with
  "== end: killed, output pipe held by an escaped process".

### M3. Re-using a run name clobbers a live run's log, and readers never notice the truncation
`tools/run/main.zig:178` (`TRUNC`), `lib/runs/root.zig:152-175`, `lib/rundash/root.zig:81-84`
- **Issue:** Starting a run opens `<name>.log` with `O_TRUNC` and never checks whether a live run
  owns it. The old supervisor keeps writing at its own file offset (no `O_APPEND`), which leaves
  a NUL hole and interleaved lines. On the reader side, `Run.read_` keeps its old `read` offset
  and never compares it to the file size. The dashboard only re-polls runs that are `running()`.
  An ended run is never polled again, so a rerun of the same name (`stop-check` on *every* stop)
  keeps showing the **previous** result until the dashboard restarts.
- **Scenario:** The first stop-check fails. Later ones pass, but nurnami-runs keeps showing the
  red run.
- **Fix:** Refuse, or suffix the name, when `<name>.log` belongs to a live supervisor. Write logs
  with `O_APPEND`. In `Run.read_`, `fstat` the file and reset the Run when
  `size < read || ino changed`. Have the dashboard re-stat ended runs during `scan` (mtime/ino).

### M4. Admission records less than it admitted against, learns from unrelated commands, and can queue forever
`lib/sched/root.zig:39`, `:110`, `:47-65`, `:132`; `tools/run/main.zig:259`
- **Issue:**
  - (a) `admit` decides on `want = needs.max(learned)`, but the log line that other admitters read
    (`== needs:`) contains the *declared* `o.needs`. So every other run accounts the smaller
    figure, and the run is under-reserved.
  - (b) `learned` matches runs by `basename(firstWord(command))`. Every `zig build …` (test, fmt,
    harness, a tool build) shares one peak, and so does every `sh -c`.
  - (c) `shortOf` never succeeds for a request bigger than the machine (`cpu > cores`, or GPU
    above 90 % of free memory when the desktop holds more). The queue loop has no limit, and the
    run's `--timeout` clock only starts after admission (`run_start`, line 270), so the run waits
    forever.
- **Scenario:** `--needs cpu=2` for `zig fmt`, after a `zig build test` that peaked at 15.7 cores,
  waits behind everything. A `--needs gpu=4000` on the 4 GB card queues forever.
- **Fix:** Log the effective reservation. Key learned peaks by the full command line, or by the
  run name. Reject impossible requests at once. Count queued time against `--timeout`.

### M5. Portal requests: a slot is freed inside its own callback, and replies can arrive after deinit
`lib/dbus/root.zig:107-110`, `:129-134`; `lib/portal/ScreenCast.zig:291`, `:357-361`, `:264-270`; `lib/portal/FileChooser.zig:119-124`
- **Issue:**
  - (a) `ScreenCast.response` runs inside `Callback.trampoline` for the `pending` match. It calls
    `request()`, which calls `self.pending.release()`, which runs
    `c_allocator.destroy(s.cb)`: that frees the very `Callback` the trampoline then reads
    (`if (cb.once)`). This is a use-after-free on every CreateSession→SelectSources→Start step.
  - (b) `bus.call` callbacks are floating one-shots holding `ctx = self`. If a
    `ScreenCast`/`FileChooser` is deinit'd while a call or `OpenPipeWireRemote` is in flight
    (the user cancels or the app closes), the reply runs `onCallReply`/`onRemote` on freed memory.
- **Fix:** Have Slot release defer freeing until the trampoline returns (a "dispatching" flag, or
  ref-count the Callback). Keep call slots non-floating, owned by the request, and unref them in
  deinit (sd-bus then drops the callback). Close the portal Session in `ScreenCast.deinit`.

### M6. The `edit` guard is not installed, and the stop guard can deadlock or time out silently
`.claude/settings.json`; `tools/guard/main.zig:137`, `:147-169`
- **Issue:**
  - (a) settings.json wires only `Stop`. The "existing tests are guarded by a tool"
    PreToolUse(`Edit|Write|MultiEdit`) hook described in the header is never configured. It is
    dead code.
  - (b) For MultiEdit, each edit's `old_string` is checked against the **top-level**
    `new_string` (`str(ti, "new_string") orelse ""`, line 137), not against that edit's own
    `new_string`. Every MultiEdit of a scenario file is refused.
  - (c) `--show` output is read from stderr with `.limited(64 << 10)`. Past 64 KiB, the read
    errors with `""`, the child blocks on the full pipe, and `show.wait` never returns.
  - (d) The run's `--timeout 900` equals the hook's `timeout: 900`, plus the cache trims (one
    here, one inside nurnami-run). When the suite times out, Claude Code kills the hook first,
    so the refusal is never shown.
  - (e) The fixed run name `stop-check` collides across concurrent sessions (see M3).
- **Fix:** Add the PreToolUse hook. Use the per-edit `new_string`. Drain stderr to EOF and
  truncate in memory. Keep the run timeout well under the hook timeout. Trim once. Name the run
  per session (`stop-check-<session_id>`).

### M7. `--retry` replays a mangled command: every argument equal to the log name is replaced by the log path
`tools/run/main.zig:182-185`
- **Issue:** `writeAll(afd, if (std.mem.eql(u8, a, o.log)) log_path else a)` applies to *all*
  args, including the command after `--`.
- **Scenario:** `nurnami-run test -- zig build test` is saved as
  `… -- zig build /home/…/runs/test.log`, so `--retry test` runs the wrong command.
- **Fix:** Substitute only the argument at the log's own index (or only before `--`).

### M8. build.zig: every module and executable imports the test media, fonts and icons, so building nurnami-run needs ffmpeg + libx265 + SVT-AV1
`build.zig:300-312`, `:354-357`
- **Issue:** Every lib module (including `sys`, `runs`, `sched`, `sysmon`) and every exe gets
  `test_media` (an Options module whose paths are outputs of ~10 `ffmpeg` Run steps), `test_fonts`,
  `fonts`, `icons` and eight anonymous SVG/Lottie imports. A Compile step depends on every
  generated file in its module graph, used or not. So `zig build runner` or `guard`, the tools
  that must work when everything else is broken, first run all the ffmpeg encodes and the lucide
  copy. This also contradicts the build's own claim at line 322 ("gets nothing else").
- **Fix:** Add `test_media`, `test_fonts`, the SVG fixtures and `icons` only to the libs or exes
  that declare them (a `test_assets`/`assets` field in `Lib`/`Exe`), and only to their test
  modules where possible.

### M9. Loop timers: an earlier `wakeAt` is dropped when the 8 slots hold later deadlines
`lib/sys/root.zig:78-87`
- **Issue:** Each earlier deadline arms a new absolute timeout and leaves the later ones pending.
  A run of decreasing `wakeAt` values (a frame pacer pulling its deadline in, or several
  components) fills the 8 slots. After that, an earlier request is silently ignored: "covered"
  only checks `deadline <= want`. The comment's claim that the earliest one "fires soon enough"
  is not guaranteed. The earliest pending one can be seconds away (the dbus 25 s method timeout,
  a 2 s idle).
- **Fix:** Keep one absolute timeout and retarget it with `IORING_TIMEOUT_UPDATE`
  (`timeout_update`), or remove the latest slot (`timeout_remove`) and reuse it.

### M10. Supervision and accounting use the process group while each run has a cgroup
`lib/sysmon/root.zig:157-177`; `tools/run/main.zig:336`; `lib/sched/root.zig:8-14`, `:135-139`; `lib/runs/root.zig:267-273`
- **Issue:** The header of sched says `usage` reads the cgroup's exact accounting, and that
  TasksMax is set. Neither exists. Peaks, admission's `gpu_untaken`, the dashboard and the
  `--list` liveness all scan `/proc` by **pgrp**. They miss every process that left the group,
  and they sum RSS (shared pages counted N times; a `zig build` with 16 workers overstates
  memory). Those inflated peaks then feed `learned` (M4). Two sources of truth disagree, against
  the centralize rule.
- **Fix:** Use the cgroup as the one owner. Get memory from `memory.peak`/`memory.current`, CPU
  from `cpu.stat`, the pid set from `cgroup.procs` (for NVML matching), and liveness from
  `cgroup.events`. Fall back to nothing. Set `TasksMax` or drop the claim.

### M11. nurnami-run hand-rolls its CLI, and any value-taking flag at the end of the line panics
`tools/run/main.zig:74-141`
- **Issue:** `i += 1; … args[i]` with no bounds check (`--stall`, `--timeout`, `--cap`, `--needs`,
  `--grep`, `--around`, `--last`). `nurnami-run --grep` is an index-out-of-bounds panic. This
  duplicates `sys.cli`, which exists for exactly this (centralize rule), with typed errors and
  generated `--help`.
- **Fix:** Use `sys.cli.parseCommand` (wait/follow/show/list/… as subcommands), with argv after
  `--` as the rest positional.

---

## Minor

1. **trimCache: a walker error aborts the whole trim, silently.** `lib/runs/root.zig:439-447`.
   `try it.next`/`try walker.next` fails when a concurrent build renames or deletes a dir, and
   callers `catch null`. The cache can then grow unbounded with no message.
2. **cacheLimit falls back silently.** `lib/runs/root.zig:419`. A bad `NURNAMI_CACHE_LIMIT_GB`
   silently becomes 20 GB, a fallback the principles forbid. Report the error.
3. **trimCache path is hard-coded.** `".zig-cache"` relative to the cwd (tools/run/main.zig:173,
   guard:38). It ignores `ZIG_LOCAL_CACHE_DIR` and `--cache-dir`, and is a no-op when run from a
   subdirectory. The 1-hour window is hard-coded too.
4. **The stop hook trims twice.** It walks the whole cache in guard and again in the nurnami-run
   it spawns.
5. **trimCache errors lose bytes from the accounting.** `deleteTree … catch continue` (line 469):
   a partially deleted entry is neither subtracted from the total nor reported.
6. **Lost-detection can be fooled by pid reuse.** `lib/runs/root.zig:143-147`. `kill(pid, 0)`
   on the supervisor pid: after a reboot or a pid wrap, an old log's supervisor pid can belong to
   an unrelated process, so the run shows "running" forever. Compare `/proc/<pid>/stat` start
   time, or use the cgroup.
7. **Failure classification is too loose.** `classify` treats any line containing `"leaked"`,
   `"panic:"` or `"error("` as a failure (`lib/runs/root.zig:304-307`), including test names and
   log lines that merely mention them.
8. **The dashboard's sort comparator is not a strict weak order.** `lib/rundash/root.zig:125-128`
   uses `a.read > b.read and a.grew_at >= b.grew_at`, so `std.mem.sort` is unspecified. Order by
   one key (`grew_at`, then path).
9. **The dashboard never forgets anything.** `lib/rundash/root.zig:97-135`. Deleted logs stay
   listed, and every ended run keeps all its lines in memory for the life of the dashboard.
10. **Run logs are never rotated or pruned.** `runs.list` + `sched.reserved` re-read **every**
    log in full every 500 ms while queued, under the admission lock (`lib/sched/root.zig:47-57`,
    `:120-131`). The cost grows with history.
11. **The kill is unconditional, against the docs.** `tools/run/main.zig:10-13`: the header says
    "the run goes on (a test binary prints its next tests) unless the command is gone". The code
    always SIGKILLs the group 3 s after the SIGSEGV (lines 348-353). The docs and the code
    disagree, and the 3 s is hard-coded.
12. **The timeout message is misleading.** `tools/run/main.zig:343` prints "no output for N s"
    using the quiet time, even for a whole-run timeout.
13. **Long notes are lost.** `Out.note` (`tools/run/main.zig:505-509`) has a 512-byte buffer, and
    on overflow writes the raw format string, so `== run: {s}` loses a long command line. Lines
    over 8192 bytes are silently truncated (`feed`).
14. **Pipeline buffers grow without bound.** `tools/run/main.zig:396`: `pending.appendSlice` into
    the arena, which never frees, with no backpressure, so a slow downstream stage grows memory
    without bound.
15. **Children inherit an ignored SIGPIPE.** Zig's start code ignores SIGPIPE in nurnami-run, and
    `SIG_IGN` survives `execve`. The child (fork at `tools/run/main.zig:280-291`) never resets
    it, so every supervised command runs with SIGPIPE ignored. `sh -c 'yes | head'`-style
    pipelines then spin on EPIPE instead of dying. Reset to `SIG_DFL` in the child before exec.
16. **`--reap` misuses trimEnd and kills user-launched apps.** `tools/run/main.zig:655`:
    `std.mem.trimEnd(u8, exe, " (deleted)")` trims a *character set*, not the suffix (use
    `std.mem.endsWith` plus slicing). `--reap --yes` also SIGKILLs every zig-out binary the user
    launched by hand (e.g. their nurnami-edit), since only runs' groups count as "owned".
17. **The queued cancel races admission.** `--kill` on a queued run (`tools/run/main.zig:542-552`)
    TERMs the supervisor and appends an `end` line. If admission happened in between, the
    children are already forked and outlive the TERMed supervisor (no cgroup kill).
18. **StartTransientUnit fails on unusual run names.** The unit name is built from the raw log
    stem (`lib/sched/root.zig:166`), so names with spaces, `/` or non-ASCII fail; escape them.
    The `flock` return values are ignored (`:48`).
19. **Portal URI decoding is duplicated, with the same bug.** `lib/portal/FileChooser.zig:178-196`
    duplicates `sys.uri.localPaths` (lib/sys/uri.zig:122-156), and both use
    `if (rest[i] == '%' and i + 2 < rest.len)`, so a trailing `%XX` (`file:///a%20`) is not
    decoded (should be `i + 2 <= rest.len - 1`, i.e. `i + 3 <= len`). FileChooser also doesn't
    strip `file://localhost/`. Use one decoder.
20. **ScreenCast leaks and edge cases.** `restore_token`/`session` are overwritten without
    freeing on repeated keys (`lib/portal/ScreenCast.zig:341`, `:345`). `DUPFD_CLOEXEC` failure
    is cast into `self.fd` unchecked (`:413-414`). The portal session is never closed.
21. **dbus: process errors panic, and write readiness is never re-armed.** `Bus.dispatch` panics
    on any `sd_bus_process` error (`lib/dbus/root.zig:51`), so a session-bus restart crashes the
    app. While `polling` is set, a change in `sd_bus_get_events` (POLLOUT for a large queued
    write) is not re-armed until something becomes readable (`:55-61`).
22. **dbus passes real time into a loop that may run virtual time.** `lib/dbus/root.zig:63`
    passes sd-bus's **real** CLOCK_MONOTONIC timeout to `loop.wakeAt`, which is in the process
    clock. On a `drives_clock` loop under virtual time, that is a virtual deadline: the clock can
    jump to the 25 s method-call timeout, or spin when the real deadline is already "past".
23. **Virtual-time hold bookkeeping.** `lib/sys/root.zig:112-116`: the
    "deadline already passed" return doesn't reset `held_since`, so a sequence of such returns
    with only holds busy can hit the 10 s panic without being stuck. The 2 s and 10 s limits are
    hard-coded (a long GPU export in a headless test needs more). `Signals.uninstall`'s comment
    ("fd closed at uninstall → res<=0") is wrong: closing the fd doesn't complete a pending
    io_uring read (lib/sys/Signals.zig:266-282). `Busy.woke` and `Busy.wake` are identical
    (lib/sys/time.zig:63-69).
24. **nurnami-record error paths are unsafe.** `r.sound = undefined` before a failing `init`
    makes the deferred `s.deinit()` run on garbage (`tools/record/main.zig:131-132`, `:251`). If
    `connectStreams` fails after `screen.init` succeeded, state stays `.portal`, so
    `screen.deinit` is skipped (`:252`). `cast.chosen()[0]` panics on zero streams (`:128`).
    Failures before line 247 leak bus/heap/cast (no defers yet).
25. **nurnami-remux docs don't match the code.** `--video-only | --audio-only` in the header
    (tools/remux/main.zig:4) vs. the real `--only video|audio`.
    `map[pkt.stream_index]` is out of bounds for streams that appear mid-file (`:175`).
    nurnami-ctl decode releases the frame on error paths before the GPU finished with it
    (tools/ctl/main.zig:198-211), and that file isn't zig-fmt'd.
26. **Duplication and dead code.**
    - `pix.diff`/`pix.Diff` (tools/common/pix.zig:57-79) are unused; `ctl diff` re-implements them
      inline (tools/ctl/main.zig:84-97).
    - `diff.comp` redefines `srgb_oetf` although it includes `color.glsl`.
    - `monotonic()`/`now()` is copied four times (lib/runs, lib/sched, lib/sysmon,
      tools/run/main.zig) next to `sys.time.realNs`.
    - The NVML device count is capped at 8, and buffer sizes (256 procs) are hard-coded.
    - Admission headroom factors (`0.9` GPU, `0.8` memory) are magic numbers
      (lib/sched/root.zig:73-76).
27. **build.zig hygiene and unpinned tools.**
    - The stray "Run logs (nurnami-run)" comment sits above `flex` (build.zig:41-42).
    - `formats` uses the system `/usr/include/spa-0.2` headers (line 38), and the clips use the
      system `ffmpeg`/x264/x265/SVT-AV1, `glslc` and `wayland-scanner`. These are unpinned
      inputs that change the goldens, against "pin by commit".
    - `fonts` is just an alias of `test_fonts`.

---

## Top 5
1. **C1:** trimCache deletes `o/` entries that `h/` manifests and running builds still reference.
   Selecting by mtime means the most reused artifacts go first.
2. **M2:** the supervisor gets one kill by pgid and never re-arms, so an escaped process holding
   the pipe hangs nurnami-run forever. Kill through the cgroup.
3. **M5:** use-after-free in portal requests: a slot is released inside its own callback, and
   floating reply callbacks outlive deinit.
4. **M1 + M3:** `--wait`/`--follow` return 0 for lost runs. Rerunning a name clobbers the live
   log, and the dashboard never sees the rerun.
5. **M6 + M4:** the edit guard isn't wired. The stop guard can deadlock, or time out exactly at
   the hook limit. Admission under-records reservations and can queue forever.
