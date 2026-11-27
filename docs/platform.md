# Platform boundary (Wayland or headless)

## Why

The bugs caught in the editor (stuck landings, a playhead flicking back,
dead handles past a panel edge, a smart export hanging, tracks
overrunning fixed arrays) share one cause: they live where engines meet
(player ↔ compositor ↔ UI, export ↔ cut ↔ encoder) and were only ever
exercised by hand through a window. Unit tests covered parts with tiny
synthetic media; nothing ran real edit sequences end to end.

To test the real stack — runtime, player, compositor, shell, editor
workspace — without a desktop, the runtime must not depend on Wayland
directly. Not with `if (headless)` branches through it: the runtime talks
to a **platform**, and there are two complete platforms.

## The boundary

Everything the runtime needs from the outside world, as one interface
(`lib/platform`), each operation stated once:

| Concept | Contract (what the runtime relies on) |
|---|---|
| `Platform` | a loop-driven connection: dispatch, flush, the outputs (size, scale, refresh), the seats |
| `Surface` | a node of the surface tree: attach a buffer, position/size/source/scale, stacking (above/below siblings), sync/desync mode, colour description, commit; frame-ready and presentation feedback |
| `Window` | a toplevel: title, configure (size, fullscreen), close request, drops |
| `Presenter` | image slots for a surface (dma-buf + explicit sync on Wayland; plain images headless): next → draw → present, ready when a frame may be drawn |
| `Input` | pointer / keyboard / pen / data events, one queue — real devices or injected |
| `Audio` | output streams and the clock they keep (PipeWire, or a silent sink on the monotonic clock) |

Higher layers (`scene`, `runtime` layers, `Player`, `Compositor`,
`shell`, `editor`) only see these.

## The two platforms

- **wayland** — today's `lib/wl` + `lib/present` + PipeWire, behind the
  interface. Behaviour unchanged.
- **headless** — no socket, no compositor, no sound card:
  - outputs: one virtual output (size, scale, refresh chosen by the test);
  - surfaces keep their state; a commit takes effect at once; frame
    callbacks and presentation feedback come from a virtual vsync (60 Hz by
    default, or stepped by the test);
  - presenters draw into device images the test can read back;
  - input: events injected by the test into the same queue;
  - audio: a sink that consumes samples at the real rate on the clock (or
    stepped), so playback keeps time without sound.

The runtime holds `platform: Platform` (a tagged union of the two) and
calls through it; the dispatch is in one file.

## Scenario tests

`zig build test` gains scenario suites on the headless platform, driving
the real editor workspace: actions (edits, seeks, play, frame steps,
export), synthetic pointer input (drags on handles), assertions on the
published status (`Player.Status`, `Export` reports) and on outputs (the
composited frame, exported files). Every bug caught so far becomes a
scenario:

1. Thirds, first and last removed — the middle plays.
2. Cut, middle slid to 0 — plays from 0.
3. Rapid seeks, paused and playing — the playhead never jumps to 0.
4. Pause mid-frame, frame steps — exactly one frame each.
5. A project shorter than a second ends at its length.
6. A layer moved past the program's edge — its handles still scale it.
7. A clip moved onto another video track — its audio finds room.
8. Smart export of a cut — GOPs copied, only edges re-encoded; the report
   matches.
9. Many stacked tracks — they play and export (memory, waits).

## Steps

1. Define `lib/platform` interfaces from what the runtime uses today.
2. Move the Wayland implementation behind them (no behaviour change; the
   GUI suite and the editor as before).
3. Write the headless platform; `Runtime.create(.headless)`.
4. Scenario harness + the scenarios above, in the normal test suite.
