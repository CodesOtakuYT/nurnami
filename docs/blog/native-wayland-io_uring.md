# Talking to Linux directly: native Wayland and io_uring instead of cross-platform layers

*Notes from building nurnami — a Zig runtime for video, graphics and compute that
targets exactly one platform: Linux, Wayland (KDE Plasma), an NVIDIA GPU.*

The usual advice is to reach for a cross-platform layer: SDL or GLFW for windows and
input, libuv/libevent/Tokio-style loops (or plain threads and `poll`) for I/O,
PortAudio or SDL for sound. We did the opposite: `libwayland-client` with our own
protocol handling, one `io_uring` per thread as the only event mechanism, PipeWire
directly for audio and screen capture, and sd-bus driven by that same ring for
D-Bus. This post is an honest account of what that bought, what it cost, and the
mistakes along the way.

---

## Why not a cross-platform layer?

Not ideology — specific features we needed that a portable layer either hides or
flattens to a lowest common denominator:

| Need | Wayland protocol | Typical portable layer |
|---|---|---|
| Video planes the compositor can scan out without us copying | `wl_subsurface` + `wp_viewporter` + dma-buf `wl_buffer`s | one window surface, you composite |
| Explicit GPU sync with the compositor | `linux-drm-syncobj-v1` | implicit sync or none |
| Accurate A/V sync | `wp_presentation` feedback (actual scanout time, refresh, flags) | "frame was swapped" |
| HDR / color correctness | `wp_color_manager_v1` parametric image descriptions | sRGB assumed |
| Pacing without blocking a thread | `wp_fifo_v1`, frame callbacks | vsync'd present that blocks |
| Proper cursors, scaling | `wp_cursor_shape_v1`, `wp_fractional_scale_v1` | themed bitmaps, integer scale |
| Format negotiation | `zwp_linux_dmabuf_v1` feedback (modifiers per device) | — |

A portable layer has to give you a swapchain-shaped abstraction because that's what
exists everywhere. The interesting Wayland features are the ones that *aren't*
swapchain-shaped.

## Mirror the protocol's model, don't invent one

Wayland surface state is **double-buffered**: requests (attach, damage, viewport,
image description, …) accumulate and apply atomically on `wl_surface.commit`.
Subsurface position/stacking belongs to the *parent's* commit. A synchronized
subsurface's commit is cached until the parent commits.

Our first versions scattered surface state changes across the window code, the
player and the swapchain. The bugs that came out of that were exactly the
double-buffering kind: a viewport change sent without a commit, a commit sent before
the buffer was attached, an image description set on one commit and a buffer on
another. Two user-visible ones stood out:

- **"The video is darker / more contrasty than it should be — until I resize."** The
  color-management image description and the first buffer weren't landing in the
  same commit, so the first frames were interpreted with the wrong transfer.
- **"Moving the window out of maximized doesn't resize the content."** We weren't
  re-sending `xdg_surface.set_window_geometry` on the new size, so the compositor kept
  the old geometry. (This was *the* culprit — found after a lot of looking in the
  wrong place.)

The fix for both was structural, not local: `wl.Surface` became **the single owner**
of everything that talks to a `wl_surface`, mirroring the protocol model exactly —
persistent state set by value (sent only if it differs from what was last sent),
per-commit state staged, parent-owned subsurface state marking the parent dirty, and
exactly one function that calls `wl_surface.commit`. The xdg configure sequence is
an explicit state machine; the configure ack and the window geometry go out in the
same commit as the buffer at the new size. After that refactor both bugs were gone
and stayed gone.

Lesson: with Wayland, the protocol already *is* the state machine. Mirror it 1:1.

## Color: tell the compositor the truth

We render into linear fp16 and describe it to the compositor with
`wp_color_manager_v1` parametric descriptions (primaries, transfer, luminances).
Getting "SDR looks right" took one wrong turn: describing SDR content as sRGB
piecewise when the desktop pipeline treats SDR as gamma 2.2. Matching the
compositor's SDR convention (gamma 2.2) removed the last contrast mismatch. HDR
content is described as PQ/HLG with real luminance ranges, and the compositor does
the mapping. None of this is expressible through a portable window layer today.

## io_uring as the only event mechanism

Every thread that waits has one `io_uring`. Everything that waits is an SQE on it:

- the Wayland display fd (poll), PipeWire's loop fd, the D-Bus fd;
- timers — `Loop.wakeAt(ns)` turns "run me again by this monotonic time" into
  absolute io_uring timeouts, keeping only the earliest requests;
- cross-thread wakeups — one `EventFd` type (poke / watch / arm / wait), used by
  decode threads, buffer releases and DRM syncobj eventfds;
- signals — `signalfd` reads (SIGINT/SIGTERM become a clean stop request).

No epoll anywhere, no thread whose only job is to block.

### The mistake: one ring per file

Early on, the file reader behind FFmpeg's custom AVIO created its **own io_uring per
open file**. It worked, which is the dangerous part. It was wrong for several
reasons at once: rings are not free (kernel memory, an fd, setup cost), "one per
thread" is the natural unit for `SINGLE_ISSUER | DEFER_TASKRUN`, and it hid the real
design question — FFmpeg's AVIO callbacks are *synchronous*, so that read must block
the decode thread, but it must **not** run unrelated event callbacks while blocked
inside a library call.

The fix is `sys.BlockingIo`: one ring per thread, created on first use, used only for
synchronous request/response I/O, deliberately separate from that thread's event
`Loop`. Two rings per decode thread, each with a clear contract, instead of one per
file with none.

### Freezes after seeking

A recurring "the video freezes for a moment after seeking" looked, from the outside,
like an eventfd problem (lost wakeups between the decode thread and the render
loop). The real issue was **ad-hoc state**: seeking was a scatter of flags across the
player, the stream and the decoder, and some combinations left the stream waiting for
a flush that had already been consumed. Replacing them with an explicit state
machine — `landing → playing | paused`, seek generations, a pending-seek slot that
coalesces scrubbing — fixed it. The eventfds were fine; the bookkeeping around them
wasn't. Debug overlays with a state-transition event log ("landing → playing after
702 ms", "decode stalled 448 ms") made the next ones obvious in seconds.

### What io_uring is good at here

- **Uniformity.** A timer, a socket, a DRM eventfd and a cross-thread poke look the
  same. Every component plugs into the loop the same way.
- **No hidden threads.** The loop is the thread. Nothing in the stack spawns a helper
  to emulate async.
- **Deadlines are first-class.** `wakeAt` makes "re-render at the next vblank
  estimate" or "D-Bus wants a timeout in 25 ms" the same operation.

### What it costs

- **You write the reactor.** Op structs, completion dispatch, re-arming, cancellation
  on teardown (`EventFd.unwatch` has to complete and drain its pending read before
  the fd can be freed). A portable loop library gives you that on day one.
- **Library integration is per library.** sd-bus exposes its fd, events and timeout,
  so it slots in. PipeWire exposes its loop fd. FFmpeg's AVIO is synchronous, hence
  `BlockingIo`. Each needed a bit of thought.
- **Debuggability.** A stuck program is "waiting in `io_uring_enter`", which says
  nothing. The overlay's state machine and event log, and scoped logs per subsystem,
  are what actually tell you what it's waiting *for*. (Also: with Yama ptrace scope 1
  you can't attach gdb to a hung process — launch under gdb from the start.)

## PipeWire and D-Bus directly

- **Audio**: a `pw_stream` per output, F32, a ring the decode side fills; the audio
  stream's position *is* the master clock for A/V sync. With a Bluetooth headset the
  output latency is ~240 ms, and the clock has to account for it — another thing a
  generic audio layer tends to paper over.
- **Screen capture**: the xdg-desktop-portal ScreenCast flow over D-Bus (an explicit
  state machine: CreateSession → SelectSources → Start → OpenPipeWireRemote), then a
  PipeWire video stream negotiating dma-buf with modifiers. The format negotiation is
  SPA PODs; we replaced the C builder macros with a small typed Zig builder.
- **D-Bus**: sd-bus with its fd and timeout fed to the loop. Method calls are async
  with completion callbacks; nothing blocks.

Formats were their own lesson: DRM fourcc, PipeWire SPA video formats, Wayland
`wl_shm`/dma-buf formats and Vulkan formats all name the same pixels differently.
One table (`formats`) owns the mapping instead of each subsystem translating on its
own.

## Was it worth it?

For this project, yes — and specifically because of three things a portable layer
could not have given us:

1. **Zero-copy video to the compositor**, with explicit sync, presentation feedback
   for A/V timing, and correct color description. That's the core of a video
   runtime, and it's all protocol-level.
2. **One event model** for windows, audio, IPC, timers, GPU completion and worker
   threads. Fewer threads, fewer locks, and every wait visible in one place.
3. **Control over failure modes.** When something stalls, it's our state machine and
   our loop, and the overlay can show both.

The cost is real: more code, per-library integration work, and every bug is yours.
The honest counter-argument stands — if you need macOS and Windows, none of this
transfers. But "native" turned out to be less about performance than about
**expressiveness**: the platform already has a precise model for surfaces, sync and
I/O, and the best results came from mirroring those models exactly instead of
squeezing them through an abstraction designed for the intersection of all
platforms.

## Takeaways

- Mirror protocol models 1:1 (double-buffered surface state, configure sequences,
  portal session states). Every bug we had in this area came from inventing our own.
- One event mechanism per thread; a separate ring for synchronous I/O called from
  inside libraries.
- Explicit state machines over flags, and an overlay that shows transitions with
  timestamps.
- Centralize translation tables (formats, colors) — every platform layer names the
  same thing differently.
- Process-boundary sync is DRM syncobjs and sync_files; know which one the other
  side speaks.
