# Review: runtime / platform / wl / scene / present / gpu

Scope: lib/runtime (except Compositor.zig), lib/platform, lib/wl, lib/scene, lib/present, lib/gpu.
Coverage: read in full: wl/Input, wl/Window, wl/Surface, wl/Display, platform/root, platform/Wayland,
platform/Headless, present/*, runtime/root.zig (Runtime/Layer/Window), gpu/Heap, Retire (head),
Image (init/foreign barriers). Spot-checked: runtime Video/Player/VideoStream, gpu OpticalFlow,
ColorConvert. scene/, the rest of gpu/, and runtime Sound/Player were only skimmed, so they may
still have issues this review did not find.

## Critical

### C1. Swapchain heap descriptors are released while the GPU may still read them
`lib/runtime/root.zig` `Layer.retire` (`if (l.content == .custom) for (l.swapchain_views) |i| l.device.heap.release(i);`)
and `dropSwapchain`.
- Issue: `retire` runs from `drawSwapchain` when the extent changes (resize, a new video size) and when a layer is hidden. The last frame's submission, which indexes `swapchain_views[slot]`, can still be in flight. `heap.release` frees the slot at once. The new swapchain is created right after and calls `heap.image(...)`, which can get the same slot back (RangeAllocator) and overwrite the descriptor in host-visible heap memory while the earlier submission reads it.
- Scenario: resize a window that is playing a video. A frame can sample or store into the wrong image, or the device faults.
- Fix: hand the slots to the existing removal queue, `ctx.retire.after(&d.rec.timeline, last_submit, .{ .heap_slot = ... })`, the same way Encoder.zig:249 does. Never call `heap.release` directly for descriptors that submitted work used. `dropSwapchain` runs with the GPU idle, so it is safe, but it should take the same path for consistency.

## Major

### M1. Window move/resize always use seat 0
`lib/runtime/root.zig` `Window.pointerSeat` returns `p.seatAt(0)`.
- Issue: `beginMove` and `beginResize` pass seat 0's `wl_seat` and `press_serial`, whichever seat pressed. With two seats (a remote-desktop seat, a second pointer), the compositor gets a serial that does not belong to that seat and ignores the request. `seatAt(0)` can also be a seat already marked `gone` (it is reaped only on the next `syncSeats`).
- Fix: the Runtime already routes per seat (`Seat.pointer`). Record the seat whose button press reached this window (for example a `last_press: ?platform.Seat` on Window, set in `routeSeat .pointer_button` when the pressed layer's window is `w`), and use that seat.

### M2. `press_serial` is pointer-only and never cleared, so a pen press cannot move or resize the window
`lib/wl/Input.zig:42,269`; `lib/wl/Tablet.zig` (no serial captured).
- Issue: a tablet-tool tip-down on the title bar routes into the shell, which calls `beginMove`. That move then carries the last *pointer* press serial, which is stale, and the compositor rejects it. The serial also survives button release and pointer leave, so a late `move` after release sends an outdated serial. Compositors ignore it, but the code silently does nothing.
- Fix: keep "the latest implicit-grab serial" in one place per seat. Set it from wl_pointer.button press and zwp_tablet_tool_v2.down. Clear it on release or leave. `move` and `resize` become no-ops with a debug log when there is no live grab.

### M3. A `.views`/`.custom` layer that switches to solid sends a single-pixel buffer to a surface that has a syncobj (protocol error)
`lib/runtime/root.zig` `Layer.setColor`; `lib/wl/Surface.zig:79-81,230`.
- Issue: `setColor` sets `content = .solid` unconditionally. On a layer that already presented a swapchain, the wl_surface has a `wp_linux_drm_syncobj_surface_v1`. Attaching a non-dmabuf buffer without acquire/release points is a protocol error (`no_acquire_point` / `unsupported_buffer`), which kills the connection. The swapchain is also never retired, and for `.custom` the `custom.destroy` callback and the descriptors leak.
- Fix: make content changes one state-machine transition (`Layer.setContent`). It retires the swapchain through C1's path, calls `custom.destroy`, and asserts or forbids switching between dmabuf and solid content on one surface. Use a child layer for solid content.

### M4. `wl_display_flush` EAGAIN is treated as fatal
`lib/wl/Display.zig:142`.
- Issue: libwayland returns -1 with errno EAGAIN when the socket buffer is full, which is normal under request bursts: many layers, a big restack, a resize storm. The code panics instead.
- Fix: on EAGAIN, arm a POLLOUT poll on the display fd and flush again when it is writable. Panic only on other errnos.

### M5. Exported dmabuf swapchain images never get queue-family ownership transfers to or from FOREIGN
`lib/present/Swapchain.zig:109-116`, `lib/runtime/root.zig` `drawSwapchain`; compare `gpu/Image.acquireForeign`.
- Issue: the compositor reads the images (an external/foreign queue). Vulkan requires a release barrier to `QUEUE_FAMILY_FOREIGN_EXT` after rendering and an acquire barrier before the next write. Only *imported* images do this (`acquireForeign`). It works on the current driver by luck, and it violates the spec that validation checks for.
- Fix: add `Image.releaseForeign` and record it at the end of the swapchain draw. Record the acquire at `next()` (or `initBarrier` plus acquire from FOREIGN on reuse). Keep both in present/Swapchain, so the platform owns the rule and callers cannot forget it.

### M6. Headless applies sync-subsurface commits at once (behaviour differs from Wayland)
`lib/platform/Headless.zig` `Surface.commit` (`if (s.staged) |c| s.content = c;`).
- Issue: on Wayland a `.sync` child's state is cached until the parent commits. Headless shows it immediately and only marks the parent `changed`. Ordering bugs such as "child commits but parent never does" (the parent not dirty, or `needs_commit` lost) pass every headless test and show up only on the desktop. The platform contract says both implementations are complete.
- Fix: in headless, keep a `cached: ?Content` (plus frame and feedback) for sync children and apply it recursively when the parent commits, mirroring wl semantics.

### M7. The CPU waits on the device in teardown paths although a removal queue exists
`lib/runtime/root.zig:580` (`Layer.destroy`), `:932` (`Window.destroy`), `lib/runtime/Video.zig:173`; `lib/present/Buffer.zig:92` (`writeWait` CPU-waits on the previous consumer); `Buffer.deinit` timeline CPU wait.
- Issue: `deviceWaitIdle` on every layer removal stalls the whole UI and every queue, including decode and export. This is the "dirty quick fix" pattern the principles call out: `gpu.Retire` exists for exactly this.
- Fix: retire the subtree's images, descriptors and swapchains through `ctx.retire.after` / the retired-swapchain list, and keep `deviceWaitIdle` only for process teardown. For `writeWait`, use a per-slot pair of `free` semaphores, or check the consumer non-blockingly and delay `ready()`, instead of blocking.

## Minor

- m1 `lib/wl/Input.zig:158` `tick` catch-up loop: after a stall or suspend with a key held, it queues `stall × rate` repeats (for example 250 after 10 s). Clamp it: emit at most one repeat and set `next_ns = now + period`.
- m2 `lib/wl/Input.zig:188-198` seat `capabilities`: a lost capability (pointer or keyboard unplugged) never releases `wl_pointer`/`wl_keyboard`. They stay stale and come back unchanged on re-add. Release them and clear `pointer_surface`/`held` when a capability is lost.
- m3 `lib/wl/Input.zig:210-211`: if xkb fails to compile the keymap, `.?` panics. That is hostile for an input path. Keep the previous keymap and log.
- m4 `lib/platform/Wayland.zig:123-134` `stageSolid`: destroys the *currently attached* single-pixel wl_buffer before the next commit replaces it. Until that commit, the surface content is undefined. Destroy the old buffer after the commit that replaces it, or keep one per colour.
- m5 `lib/wl/Display.zig:195-198`: when an output is removed, the `Output` is freed, but `Surface.outputs[]` may still hold its proxy pointer. It is only compared, but the slot leaks, and after 8 such removals `enter` drops outputs silently (`Surface.zig:342`). Clear the pointer from all surfaces on removal.
- m6 `lib/wl/Surface.zig:216`: `description` going to `null` never sends `unset_image_description`. That is persistent state that cannot be undone.
- m7 `lib/wl/Surface.zig:309-312`: more than 8 feedbacks in flight silently drops feedback, so the tracker latency learns nothing. At least count it as `feedback_dropped` for the published status.
- m8 `lib/platform/root.zig` `Window.takeCloseRequest` reaches into `x.window.close_requested` and `x.close_requested` directly, next to the backend-dispatched `closeRequested`. Close state is mutated in two places. Move it into `Wayland.Window`/`Headless.Window.takeCloseRequest`.
- m9 `lib/runtime/root.zig` `preferredDevice`: if the compositor's GPU is unusable it silently falls back to `devices[0]`. That conflicts with the "no fallbacks; assert" principle on a single-target machine. Assert, or at least log.
- m10 `lib/runtime/root.zig` `routeSeat .pointer_motion` indexes `l.views.items[h]` without the `h < len` guard that the tick-time cursor path has. It is safe today because hover is recomputed just before, but the two paths disagree. Factor out a single `hoverCursor(l, r)`.
- m11 `lib/runtime/root.zig` `Runtime` has a dangling doc comment: "NURNAMI_TRACE=1: log why custom layers …" above `create`, with no field after it. `Runtime.pumpUntil`'s doc is split: the "Pump the loop until…" line sits above `stopRequested`. `gpu/Heap.zig:227` has "Bind both heaps; once per command buffer." above `Stats` instead of `bind`. Duplicate doc line on `pw` (two comments for one field).
- m12 `lib/runtime/root.zig:23` re-exports `wl`, and runtime depends on `wl` directly (build.zig), although platform is meant to be the only path ("nothing above this layer knows which one runs"). The only remaining direct use seems to be `present.Tracker`, which itself takes a `wl.Surface` ring type. Move the Tracker's input to `platform.FeedbackLog` and drop the `wl` dependency from runtime.
- m13 `lib/present/Swapchain.zig:67-75` `deinit`: `while (b.pending) loop.run(1)` has no bound. If the compositor never releases (connection stalls), teardown hangs. Bound it with a timeout and a log.
