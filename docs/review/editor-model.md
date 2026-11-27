# Review: editor model (ProjectSession, Scene, tracks, timecode, scenarios, lib/timeline, lib/store)

This review was read-only. Every finding below was checked by reading the code paths involved. Line numbers are as of commit bef1083.

## Critical

### C1. Link ids collide after a project is reopened, so unrelated clips start moving together
- `lib/editor/ProjectSession.zig:134` (`next_link: u64 = 1 << 40`), `:1005` `newLink`, `lib/timeline/save.zig:33-41` (no link counter is saved).
- **What's wrong:** `next_link` exists only in the session. It is not saved, and it is not derived from the links already in a loaded project. `replace()` (`:269`) does not reset it from the new project either. Every new session hands out `1<<40 + 1`, `+2`, … again.
- **Scenario:** In session 1, place a file (link `L = 1<<40+1`) and save. In session 2, open the project and place another file, or split a linked pair. `newLink()` returns `1<<40+1` again, so the new clips join the old group. From then on, moving, trimming, splitting or deleting one moves the other too (`expand`/`group`). Once saved, the corruption is permanent.
- **Fix:** Make the link counter project state. Either add `next_link` to `Project`, snapshot and save it like `next_id`, or have `Project` hand out links (`p.newLink()`), with `load` checking `next_link > max(link)`. Remove the counter from the session.

## Major

### M1. One user action becomes several undo steps (and a refusal leaves partial changes)
- `ProjectSession.zig:1257-1259` (`.place`), `:1288-1292` (`.add_text`), `:1325-1329` (`.add_shape`), `:1553-1556` (`editSpan`), `:1656-1659` (`pasteAt`), `:1108-1115` (duplicating graphics: `add_track`, `place` and `set_keys` are each a separate `p.apply`, per clip).
- **What's wrong:** A new track is added with its own `p.apply(.add_track)` before the `applyAll` of the real edit. Duplicating graphics applies 2 to 3 edits per selected clip one by one.
- **Scenario:** Select two titles and press Ctrl+D. That makes up to 6 undo steps, and the first Ctrl+Z only removes the keys of the last copy. Paste into a timeline with no free track, and the paste is refused (e.g. `Overlap`). The new empty track stays behind, and undo says something was done.
- **Fix:** Collect every edit, `add_track` included, into one list and send it through a single `applyAll`. `.move` (`:1209-1216`) already does this. Better still, make `Project` take a compound edit, so the session cannot build an op out of several steps.

### M2. Copy/paste and duplicate drop keyframes
- `ProjectSession.zig:966-975` (`Copied` has no `keys`), `:1067`, `:1667`.
- **Scenario:** Animate a video clip's scale, then press Ctrl+C, Ctrl+V (or Ctrl+D on a non-graphic clip). The copy is static. Duplicating a graphic does keep its keys (`:1115`), so the two duplicate paths behave differently.
- **Fix:** Add `keys: Project.Keys` to `Copied`, and add `keys` to `Edit.place`, so a clip with its keys is placed in one edit. That also removes the separate `set_keys` step in M1. Keys are in source time, so they stay valid unchanged.

### M3. Insert re-links split right parts with `link ^ 0x5a5a`
- `ProjectSession.zig:1572`.
- **What's wrong:** The right part's link is derived by XOR, which undoes itself. Inserting twice inside the same clip gives `(L^K)^K = L`, so the second right part rejoins the left part's group. `L^K` can also equal an existing link.
- **Scenario:** Insert a span at 2 s into a linked A/V clip, then insert again at 6 s inside the right part. The far-right pieces now share link `L` with the leftmost pieces. Dragging the leftmost video drags the far-right audio.
- **Fix:** Use the same `links` map with fresh links that `.split` uses (`:1028-1038`), from the project-owned counter (C1).

### M4. Overwrite unlinks the right halves of linked clips
- `ProjectSession.zig:1593` (`.split = .{ .clip = c.id, .at = end }`, so `right_link` defaults to 0).
- **Scenario:** Overwrite a span in the middle of a long A/V clip. The video and audio right parts after the span get `link = 0`. Moving the video afterwards leaves its sound behind.
- **Fix:** Give right parts a shared fresh link per original link, as `.split` does. Also drop the dead `next += 1` at `:1594`.

### M5. Insert and ripple-delete leave markers and camera keys behind
- `ProjectSession.zig:1563-1583`, `lib/timeline/Project.zig:886-893` (ripple only shifts later clips on the same track). Markers (`Project.zig:151`) and camera keys (`:366`) are in timeline time.
- **Scenario:** Animate a camera push-in at 10 s with a marker at 10 s, then insert 3 s at 5 s. The content moves to 13 s, but the camera move and the marker stay at 10 s. Ripple delete has the same problem in the other direction.
- **Fix:** Make insert and ripple their own `Project` edits that shift everything after the point: all tracks, markers and camera keys. Then the rule lives in the model, not in a session loop.

### M6. Live typing and style sliders turn every intermediate state into a permanent source
- `ProjectSession.zig:434-445` (`previewText` calls `textSource` calls `Project.addText` on every keystroke), `:1337` (each `set_shape` calls `addShape`), `Project.zig:597-608`.
- **What's wrong:** Sources only grow. Typing "Hello world" creates 11 text sources, and each shape slider release makes another shape source. They are saved to disk (`save.zig:64-74`), kept in `thumbs/sizes/deeps/waves`, and copied for every export (`:726-735`). The preview state is being stored as model data.
- **Fix:** Store a drawn clip's words and style on the clip (or as clip data inside the `Edit`), not as a shared `Source`. Keep live previews entirely in session state (`live_text` holding the words). This also fixes M7.

### M7. Shape size is stored twice: `ShapeStyle.w/h` and `Transform.stretch_x/y`
- `Project.zig:46-57` and `:82-84`. The style panel edits `w/h`; the on-canvas handles and the inspector "Width/Height" sliders (`panels.zig:418-419`, `:688-689`) edit `stretch_x/y`.
- **Scenario:** Drag a rectangle's side handle to make it twice as wide (`stretch_x = 2`), then set the style width to 0.6. The shape is now 1.2 canvas widths, and the two "width" controls disagree. Reset in the inspector clears one but not the other. The handle drag also divides by `st.w`, which mixes the two.
- **Fix:** Choose one owner. Either the shape size is `w/h` and the handles edit the style, or the size is the transform and `ShapeStyle` drops `w/h`. Migrate on load.

### M8. `replace()` keeps stale `live_text` / `live_style` from the old project
- `ProjectSession.zig:284-285` (resets `live` and `live_camera` only).
- **What's wrong:** `live_text` holds a `ClipId` and a `SourceId` from the old project. Clip ids restart from the loaded file's `next_id`, so the id can match a clip in the new project. `imageAt` (`:617-619`) and `prepareTexts` (`:628`) then index `project.sources.items[src]` with the old `SourceId`. That shows the wrong title, or is out of bounds when the new project has fewer sources.
- **Scenario:** Start typing a title (the panel calls `previewText`), and New or Open replaces the project before the text is committed or escaped. Whether this happens depends on whether the panel's text field always ends first; the model itself does not prevent it.
- **Fix:** Put all `live_*` previews in one struct and reset it in one place (`replace`, `undo/redo`, `followSettings`). Validate the clip and source on read.

### M9. Re-importing a file that was removed from the bin silently does nothing
- `Project.zig:590-593` (`addSource` dedupe ignores `removed`), `ProjectSession.zig:1719-1720` (`if (id < before) continue; // already in`), `panels.zig:71` (removed sources are hidden).
- **Scenario:** Remove `a.mp4` from the bin, then drag it in again. Nothing happens and no message is shown, and the file cannot be got back except with Ctrl+Z. The text and shape dedupe (`addText`/`addShape`) also reuses removed sources.
- **Fix:** When the dedupe hits a removed source, apply `.set_removed = false` (undoable) and report "Restored".

### M10. With a fade-out (or fade-in), a dissolve's outgoing (or incoming) picture vanishes
- `lib/editor/Scene.zig:54-57`, together with `clipOn` (`:35-41`), which shows clip `a` past its end and `b` before its start.
- **What's wrong:** During the second half of a dissolve, `t > a.end()`, so `left < 0`, and `fade_out > 0` clamps opacity to 0. Likewise `sec < 0` blanks `b` for the first half when it has a fade-in. Audio handles this case: `build` replaces the fade with `2*half` (`ProjectSession.zig:903`). Video does not.
- **Scenario:** Clip A has `fade_out = 1` and `dissolve = 1`. At the cut, A drops to 0 while B is at 50%, so the frame dips or flashes.
- **Fix:** When a lane is inside a dissolve, apply the dissolve ramp only, as audio does. The built `Dissolve` can say whether fades are overridden.

### M11. Document: a cancelled "Save before quit/new" quits later on an unrelated save
- `lib/store/Document.zig:167-175`, `:224-247`.
- **What's wrong:** `answer(.save)` sets `after_save` and opens Save As. If the dialog is cancelled, `tick` clears `dialog`/`pending` but not `after_save`. The same happens when `save()` throws at `:171`.
- **Scenario:** Press Quit, answer "Save", cancel the dialog, and keep working. The next successful Save As quits the app (or resets the document, for `.new`).
- **Fix:** Make the dialog state machine own `after_save`: clear it on cancel and on failure. Better, fold `pending`, `asking` and `after_save` into one explicit state enum.

### M12. Document: autosave overwrites the crash-recovery file before the user decides about it
- `Document.zig:90-91`, `:254-258`, `:271-278`, `:280-286`.
- **What's wrong:** The recovered file and the autosave target are the same path (`recovery.<ext>`). `dropRecovery` protects it, but `autosave` does not.
- **Scenario:** After a crash the app offers recovery. The user edits something else first. 30 s later, autosave replaces the recovered work. If two editor instances run, they share the file too: the second one reports the first one's live autosave as "recovered", and each one's clean exit deletes the other's.
- **Fix:** Autosave to a per-run name (pid or time), and treat any leftover file as recovered. Never write over `recovered`.

### M13. Typing a large time crashes the editor
- `lib/editor/timecode.zig:156-158` (`@intFromFloat(@round(v * S))` with v up to f64 max), `:136-141` (unchecked `* 3600 * S` on parsed i64s).
- **Scenario:** Type `1e12` or `99999999999:00` in the go-to-time field. That is an integer-overflow panic in safe builds and undefined behaviour in release builds.
- **Fix:** Bound the values (e.g. `v > max_seconds` returns null) and use `std.math.mul` with overflow checks. While at it, reject signed components (`whole` accepts `"1:-30"`).

## Minor

1. **A keyed clip's fade/dissolve edit doesn't follow to linked clips.** `ProjectSession.zig:1465-1477` returns before the link propagation at `:1485-1495`. Changing the fade-out of an animated video leaves its audio unfaded. Fix: share the propagation between both paths.
2. **The UI derives dissolves from intent instead of the built result** (published-status rule). `tracks.zig:495-499` draws the bow-tie from `xf.dissolve` even when `dissolveHalf` made it 0 (no adjacent clip, a drawn clip, not enough footage) or clamped it. Fix: draw from `s.dissolves`.
3. **Source↔timeline mapping is open-coded.** `ProjectSession.zig:528`, `:1361`, `:1385`, `:1435`, `:1454`, `:1469` and `tracks.zig:486` all write `c.in + (t - c.at)` or `c.at + (k.t - c.in)`. `Clip.sourceAt` exists, but there is no inverse. Fix: add `Clip.timelineAt` and use both everywhere.
4. **`add_text` and `add_shape` repeat the same "topmost free video track" search** (`:1280-1291`, `:1318-1328`). `trackWithRoom`, `pasteAt.free` and `roomFor` are three more overlap checks besides `Track.overlaps`. Fix: one `Project` query, e.g. `freeTrack(kind, at, len, {topmost})`.
5. **Two timeline models.** `lib/timeline/root.zig` (single-track `Edit`/`Clip`/`Source`/`min_clip`/undo, used by `Session.zig`/`strip`) and `Project.zig` duplicate the same concepts. `ProjectSession` even borrows `Note`/`Host` from `Session`. Consider expressing the single-track mode as a one-track `Project`.
6. **Dragging a trim-in edge to the far left is refused instead of stopping at 0.** `tracks.zig:430` clamps to `c.at - c.in`, which is negative when `in > at`. Snapping is also applied after the clamp, so a snap can push the edge back out of range (`OutOfRange`/`TooShort`). The trim-out edge at `:436` has the same snap-after-clamp issue. Fix: clamp to `max(0, …)` after snapping.
7. **A move snaps to the dragged clip's own linked partner,** which moves with it (`tracks.zig:420-421`, `except = c.id` only). Fix: exclude the whole moving set.
8. **A fade-node drag previews the whole transform at the playhead** (`tracks.zig:400-404`), so the clip's keyframe animation freezes while you drag.
9. **Duplicating a non-graphic clip overwrites the user's clipboard** (`:1122` `s.apply(.copy)`).
10. **Paste/place onto a removed source is allowed** (`Project.check .place` doesn't check `removed`). Copy, remove the file from the bin, then paste: the clip comes back without its file in the bin.
11. **Load trusts the file.** `save.zig:146-160` doesn't check sorting or overlap, track kind against source, `Transform.valid`, `in >= 0`, `out <= duration`, or `next_id > max clip id`. A hand-edited or older file with a stale `next_id` gives duplicate clip ids. Duplicate key times are silently merged (`put(..., 0)`), and markers past 256 are silently dropped (`:158`). Fix: check each loaded item with the same `check` logic `apply` uses.
12. **A split copies every key to both halves** (`Project.zig:880-882`), including keys outside each half. Repeated splits fill the 32-key cap with invisible keys. Consider keeping one key on each side of the span and dropping the rest.
13. **Undo back to the saved state still shows "unsaved"**, because `Document.dirty` compares a counter that only grows (`Document.zig:105`). It would need a per-snapshot save marker.
14. **`restoreRecovered` keeps the current `d.path`** (`Document.zig:206-214`), despite the comment "Save asks where". If a document was open, Save writes the recovered work over it. Fix: set `path = null`.
15. **Silent fallbacks** (against the no-fallback rule): `Files.statePath` ignores `createDirPath` errors (`Files.zig:17`); `absolutePath` falls back to the relative path (`ProjectSession.zig:294`); `startSources` swallows probe errors into the canvas size and no thumbnails (`:241-246`); `setSelection` does `catch {}` (`:983`); `tracks.rows` drops tracks on OOM (`tracks.zig:114`).
16. **Possible leak:** `.split` leaks `under` if an append fails (`ProjectSession.zig:1020-1022`; no errdefer).
17. **`writeAtomic` doesn't fsync** before the rename (`Files.zig:26-31`), so a crash can leave an empty project file, which defeats the point of an atomic write.
18. **Scenarios read internals** (`session.exporting == null`, `scenarios.zig:321`, `:347`), despite the file header promising published status only. Fix: wait on `last_export` / an export phase published by the session.
19. **`trim_out` (key) lands half a frame past the playhead while `trim_in` lands exactly on it** (`ProjectSession.zig:1171-1172`). This is intentional, to keep the frame on screen, but it is undocumented in `Op`.

## Counts
Critical 1 · Major 13 · Minor 19
