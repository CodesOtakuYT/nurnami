# Whole-codebase review (2026-11-27)

Seven parallel reviews covering every module (~47k lines). Each finding has
file:line, the defect, a triggering scenario, and a fix.

| Area | Report | Critical | Major | Minor |
|---|---|---|---|---|
| Editor model: session, timeline, store | [editor-model.md](editor-model.md) | 1 | 13 | 19 |
| Editor interface, shell, ui | [editor-ui.md](editor-ui.md) | 2 | 9 | 15 |
| Compositing and drawing | [compositing.md](compositing.md) | 1 | 5 | 7 |
| Media and audio | [media-audio.md](media-audio.md) | 0 | 8 | 22 |
| Runtime, platform, GPU | [runtime-platform.md](runtime-platform.md) | 1 | 7 | 13 |
| System and tooling | [sys-tools.md](sys-tools.md) | 1 | 11 | 27 |
| Other apps | [apps.md](apps.md) | 1 | 6 | 16 |
| **Total** | | **7** | **59** | **119** |

## Criticals

1. Link groups corrupt after reopening a project (link counter not saved).
2. In-place title editing gets stuck (Escape and clicks elsewhere never end it).
3. Players destroyed inside the UI frame (New project, Don't save, camera open).
4. Every keystroke in a title becomes a saved source plus a ~16 MB GPU image
   (and the focus ring painted solid over the title: the "orange title").
5. GPU descriptors released while frames may still read them (layer retire).
6. Build-cache trimming deletes outputs Zig still reuses (age by write time).
7. Player use-after-free when opening the next file fails.

## Patterns behind most findings

- Live previews stored as model data (title drafts, shape slider releases).
- One concept stored twice (shape size in ShapeStyle and Transform.stretch;
  "which clip a lane shows" written three times; source↔timeline time
  conversion in seven places).
- One user action applied as several undo steps; no-op edits recorded.
- GPU resources freed immediately instead of through the existing retire queue.
- State changed from many places instead of explicit ops; UI deriving status.
- Apps (player) re-implementing what lib/shell and lib/store provide.
