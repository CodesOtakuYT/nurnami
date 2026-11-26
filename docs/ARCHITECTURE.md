# nurnami architecture

Single target: RTX 3050 (NVIDIA proprietary), KDE Plasma Wayland, Linux + io_uring, Zig master.
No fallbacks: required Vulkan features/extensions and Wayland globals are asserted at init.

## Layers (bottom → top). A layer imports only layers below it.

| Layer | Lib       | Depends on                     | Role |
|-------|-----------|--------------------------------|------|
| L0    | `sys`     | kernel only                    | io_uring loop (std.os.linux.IoUring), DRM syncobj ioctls |
| L1    | `gpu`     | sys, vulkan-zig                | Instance (usable-GPU list) + Context per device: queues, Memory, Image/Buffer, heap, shaders |
| L1    | `wl`      | sys, libwayland, xkbcommon     | Wayland client, protocols, surface/subsurface tree, input |
| L1    | `audio`   | sys, PipeWire                  | PipeWire on our io_uring loop, playback streams, master clock |
| L2    | `text`    | gpu, FreeType/HarfBuzz/ICU     | shaping, line breaking, GPU glyph atlas |
| L2    | `media`   | sys, gpu, FFmpeg               | Vulkan Video decode on our device, io_uring file input, YCbCr-sampler conversion |
| L2    | `ml`      | gpu                            | coopmat2 kernels, NV optical flow |
| L2    | `present` | sys, gpu, wl                   | `Buffer` (any dmabuf Image → wl_buffer + explicit sync), `Swapchain` (owned ring) |
| L3    | `scene`   | gpu                            | views (multiple viewports per target), composition, hit-testing/input routing |
| L4    | `runtime` | everything                     | orchestration |

No single-GPU / single-viewport assumptions: the runtime has a `Device` per usable GPU
(context, recorder, heap, render node) and every layer names its device; every surface
holds any number of views. Cross-device sharing isn't built yet; nothing blocks it.

## Layers & surfaces (runtime)
`Window` = xdg toplevel whose root is a `Layer`. A `Layer` is a node in a surface tree:
content = views (runtime swapchain + scene views) | external (app dmabufs via
`present.Buffer`) | solid (single-pixel buffer). Ops: addChild, destroy (subtree),
raise/lower/placeAbove/placeBelow, move, resize, setVisible, setMode (sync/desync),
setSource (viewport crop), setColor, show (external). `tick` updates children first so a
parent's commit carries sync children and stacking changes atomically. Every commit
requests presentation feedback (`Layer.presented()`); outputs are tracked with hotplug.

Key rule: `gpu` and `scene` never touch Wayland, so the whole stack below `present`
runs headless. That is what the harness uses.

## Centralized ownership (rule: anything that can be centralized is)
- `gpu.Memory` (in `Context`) is the only `vkAllocateMemory` caller; kinds `device`,
  `mapped` (ReBAR, device-address), `dmabuf` (exportable). Leaks panic at teardown.
- One `gpu.Image` type; dmabuf export is `Desc.dmabuf = modifiers`, not a separate type.
- One `gpu.Buffer` kind (mapped + device address).
- `gpu.Heap` owns the standard samplers (`nearest`, `linear`).
- The runtime owns the one DRM render-node fd; presenters borrow it.
- Queues are created internally synchronized (VK_KHR_internally_synchronized_queues):
  any thread (FFmpeg decode, audio) can submit without app-side queue locks.

## Presentation & sync (as built)
- Every image lives in `GENERAL` (unified layouts). Host image copy for CPU↔image; no staging.
- `gpu.Recorder`: per-queue command ring + timeline semaphore; the only CPU↔GPU sync.
- `present.Presenter`: 3 `gpu.DmabufImage`s (DRM-modifier tiling, intersected with the
  compositor's dmabuf feedback for the NVIDIA tranche) wrapped once as wl_buffers.
- Explicit sync follows NVIDIA's egl-wayland2 (reviewed at commit e76d3b7): **one DRM
  timeline syncobj per buffer** (`sys.drm`, `/dev/dri/renderD128`); n-th use of a buffer
  has acquire = 2n+1, release = 2n+2. NVIDIA's Vulkan opaque semaphore fds are *not*
  syncobjs, so fences cross as sync_files:
  - render submit signals a SYNC_FD semaphore → sync_file → imported into the acquire point;
  - after presenting, the release point is registered on a per-buffer eventfd with
    WAIT_AVAILABLE and read via io_uring; on completion the buffer is free. Its release
    fence is exported as a sync_file into a temporary semaphore import that the next
    render submit waits on — the GPU waits for the compositor; the CPU never blocks on
    a fence in the frame loop (verified with strace: no SYNCOBJ_TIMELINE_WAIT).
  - buffer choice is first-free, not round-robin.
  - We import sync_files straight into timeline points (FD_TO_HANDLE TIMELINE flag)
    instead of egl-wayland2's temp-binary-syncobj + TRANSFER; same result, fewer ioctls.
  - We omit egl-wayland2's implicit-sync and CPU-wait fallbacks by design.
- Pacing: wl_surface.frame per surface; subsurfaces are desync and pace independently.
- Wayland reads: libwayland's `prepare_read` is held only between `Display.flush()` and the
  io_uring poll completion — never across user code (roundtrips would deadlock).

## Shaders & resources (as built)
- GLSL in `lib/<layer>/shaders/` (listed per layer in build.zig) → `glslc --target-env=vulkan1.4`
  → embedded, 4-byte-aligned SPIR-V module `spirv` (`spirv.@"glyph.vert"`).
- Shader objects only (no pipelines, no layouts), created with the descriptor-heap flag.
- `gpu.Heap`: one resource heap (images) + one sampler heap, `layout(descriptor_heap)` arrays
  in GLSL; indices travel in push data (`vkCmdPushDataEXT`). Buffers get no descriptors:
  shaders use `buffer_reference` device addresses. Runtime owns the heap, binds per frame.
- `gpu.Buffer`: one kind — device-local + host-visible (ReBAR), mapped, device-addressable.
- Vertex pulling everywhere (no vertex input state).

## Text (as built)
`text.Font` (FreeType face + HarfBuzz font from bytes), `text.Atlas` (R8 2048², shelf-packed,
glyphs written with host image copy), `text.Renderer` (instanced quads, premultiplied
coverage, ring of instance buffers). Fonts are rasterized at device pixels (re-created on
fractional-scale change). `text.Layout`: libunibreak break opportunities + fribidi levels →
segments shaped per direction → greedy line fill → UAX #9 L2 visual reorder per line.
Not yet: font fallback (Inter has no Hebrew/Arabic glyphs).

## Media (as built)
- `media.Device`: FFmpeg's Vulkan hwdevice on *our* VkDevice (our features/extensions;
  queues internally synchronized → FFmpeg's queue locks are no-ops).
- `media.File`: AVIOContext whose reads are io_uring SQEs.
- `media.Decoder`: picks the decoder with a Vulkan hwaccel (no software path); we
  supply the hwframes pool, so output images come from `gpu.Memory` (FFmpeg's DPB is
  its own). Frames are concurrent across decode/main/compute families. FFmpeg never
  uninits caller pools: `close` does.
- `media.Converter`: hardware YCbCr sampler (matrix, range, bit depth, chroma siting
  from the frame) → any storage image, following the AVVkFrame semaphore protocol.
  Verified against FFmpeg software decode + swscale (max delta 1) for H.264, HEVC,
  HEVC 10-bit, AV1 in the harness.
- `runtime.Video`: decode → convert into 3 dmabufs → `.external` layer, paced by pts on
  CLOCK_MONOTONIC via one io_uring timeout; the compositor scales.
- YCbCr is the **one** use of the descriptor-mapping API (spec: YCbCr samplers can't be
  in the sampler heap): `Shader.createWith(.ycbcr)` maps set 0/binding 0 to "heap slot
  from push offset 0" + embedded sampler. YCbCr descriptors take
  max(format count, samplerYcbcrConversionCount) slots (NVIDIA uses 3, reports 1).
- Validation: one allow-listed VUID (FFmpeg's COINCIDE DPB on NVIDIA), everything else fatal.

## Audio & A/V sync (as built)
- `audio.Context`: pw_loop polled through io_uring and iterated non-blockingly; all
  PipeWire callbacks run on the runtime thread (no locks).
- `audio.Stream`: f32 ring → PipeWire. Clock model from mpv's ao_pipewire: each
  `process` stamps its buffer with when its first sample is heard
  (pw_time.now + delay + queued + buffered); `clockAt(t)` = ring frame audible at t.
  Silence padding isn't ring content, so underruns never advance the clock. Streams
  connect inactive and start only once linked (Latency param, like mpv) — an active
  unlinked stream is pulled with nothing audible.
- `media.AudioDecoder`: FFmpeg + swresample → f32 at the stream format, io_uring input.
- `runtime.Player`: audio is master. Anchors (ring frame ↔ media time) only at
  discontinuities (start/loop/gaps). Video follows: commit when pts is within the
  learned commit→scanout latency of the audible media time; drop if a frame late
  (ffplay's slave-to-master scheme). Preroll: audio starts with the first frame shown.
- Measured (Bluetooth headset, ~240 ms device delay, OBS running): A/V offset at
  scanout mean < 1 ms, worst < 11 ms, no drops. Reference for future frame mixing
  against vsync: libplacebo `pl_queue`.

## Tooling is first class
- `tools/harness` (`zig build harness`): headless runner, part of `zig build test`. Cases render
  into GPU targets; goldens (`tests/golden/*.pam`) are uploaded and compared by a compute
  shader; pixels come back only for `--update` or failures (`<case>.actual.pam`).
- `tools/nurnami-ctl`: `png` (inspect goldens), `diff a.pam b.pam heat.png [tol]` (locate
  differences), `decode <file> <frame> out.png` (hardware decode + YCbCr), `device`.
- Test clips (H.264/HEVC/HEVC10/AV1) and their FFmpeg *software* reference frames are
  generated by build steps (ffmpeg CLI); harness video cases compare against those.
- `tools/common/pix.zig`: PAM/PNG/diff helpers shared by tools (not a runtime layer).
- Test fonts are pinned (Inter 4.1 in build.zig.zon) so text goldens are reproducible.
- `zig build test`: unit tests of each layer in isolation.

## Reproducibility
Vulkan-Headers, wayland-protocols, vulkan-zig are pinned by commit + hash in `build.zig.zon`.
