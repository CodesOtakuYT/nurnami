# Vulkan without the furniture: building a runtime on 2026-era extensions

*Notes from building nurnami — a video/graphics/compute runtime in Zig for one
machine: an RTX 3050 (Ampere, GA107), NVIDIA 620.x, KDE Plasma on Wayland.*

Most Vulkan code you read today is shaped by constraints that no longer exist on a
current desktop driver: render passes, pipeline layouts, descriptor set layouts and
pools, image layout tracking, staging buffers for every texture upload, a fence per
frame, and an external queue mutex. Vulkan 1.4 plus a handful of recent extensions
removes almost all of that. This post is what it was actually like to build on that
reduced surface: what disappeared, what it cost, and where the sharp edges were.

The ground rule shaped everything: **no fallbacks**. Every extension and feature we
rely on is declared in one file (`lib/gpu/features.zig`) and asserted at device
creation. If the device can't do it, we stop. That single decision is what makes the
rest of this post possible — there is no "if descriptor heap then … else
descriptor sets" anywhere, so the simple path is the only path.

---

## The extension set

| Area | What we use | What it replaced |
|---|---|---|
| Layouts | `VK_KHR_unified_image_layouts` (+ video) | every layout transition we used to track |
| Descriptors | `VK_EXT_descriptor_heap`, `VK_KHR_shader_untyped_pointers` | set layouts, pools, pipeline layouts, push descriptors |
| Shaders | `VK_EXT_shader_object` | pipelines and pipeline caches |
| Uploads | `VK_EXT_host_image_copy` (core 1.4) | staging buffers + copy commands for textures |
| Sync | timeline semaphores, sync2 (core) | fences, binary semaphores (except at process boundaries) |
| Queues | `VK_KHR_internally_synchronized_queues` | our own per-queue mutex |
| Memory | `VK_EXT_memory_budget`, Resizable BAR | guessing |
| Interop | dma-buf, DRM format modifiers, `VK_EXT_queue_family_foreign`, external semaphore/memory fds | — |
| Video | `VK_KHR_video_{decode,encode}_*`, `VK_KHR_video_maintenance1` | CUDA/NVDEC, VA-API |
| Introspection | `VK_KHR_pipeline_executable_properties` | guessing again |
| Compute | `VK_KHR/NV_cooperative_matrix(2)`, `VK_KHR_shader_bfloat16`, `VK_NV_optical_flow` | (planned workloads) |

Everything below is about the first nine rows; the ML/optical-flow extensions are
enabled and asserted but their workloads are still ahead of us, so I won't pretend to
have experience with them yet.

---

## Unified image layouts: the biggest deletion

`VK_KHR_unified_image_layouts` lets every image live in `VK_IMAGE_LAYOUT_GENERAL`
for every use — sampling, storage, color attachment, transfer, and (with the video
variant) video decode/encode. The driver promises no performance penalty.

What that deletes is not just a few barriers. It deletes *state*: there is no "what
layout is this image in right now" anywhere in the program. Barriers become purely
about execution and memory dependencies, which is what they should have been. In
nurnami a barrier is a pair of scopes:

```zig
gpu.barrier(cmd, gpu.Scope.compute_write, .{ .stage = .{ .copy = true }, .access = .{ .transfer_read = true } });
```

There's still exactly one place where a layout appears: the very first use of a
freshly created image (`UNDEFINED → GENERAL`, `Image.initBarrier`), and frames handed
to us by FFmpeg, whose layout field we read and transition from. Everything else is
GENERAL forever.

The video variant matters more than it sounds: FFmpeg's Vulkan decoder tracks its own
layouts per `AVVkFrame`, and the moment we take a decoded frame we transition it to
GENERAL once and stop caring.

## Descriptor heaps: indices all the way down

`VK_EXT_descriptor_heap` is the most radical change. There are no descriptor sets.
There's a resource heap and a sampler heap — plain buffer memory — and you write
descriptors into it with `vkWriteResourceDescriptorsEXT`. Shaders index it directly:

```glsl
layout(descriptor_heap) uniform texture2D textures[];
layout(descriptor_heap) uniform writeonly image2D images[];
layout(push_constant, scalar) uniform Push { uint src; uint dst; ... } p;
// ...
texelFetch(textures[p.src], at, 0)
```

Buffers don't get descriptors at all: with untyped pointers and buffer device
addresses, push data carries a 64-bit address and the shader dereferences it.

The result is that "binding" a texture is writing a `u32` into push data. Our whole
descriptor management is `gpu.Heap`: slot allocation (TLSF ranges, see below), a
generation per slot so stale indices panic instead of reading someone else's texture,
and `bind(cmd)` once per command buffer.

**Sharp edge 1 — non-uniform indexing is still a feature.** Our instanced quad shader
indexes `textures[nonuniformEXT(tex)]` per instance. With the heap you might think
that's free; it isn't — `shaderSampledImageArrayNonUniformIndexing` must be enabled,
and validation tells you so the first time you draw. Easy to fix, easy to forget
because nothing else about the heap feels like descriptor indexing.

**Sharp edge 2 — YCbCr samplers can't live in the heap.** Hardware YUV sampling
(`VkSamplerYcbcrConversion`) needs an *immutable* sampler, and the heap has no way to
express one. The extension's answer is the descriptor **mapping** API: you tell the
shader object "set 0, binding 0 is the resource-heap slot whose index is the u32 at
push offset 0, sampled with this embedded sampler". We use mapping for exactly that
one case and nothing else. It works well, but it's a second descriptor model living
next to the first, and that's worth keeping contained.

**Sharp edge 3 — a YCbCr descriptor is bigger than the driver says.** The format query
said NV12/P010 descriptors take one heap slot. Writing one into a 1-slot run quietly
clobbered the *next* slot — a neighbouring texture turned into garbage. The fix:
reserve the larger of the per-format `combinedImageSamplerDescriptorCount` and the
device-wide `samplerYcbcrConversionCount` (3 on this driver). The spec only promises
the written range is *at least* the reported size; treat the reported size as a
lower bound.

## Shader objects: no pipelines, and one thing you lose

`VK_EXT_shader_object` lets you create a vertex shader, a fragment shader and a
compute shader as independent objects, bind them, and set *all* graphics state
dynamically. Combined with descriptor heaps it means there is no pipeline layout, no
pipeline, no pipeline cache, no render pass — a draw is:

```zig
gpu.Shader.bindGraphics(cmd, quads.shaders);
gpu.Shader.defaultGraphicsState(cmd, area);   // viewport, blend, cull, … all dynamic
cmd.draw(6 * n, 1, 0, 0);
```

with dynamic rendering (`vkCmdBeginRendering`) around it. Our entire 2D layer — text,
rectangles, rounded corners, video frames — is one instanced-quad shader pair.

What you lose: **introspection**. `VK_KHR_pipeline_executable_properties` gives you
register counts, shared memory, spills and code size — per *pipeline*. Shader
objects have no equivalent query. We wanted those numbers in our debug overlay, so
every shader is also compiled once into a throwaway pipeline with
`CAPTURE_STATISTICS` (same SPIR-V, same descriptor mapping, layout-less via the
descriptor-heap pipeline flag), its statistics read, and the pipeline destroyed. It's
the driver's best equivalent, not a guarantee the shader object's machine code is
identical. Numbers from this card, for the record:

| shader | registers | occupancy (by registers) | stack | code |
|---|---|---|---|---|
| `quad.vert` | 27 | 48/48 warps | 0 | 1.4 KB |
| `quad.frag` | 16 | 48/48 | 0 | 1.5 KB |
| `rgb_to_yuv.comp` | 29 | 48/48 | 0 | 5.3 KB |
| `yuv_to_rgba.comp` | 16 | 48/48 | 0 | 1.3 KB |

**Driver quirk:** "Local Memory Size" is reported as 2^36 bytes per thread for every
shader, including ones that obviously use none. We display everything else and leave
that one out.

## Host image copy: textures without staging

Core in 1.4: `vkCopyMemoryToImage` writes pixels from a CPU pointer straight into an
optimal-tiled image. Our glyph atlas, test textures and anything small and CPU-born
use it: no staging buffer, no command buffer, no fence. The atlas uploads only the
rectangles added since the last sync, per device.

It doesn't replace GPU copies for bulk or per-frame data — for that we have a
per-recorder **upload ring** (see memory, below) — but it removed an entire category
of plumbing for "I have some pixels, put them on the GPU".

## Timelines everywhere, fences nowhere

Every queue submission signals the recorder's timeline semaphore at the next value.
Waiting is "wait for value N". The CPU never waits on a fence; it doesn't own any.
Everything with a lifetime hangs off a timeline value:

- command buffers are pooled per recorder and reused when their value completed;
- the upload ring tags each region with the value of the submission that reads it and
  reclaims it when the timeline passes;
- **one removal queue** (`gpu.Retire`) frees any resource "after timeline T reaches
  N" — images, buffers, shaders, descriptor slots — without blocking;
- timestamp queries are read back only once their submission's value completed, so
  the debug overlay's GPU-time graph never stalls a frame.

The one place binary semaphores survive is the process boundary (below).

## Internally synchronized queues

`VK_KHR_internally_synchronized_queues` is small and lovely: request the queue with
`INTERNALLY_SYNCHRONIZED` and the driver serializes `vkQueueSubmit2` for you. Our
decode thread and the render thread submit to the same queue family with no mutex of
ours. One fewer lock that only existed because the API made us.

## Memory: ReBAR, megabuffers, TLSF, and the budget

With Resizable BAR, all of VRAM (6 GiB here) is host-visible *and* device-local. We
made ReBAR a requirement and checked it at startup; without it a 256 MB window would
make the rest of this design fall over.

- **Buffers are ranges of megabuffers.** `gpu.Arena` keeps 64 MB blocks per class
  (mapped storage, GPU-only, descriptor-heap memory); a `Buffer` is
  `{offset, size, device address, mapped slice}`. Nobody calls `vkAllocateMemory`
  for a buffer.
- **Images are ranges of shared blocks too** — unless the driver says otherwise.
  `VkMemoryDedicatedRequirements` is asked per image; NVIDIA wants dedicated memory
  for large render targets and video surfaces, and exported dma-bufs must be
  dedicated by definition. Everything else is bound at an offset in a 64 MiB block.
  (FFmpeg's `AVVkFrame` has an `offset[]` field; it must be filled in when you do
  this.)
- **The range math is one pure allocator**: TLSF (two-level segregated fit) — O(1)
  alloc via two find-first-set on size-class bitmaps, O(1) free with neighbour
  coalescing, allocation handles instead of offset lookups, nodes from a fixed pool
  so alloc/free never allocate. It serves megabuffer blocks, image blocks and
  descriptor-heap slots alike.
- **`VK_EXT_memory_budget`** tells you what the driver will let *this process* use,
  which is the honest number for an overlay bar. On this machine: ~5 GiB budget out
  of 6 GiB.

## Crossing the process boundary

Here is where "modern Vulkan" meets "modern Linux", and where most of the debugging
time went.

**dma-buf + DRM format modifiers.** Swapchain images are our own images, allocated
with `VK_EXT_image_drm_format_modifier` from the modifier list the compositor
advertises (dmabuf feedback), exported as dma-buf fds and wrapped in `wl_buffer`s.
Screencast frames from PipeWire go the other way: imported dma-bufs, acquired from
`VK_QUEUE_FAMILY_FOREIGN_EXT` with a barrier every frame because the producer wrote
them since we last looked.

**Explicit sync with the compositor.** `linux-drm-syncobj-v1` wants DRM timeline
syncobjs. The tempting path — export our Vulkan timeline semaphore as an opaque fd
and hand it over — does not work: KDE rejects the import ("Importing timeline
failed"), because an opaque Vulkan semaphore fd is *not* a DRM syncobj. What works,
and what NVIDIA's own EGL Wayland platform does: create the timeline syncobjs on the
DRM render node ourselves, export render completion from Vulkan as a **sync_file**
(binary semaphore, `SYNC_FD`), and import that sync_file into the acquire point.
Release goes back the same way: the compositor's release point becomes a sync_file
that a GPU-side wait consumes. The CPU never blocks on either.

**Implicit → explicit.** PipeWire screencast buffers carry implicit sync. We export
the dma-buf's read fence as a sync_file (`DMA_BUF_IOCTL_EXPORT_SYNC_FILE`) and import
it into a binary semaphore our submission waits on. Same primitive, other direction.

## Vulkan Video through FFmpeg

We don't drive `VkVideoSession` by hand; FFmpeg's Vulkan hwaccel does, on **our**
`VkDevice`. That's the important part: decoded `AVVkFrame`s are images allocated by
our memory allocator, on our queues, so a decoded frame is sampled in place by a
hardware YCbCr sampler — no copy, no interop.

What we learned:

- **You own the frame protocol.** Each `AVVkFrame` has a timeline semaphore and a
  value. Lock the frame, wait at `sem_value`, signal `sem_value + 1`, write the new
  value and layout back, unlock. Get any of that wrong and FFmpeg's next decode races
  your read.
- **Encode is the same in reverse.** Our RGB→Y'CbCr compute shader writes straight
  into the encoder's NV12/P010 source frame through per-plane storage views (R8 /
  R8G8 or R16 / R16G16 with `MUTABLE_FORMAT | EXTENDED_USAGE`). 4K transcode ran at
  ~128 fps on this card end to end on the GPU.
- **Validation noise from the library.** FFmpeg trips
  `VUID-VkVideoBeginCodingInfoKHR-flags-07244` (a coincide-DPB case on NVIDIA). We
  log it once as a known external message rather than letting it drown real ones.
- **Color is your job.** The decoder gives you matrix, range, chroma siting and
  transfer; Vulkan's YCbCr conversion handles matrix/range/siting in the texture
  unit. Transfer functions (PQ, HLG, gamma) are still shader math — ours lives in one
  GLSL include, used by both directions of the conversion.

## Validation as a design tool

Debug builds run with validation **and synchronization validation** on. Sync
validation is the reason fine-grained barriers (`Scope` pairs instead of
`ALL_COMMANDS`) are practical: when you get a scope wrong it tells you which access
raced which. Our tests run headless with validation on and fail on any unexpected
message; the one known external message (above) is allow-listed by VUID.

## What I'd tell someone starting today

1. **Pick a driver floor and assert it.** Every optional path you don't write is a
   bug you don't have. The modern extensions are designed to be *the* path, not an
   alternative.
2. **Unified layouts + descriptor heap + shader objects are a package.** Each is
   nice; together they remove the three biggest sources of boilerplate and state.
3. **Keep the old models contained.** We still need one descriptor mapping (YCbCr),
   one image layout transition (first use), binary semaphores (process boundary),
   and pipelines (statistics only). Each lives in exactly one place.
4. **Timeline values are the universal lifetime.** Once everything — command
   buffers, upload regions, deferred frees, queries — is keyed on "the GPU passed
   N", the CPU side stops waiting.
5. **Trust the spec's "at least", not the driver's number.** The YCbCr descriptor
   size and the local-memory statistic both taught that.
6. **The process boundary is still Linux, not Vulkan.** dma-buf, DRM syncobjs and
   sync_files are where the real integration work is; Vulkan's external-object
   extensions are the adapters, and you have to know which adapter the other side
   actually speaks.
