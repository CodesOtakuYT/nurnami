# nurnami

**A video editor and media toolkit that does its work on your graphics card.**

nurnami is a multi-track video editor for Linux. You drop in clips, arrange them on a
timeline, cut, trim, move and layer them, add titles, fades and transitions, colour
and blur effects, animate anything with keyframes, move a virtual camera over the
whole picture, record from your webcam — and export the result to an MP4. Decoding,
compositing, effects and encoding all run on the GPU, so scrubbing and playback stay
smooth even with 4K clips stacked on top of each other.

It is young and opinionated: it targets one kind of machine (an NVIDIA GPU on a
Wayland desktop) and asks for that hardware's newest features instead of carrying
compatibility paths. If you have that setup, it is fast; if you don't, it won't
start.

> Status: early and moving quickly. Expect rough edges and no stable file format yet
> (projects aren't saved to disk yet — export is how work leaves the editor).

## What you can do in the editor

- **Multi-track timeline** — any number of video and audio tracks, free placement,
  snapping, ripple delete, split, trim, copy / paste / duplicate, undo / redo.
- **Source and program monitors** — preview a file, mark in / out, insert or
  overwrite into the timeline; the program monitor is an infinite canvas you can zoom
  and pan, with on-picture handles to move, scale and rotate clips.
- **Look and effects** — brightness, contrast, saturation, colour temperature, blur,
  and focus regions (keep one area sharp, blur and darken the rest).
- **Transitions** — fades in / out, cross-dissolves, dip to black; audio crossfades
  with them.
- **Titles** — text clips with size, colour and a backing box; double-click a title
  in the picture to edit its words.
- **Keyframes** — animate position, scale, rotation, opacity, the look, blur and
  focus with smooth (Catmull-Rom), linear or hold keys.
- **Virtual camera** — pan, zoom and roll over the whole composition, keyframed.
- **Webcam recording** — preview your camera and record it with your microphone
  straight into the media bin.
- **Audio** — waveforms drawn on the GPU, per-track gain and mute, fades.
- **Export** — the finished timeline to an H.264 / AAC MP4, rendered in the
  background while you keep editing.

### Keyboard

| Key | Action | Key | Action |
|---|---|---|---|
| Space / K | play / pause | J / L | back / forward 5 s |
| ← / → or , / . | step a frame | Shift+← / → | back / forward 1 s |
| Home / End | start / end | Shift+L | loop |
| B | split at the playhead | I / O | trim start / end to the playhead |
| Delete | remove | Shift+Delete, Backspace | remove and close the gap |
| Alt+← / → | nudge the selection a frame | S | snapping on / off |
| Ctrl+C / X / V / D | copy / cut / paste / duplicate | Ctrl+A | select all |
| Ctrl+Z, Ctrl+Shift+Z / Ctrl+Y | undo, redo | Ctrl+E | export |
| T | add a title | Shift+K | keyframe at the playhead |
| [ / ] | previous / next keyframe | Shift+F | fit the program monitor |
| Ctrl+= / − / 0 | timeline zoom in / out / fit | Esc | deselect |

Mouse: the wheel zooms (toward the pointer) in the timeline and the program monitor;
Shift+wheel scrolls the timeline; middle-drag pans the program monitor; click a clip
to select it and jump the playhead there; drag to move, drag edges to trim, Alt to
move a linked clip alone.

## Requirements

- Linux with io_uring, a Wayland desktop (developed on KDE Plasma).
- An NVIDIA GPU with a recent proprietary driver: Vulkan 1.4 with descriptor heaps,
  Vulkan Video decode / encode, cooperative matrices, optical flow (developed on an
  RTX 3050).
- PipeWire for audio and cameras.
- [Zig](https://ziglang.org/download/) master (see `minimum_zig_version` in
  `build.zig.zon`).
- System libraries — on Arch: `ffmpeg freetype2 harfbuzz icu libunibreak liburing
  libxkbcommon wayland pipewire shaderc vulkan-headers vulkan-icd-loader`.

## Try it

```sh
zig build editor-media                      # a set of varied test clips → zig-out/editor-media
zig build edit -- zig-out/editor-media/*    # the editor, with them in its media bin
```

Or open your own files: `zig build edit -- clip1.mp4 clip2.mkv music.flac`.

---

## For developers

nurnami is a stack of Zig libraries on Vulkan, Wayland, PipeWire and io_uring, with
the editor as its main application. Everything below the windowing layer runs
headless, which is how the test suite runs.

### Principles

- **GPU first.** Decode (Vulkan Video through FFmpeg on our own `VkDevice`), YCbCr
  conversion, compositing, effects, waveforms, text, vector graphics and encode are
  GPU work; the CPU parses and marshals. Zero copies between decode, compositing and
  presentation (dma-bufs with explicit sync to the compositor).
- **No fallbacks.** Required Vulkan features and Wayland globals are asserted at
  start-up; there are no "if supported" branches.
- **Strict layering.** Each library imports only layers below it (enforced by
  `build.zig`); features live in libraries, applications stay thin.
- **Centralized ownership.** One memory allocator, one descriptor heap, one image
  type; explicit state machines instead of scattered flags.

### Layout

| Path | What |
|---|---|
| `lib/sys` | io_uring event loop, eventfds, DRM syncobj / sync_file, time |
| `lib/gpu` | Vulkan instance / device, memory, images, descriptor heap, shaders, recorders, colour conversion, glyph / shape quads |
| `lib/wl`, `lib/present` | Wayland client and protocols; presenting GPU images as Wayland buffers with explicit sync |
| `lib/pipewire`, `lib/audio` | PipeWire on the io_uring loop; playback and capture streams |
| `lib/capture`, `lib/portal`, `lib/dbus` | screen capture (portal + dma-bufs) and cameras via PipeWire |
| `lib/container` | FFmpeg demux / mux (packets only) |
| `lib/media` | decode, encode, edit lists, playback, audio mix, compositing (`composite.comp`), thumbnails, GPU waveforms, frame interpolation |
| `lib/text`, `lib/vector`, `lib/flex` | shaping and GPU glyphs (HarfBuzz / FreeType / SheenBidi), vector graphics (ThorVG import, GPU raster), flexbox layout (Yoga) |
| `lib/ml`, `lib/fft`, `lib/annotate` | cooperative-matrix kernels and optical flow, GPU FFT, drawing over video |
| `lib/formats`, `lib/geom` | pixel-format tables (DRM / Vulkan / SPA), geometry |
| `lib/ui` | an immediate-mode UI library (widgets, docking, text input) drawn on the GPU |
| `lib/scene`, `lib/runtime` | views, input routing, windows and layers, players and the compositor |
| `lib/timeline` | the editing model: projects, tracks, clips, transforms, keyframes, undo — pure data |
| `lib/editor` | editing sessions on the runtime: the project session, timeline widget, titles, scene evaluation, export, camera recording |
| `app/editor`, `app/player` | `nurnami-edit` and `nurnami-play` |
| `tools/*` | probe, remux, transcode, record, interpolation eval, a headless harness |

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for the design in depth.

### Build steps

| Step | What |
|---|---|
| `zig build` | build everything into `zig-out/bin` |
| `zig build test` | headless tests of every non-GUI layer (no windows, no audio) |
| `zig build test-gui` | tests that open windows or play audio |
| `zig build check` | compile all tests and executables, run nothing |
| `zig build edit -- <files>` | the editor |
| `zig build play -- <file>` | the video player |
| `zig build record -- <out.mkv>` | record the screen and audio, encoded on the GPU |
| `zig build transcode -- <in> <out>` | GPU transcode (Vulkan decode → encode) |
| `zig build probe -- <file>` / `remux -- <in> <out>` | container inspection / stream copy |
| `zig build eval -- <file>` | frame interpolation quality (PSNR) |
| `zig build editor-media` | generate test clips for the editor |

Shaders are GLSL under each library's `shaders/`, compiled with `glslc` by the build
and embedded. Dependencies (Vulkan headers, vulkan-zig, Wayland protocols, Yoga,
ThorVG, SheenBidi, Inter, Lucide icons) are fetched by the Zig package manager.

### Contributing

Issues and pull requests are welcome. Keep to the principles above: put features in
the library they belong to, add a headless test for new behaviour (GPU tests run on
the real device), and keep `zig build test` green.

## License

[Apache License 2.0](LICENSE). Third-party components and their licenses are listed in
[NOTICE](NOTICE).
