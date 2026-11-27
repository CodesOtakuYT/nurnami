# Review: app/ (except app/editor), lib/annotate, lib/ml

Scope: app/main.zig, app/wall.zig, app/runs/main.zig, app/player/*, lib/annotate/*, lib/ml/*, and how these use lib/runtime, lib/ui and lib/shell. Every finding below was checked against the code.

## Critical

### C1. Player: a failed file switch leaves `a.player` dangling, and deinit then uses it after free
- **Where:** app/player/App.zig:337-339 (`play`), App.zig:238 and 327-329 (`deinit` → `rememberPosition`).
- **Issue:** `play()` calls `a.player.destroy()` first, then `a.player = try a.openPlayer(...)`. If `openPlayer` fails, `a.player` still points at the destroyed player. `act` catches the error and shows a toast, and the app keeps running. On the next frame, `update`, `Ui.content` and `controlsShown` read `a.player`. So does `deinit`, through `rememberPosition`, `p.path` and `p.position()`.
- **Scenario:** Drop a corrupt or unsupported file on the window, press N onto a bad playlist entry, or let auto-advance (App.zig:732) reach one. The result is a use-after-free crash. From `update`, the `try` returns the error out of main instead.
- **Fix:** Open the new player first and destroy the old one only after that succeeds (`errdefer new.destroy()`). Better, make "current file" one state machine that owns the player, its annotations, its trackers and its edit session, and changes them in one transition.

## Major

### M1. Player isn't on lib/shell: no window decorations at all, and it duplicates the shell's chrome
- **Where:** app/player/App.zig:226-231, 386-392, 362-378; Ui.zig:58-108. Compare lib/shell/root.zig.
- **Issue:** Nothing in lib/ asks for xdg-decoration. `grep zxdg_decoration lib` finds nothing, so every window is client-side, and only lib/shell draws a title bar and resize edges. Player, wall and the `nurnami` demo windows therefore can't be moved, resized, maximized or closed with the mouse. The player also re-implements, separately and differently, what the shell already provides:
  - the transparent top views layer;
  - Ui, atlas, quads and vector-renderer ownership, and the prepare/render hooks (Ui.zig:58-81, the same as shell/root.zig:195-208);
  - scene.Event → lui feed translation (Ui.zig:83-100 vs shell/root.zig:210-225). The player's version drops right and middle button, horizontal scroll and wheel modifiers. The shell's version drops pen events;
  - the cursor/wake update (Ui.zig:103-108 vs shell `update`);
  - toasts (App.zig:155 and 387 with a 96-byte buffer vs the shell's `toast` with 160 bytes and a different duration, 1500 vs 1800 ms);
  - drops (`win.takeDrops`) and the title (`win.setTitle`).
  
  There are no context menus and no dock reset.
- **Scenario:** Open nurnami-play on KDE. There is no title bar, the edges don't resize and there is no close button. Right-click does nothing. Toasts and cursor behavior differ from the editor's.
- **Fix:** Add a "single full-window content, no dock" mode to lib/shell. The title bar would auto-hide with the controls and hide when fullscreen. Move pen feeding into the shell's input. Then make the player a Shell host. Move scene.Event → Ui.Event translation into lib/ui (one `feedScene`) so no app translates by hand. Wall and the demo get decorations from the same shell window.

### M2. Double-click to fullscreen also flips play/pause
- **Where:** app/player/Ui.zig:125-129, with lib/ui/Ui.zig:362-373.
- **Issue:** In lib/ui, the second release sets both `clicked` and `double_clicked`. The player toggles pause on every `clicked` and toggles it again on `double_clicked`, "to undo the first click". That is three toggles: click 1, click 2 and the double-click.
- **Scenario:** While a video plays, double-click to go fullscreen. It enters fullscreen paused, and double-clicking again to leave resumes playback.
- **Fix:** Drop the extra `.toggle_pause` on double-click, so clicks 1 and 2 cancel out. Or have lib/ui not report `clicked` on the release that completes a double-click, and document that.

### M3. Fullscreen state is kept twice and goes out of sync
- **Where:** app/player/App.zig:147, 448-457; Ui.zig:196. Compare runtime `Window.fullscreen` (lib/runtime/root.zig:195, 902), which the shell reads.
- **Issue:** `App.fullscreen` is a local flag the app sets itself. The compositor's configured state lives in `win.fullscreen`.
- **Scenario:** Leave fullscreen with a KDE shortcut or by moving the window to another output. F then "toggles" to fullscreen=false, so nothing happens until a second press, and the icon shows the wrong state. This breaks the centralize rule: state set from several places.
- **Fix:** Delete `App.fullscreen`. Read `a.win.fullscreen` and toggle from it.

### M4. Resume positions are keyed by the path as typed, not the absolute path
- **Where:** app/player/Resume.zig:1-3 (the doc comment says "absolute path"), App.zig:222, 288, 329.
- **Issue:** Playlist entries are the raw argv strings, and `resume_store.get/put(p.path)` uses them unchanged.
- **Scenario:** Run `nurnami-play movie.mkv` in ~/Videos, then `nurnami-play ~/Videos/movie.mkv`: playback doesn't resume. Two different `a.mkv` files opened from different directories share one entry and resume each other.
- **Fix:** Resolve the path once when it enters the playlist (lib/store `Files.absolute`), or let the store key by resolved path.

### M5. Player features and services live in the app (apps-are-wiring)
- **Where and what moves:**
  - **app/player/Resume.zig (whole file):** its own XDG state path, `nurnami/positions` instead of `nurnami/<app>/`, and a non-atomic `writeFile`. lib/store/Files.zig already provides `statePath` and `writeAtomic`. Make "resume positions" a lib/store service the editor can reuse too.
  - **App.zig:572-616 `Analyser`:** a GPU FFT audio analyser with log bands. Move it to lib/fft or lib/runtime, and its bar widget (Ui.zig:306-327) to lib/ui.
  - **app/player/Debug.zig (933 lines):** a generic Player/GPU debug overlay with frame capture. Move it to lib/ui or lib/runtime so the editor can show it too. It hard-codes `media_slots = 8` (Debug.zig:22), duplicating `media.FrameQueue.capacity`. `stateRow` (Debug.zig:~392) depends on the declaration order of `Player.State`'s tags through `@intFromEnum`.
  - **Output folders `$HOME/Pictures/nurnami` and `$HOME/Videos/nurnami`:** built ad hoc in three places (App.zig:645, 717; Edit.zig:30), with `createDirPath catch {}` each time. They ignore the XDG user dirs. One runtime/store "user dirs" service should own these.
  - **Ui.zig:565-619 keymap:** a hard-coded keysym switch, while lib/editor/panels.zig:1315 has a second, different one. Memory says keybindings are a runtime service.
  - **Ui.zig:516-552 `Time` / `TrackName` / `languageName`:** time and track formatting that lib/editor (panels.zig:148-157, tracks.zig:646) also implements. Put one formatter in lib/ui or media.
  - **Screenshot (App.zig:711-727) and annotation export naming (App.zig:641-652):** generic "save the frame" and "export with drawings" commands that belong in runtime and lib/annotate.

### M6. Switching files blocks the UI until a cut export finishes
- **Where:** app/player/App.zig:352 → Edit.zig:37-40 → lib/editor/Session.zig:91-96 (`if (s.job) |j| _ = j.join()`).
- **Issue:** `Edit.reset` joins a running cut export on the UI thread.
- **Scenario:** Start exporting a cut (X), then press N or let the playlist auto-advance. The window freezes for the rest of the export, and quitting freezes too (App.zig:254).
- **Fix:** Keep finished-or-running export jobs in an owner that outlives the session (as `export_job` does for drawings) and poll them. Or let the session detach its job.

## Minor

- **m1. Toasts silently go empty when the message is too long.** App.zig:389 (96-byte buffer) and shell/root.zig:159 (160 bytes): `bufPrint` fails and the toast is cleared. Example: "Subtitles: <long file name>.srt" or "Saved <long stem>-12m03s.png" show an empty pill. Fix: truncate with an ellipsis, in one shared toast in lib/ui or lib/shell.
- **m2. `takeDrops` leaks the remaining drops when `playlist.append` fails mid-loop** (App.zig:375). The outer slice is freed by `defer`, but strings after the failure are never freed. Fix: on error, free the rest (errdefer over the unappended tail).
- **m3. `ExportJob.start` leaks on its error paths** (lib/annotate/root.zig:421-422). If a later dupe fails, the `snapshot` clone and `in` are leaked. If `Thread.spawn` fails, the snapshot, `in` and `out` are all leaked; only `j` has an errdefer. Fix: build the fields one at a time with errdefers.
- **m4. `Tracker.start` leaks `path` when `Thread.spawn` fails** (lib/annotate/Tracker.zig:52-53). There is no errdefer for the dupe.
- **m5. Analyser assumes a 48 kHz source** (App.zig:597-599). The band edges are wrong when the output stream runs at 44.1 kHz. Use the stream's `format.rate`, which Debug.zig:160 already reads.
- **m6. Erasing and "delete from here" can't be undone** (lib/annotate/root.zig:156-200). `clearAt` and `eraseNear` free strokes directly, and after an erase Z undoes an unrelated older stroke. Fix: record these as undoable operations in Annotations' history.
- **m7. Eraser allocates per stroke per sample** (root.zig:185, called in a loop from Ui.zig:350). Use a stack or reused buffer, or test points without materializing them.
- **m8. Ink points are silently capped at 256 per frame** (Ui.zig:357-360). A fast pen at a high sample rate drops samples. Append in chunks instead.
- **m9. Resume positions are saved only on clean exit, and not atomically** (App.zig:239, Resume.zig:495-500). A crash loses everything, and a crash mid-write truncates the file. Use `Files.writeAtomic` and save on each file switch. This is covered by M5's move to lib/store.
- **m10. Screenshot names collide within the same second** (App.zig:723). A second screenshot of the same second overwrites the first without warning. Annotation export overwrites `<stem>-drawn.mkv` the same way (App.zig:648).
- **m11. Scattered scrub-drag state** (Ui.zig:212-213, 457-458; App.zig:183). `App.edit_dragging` and `Ui.State.drag/seeking` describe one drag but are set from two places. Make it one tagged state: `drag: ?struct{ target: enum{seek_bar, strip}, frac: f32 }`.
- **m12. `frame_step` re-derives the frame duration** (App.zig:427) instead of calling `frameNs()` (App.zig:625).
- **m13. Dead code:**
  - `withAlpha` (Ui.zig:473) is unused.
  - `pub const v_ui = 0` is used only to index `osd.views` (App.zig:277).
  - `Labels.prepare` is a no-op (wall.zig:36-40).
  - lib/ml is an empty module (`//! ml layer.`) that build.zig still declares (build.zig:90). Delete it or give it content.
- **m14. Wall labels ignore fractional scale** (wall.zig:68, 45-49). The font is rasterized at 15 px once, but positions are multiplied by `k`, so labels are too small on scaled outputs. main.zig handles this with `atScale`. Both demos carry their own hand-rolled text-layer helper instead of using lib/ui.
- **m15. The `nurnami` demo destroys text resources without `deviceWaitIdle`** (main.zig:201-204). wall.zig:140 and App.zig:245 wait first. It is fine only if `Window.destroy` waits, so make that the one rule (Window.destroy waits) and drop the ad-hoc waits.
- **m16. 'q' quits on key repeat** (Ui.zig:616). It is the only toggle without the `if (repeat) null` guard, so holding Q is harmless but inconsistent.

## Notes on the apps

- **app/runs** is correct wiring: lib/rundash on lib/shell.
- **app/wall** and **app/main.zig** are runtime demos. Keep them as harness or demo apps, but they should get shell windows (decorations) and lib/ui text, or move under tools/ or examples/.
- **app/player** is the biggest violation of apps-are-wiring. About 2400 lines hold real features (M5) and a parallel chrome stack (M1).
