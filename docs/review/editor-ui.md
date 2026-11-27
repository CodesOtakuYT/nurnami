# Review: editor UI (lib/editor panels/Workspace, app/editor, lib/shell, lib/ui, lib/flex)

Scope read in full: lib/editor/panels.zig, lib/editor/Workspace.zig, lib/editor/root.zig, app/editor/main.zig, lib/shell/root.zig, lib/ui/{Ui,widgets,dock,Modifier,Theme,root}.zig, lib/flex/{root.zig,c.h}. Supporting code was checked where a finding depends on it (ProjectSession preview/apply, Project.applyAll, store.Document).

Counts: 2 critical, 9 major, 15 minor.

## Critical

### C1. In-place title editing gets stuck: Escape or a click elsewhere never ends it
panels.zig:30, 290, 435-490; Ui.zig:450-453; Workspace.zig:102
- **What's wrong:** `title_edit` is cleared only inside the `if (a.title_edit) |*te| if (te.clip == id)` block. That block runs only while the edited clip is still `s.selected`, because of `const id = s.selected orelse return` at line 290.
  - **Escape:** `routeKey` drops focus and also passes Escape on to `keys_now`. `frame()` runs before the panels, so `keymap` maps it to `.select = null`. `pictureArea` then returns at line 290, and the Escape branch at line 470 never runs.
  - **Click elsewhere on the picture:** `area.interaction.began` (line 279) selects the clip under the pointer, or nothing, before the title block. The id no longer matches, so the block is skipped.
- **Effect:** `title_edit` stays set forever. `s.live_text` keeps showing the uncommitted words on the program monitor, but they are never saved and the export won't have them. `a.title_edit == null` (line 435) blocks every later double-click edit on any title.
- **Scenario:** double-click a title, type, then press Esc or click on another clip or on empty canvas.
- **Fix:** give title editing one owner with explicit transitions, an `act(.title_edit_begin/commit/cancel)` handled in Workspace. Selection changes, Escape and clip removal must go through it. Workspace.act on `.edit = .select` (and undo/remove/doc replace) must commit or cancel a pending title edit. Don't let `keymap` see the Escape that a text input consumed (see m1).

### C2. Players are destroyed inside the UI frame, against Workspace's own invariant
Workspace.zig:94-96 (invariant), 274-279 (`camera_open`), 349-356 (`doc_new` / `doc_answer`); shell root.zig:192-198
- **What's wrong:** the comment on `source_pending` says replacing a player "can't happen while the frame is being prepared". Yet every `act` from a panel or from `frame()` runs inside `Shell.prepare → compose`.
  - `.camera_open` calls `src.player.destroy()` directly.
  - `.doc_new` with no unsaved changes, and `.doc_answer = .discard`, call `Document.perform(.new)`, then `codec.reset`, then `ProjectSession.replace`, which runs `s.player.destroy()` (ProjectSession.zig:275) mid-frame.
  - `panel()` also keeps `p = a.player()` from before `a.act(.doc_new)` (panels.zig:1109, 1116) and uses it later in the same call (line 1163).
- **Scenario:** with a file in the source monitor, click "Camera" in the timeline toolbar. Or press Ctrl+N or click the New button on a clean project. Or answer "Don't save".
- **Fix:** route every action that destroys a layer through the same deferred queue as `source_pending`: actions collected during the frame, applied in `Workspace.update`. Simplest is to queue all `act` calls made from UI callbacks and drain them in `update`, so `act` is truly the one place and never runs mid-prepare.

## Major

### M1. Panel key focus changes only on presses that land on a panel's bare background
shell root.zig:356-363; Ui.zig:353-357, 906-913
- **What's wrong:** `panelContent` sets `s.focus = p` on `box.interaction.began`. `began` goes only to the topmost hit target. Interactive children are on top of the panel box: the picture area, the source picture box, the tracks, buttons, sliders and list rows.
  - Pressing the source monitor's picture or its buttons, or a bin row, doesn't give the source monitor the keys, so `sourceKeymap` is almost unreachable.
  - Once focus does land on `.source` (a press in a gap of its bar), pressing on the timeline tracks doesn't take it back. Space, I, O and B then keep driving the source monitor while the user works on the timeline.
- **Fix:** set focus from the raw press position instead of the box's own interaction. For example, in `compose`, before the dock, set the shell focus to the leaf whose `rect` contains the pointer when `u.pressed_now` is true. Or have the Ui report which ancestor contains the active target.

### M2. Shortcuts fire behind the unsaved-changes dialog
panels.zig:30, 1411
- **What's wrong:** `frame()` gates keys on `a.dialog == .none`. The unsaved-changes dialog is driven by `a.doc.asking`, not by `a.dialog`.
- **Scenario:** press Q with unsaved work. While "Save the changes … before quitting?" is up, Space plays, Delete removes clips, Ctrl+Z undoes, and Q asks again. Escape cancels the dialog and also deselects.
- **Fix:** one "modal open" predicate published by Workspace (`dialog != .none or doc.asking != null or a context menu is open`), checked in `frame()`. Better, make the doc question a `Dialog` variant so there is a single modal state.

### M3. A plain click on a clip (or in camera mode) commits a no-op edit
panels.zig:369-433, 547-574; ProjectSession.zig:1461-1497; Project.zig:641-663
- **What's wrong:** each frame the press is held, `s.preview(id, n)` runs with `n = start_xf` even if the pointer never moved. On release, `s.live` is committed as `.transform`. `Project.applyAll` doesn't skip unchanged edits: it pushes an undo snapshot, clears the redo stack and bumps the version. The same happens for `.camera` from `cameraHandles`, where any press in camera mode starts a `.move` drag.
- **Scenario:** select a clip by clicking it in the program monitor. The project turns dirty, a "nothing" undo step appears and the redo history is lost.
- **Fix:** only preview once the pointer has moved past a small threshold, and commit only if `l.xf` differs from the start. Also, or alternatively, make `ProjectSession.apply(.transform/.camera)` return early when the value equals the current one.

### M4. Marker name field re-applies stale text after undo/redo; Escape commits instead of reverting
panels.zig:837-856
- **What's wrong:** the buffer is reloaded only when `marker_name.index` changes. After an undo or redo restores a different name for the same index, the unfocused field still holds the old text. The condition `!focused and typed != m.name()` is then true, so it immediately applies `set_marker` with the stale text. This reverts the undo and wipes the redo stack.
  - Escape removes focus, and the next frame commits what was typed. A user expects Escape to put the name back.
- **Scenario:** rename a marker, press Ctrl+Z: the rename comes straight back.
- **Fix:** commit only on submit, or on a focus-lost edge (focused last frame, not this frame). Reload the buffer whenever the marker's name changes while unfocused, keyed by name or project version, not just by index. Escape reloads instead of committing.

### M5. Drag state and live previews stick when the drag's context disappears
panels.zig:278, 290-293, 430-433, 571-574; Workspace.zig:123
- **What's wrong:** `released` is handled only after the early returns (`camera_view`, no selection, a non-video track, no placement). If the selection is cleared or the clip removed mid-drag, `a.handle` and `s.live` stay set. The program monitor then shows a transform that is not in the project or in exports. The grab box of the next selected clip is placed at the stale `h.area`.
  - Ways to clear it mid-drag: Escape (select null), Delete, Ctrl+Z, or Shift+C (camera mode).
  - The same happens with `s.live_camera` when camera mode is left mid-drag (`cameraHandles` stops being called).
- **Fix:** handle drag end and cancel before any early return, or better, own drag state in one place: a Workspace drag state machine whose `cancel` clears `handle`, `live`, `live_camera` and `live_style`. Call it from `act` on selection change, undo, remove, camera-mode toggle and document replace.

### M6. Context menus ignore occlusion: right-click on an overlay opens the menu of what's underneath
widgets.zig:217-221; shell root.zig:227-242
- **What's wrong:** `contextMenu` gives the right press to the first composed element whose last-frame rect contains it, whatever is drawn on top. Panels are composed before overlays (dialogs, the export card, the recovery banner, toasts).
- **Scenario:** with the Export dialog open over the media bin, right-click the dialog. The bin item's menu opens over the modal, and "Remove from the project" works. Right-click on the export card over the timeline and the track menu opens.
- **Fix:** resolve the right press against the hit-tested target, the same as the left button (`u.hover` at press time). Open the menu only if `it` is that target or one of its ancestors. A scrim, being interactive, then absorbs it naturally.

### M7. The export card shows the plan and derives its own state (published-status rule)
panels.zig:1555-1661
- **What's wrong:** the card's own doc says it draws "the timeline as the plan has it". It sums `e.plan` into copied and re-encoded percentages. It finds "the frame at the export's position" by walking the project's tracks and thumbnails at `done_ns`.
  - This is the exact pattern the user called out: the export card showing the plan instead of what is actually done.
  - The UI rebuilds export state from internals instead of reading one published status.
- **Fix:** extend the Export engine's published status with the stretches actually written so far (copied or encoded, with their extents), plus the current stage and frame. Draw only that.

### M8. Scattered state: panels change Workspace and session state directly, bypassing `act`
panels.zig:114, 125, 129, 135, 190-215 (`timecode_edit`), 286, 355, 364, 432 (`handle`), 438-478 (`title_edit`), 845-848 (`marker_name`), 1163, 1167 (`ui_state.drag`), 1455, 1498-1500, 1519, 1548-1550 (`a.dialog = …`), 428, 464, 471, 569, 705, 830-833, 888, 926, 1063 (`s.preview*` calls); Workspace.zig:242-246 says "`act` is the one place actions change state"
- **What's wrong:** the selected bin file, open dialogs, the edit buffers, drag state and every live preview are each changed from many call sites. That is why C1, M4 and M5 exist: no transition can enforce "selection changed, so end edits and drags".
- **Fix:** add actions or state machines for them, for example `bin_select`, `dialog_close`, `title_edit.*`, `timecode_edit.*`, `drag.{begin,update,end,cancel}`, `preview(…)`. Panels only emit Actions.

### M9. Per-frame cost: every text node is reshaped every frame; hit lookups are O(n²)
Ui.zig:975-994, 1080-1098, 906-924, 434-437; widgets.zig:479-482
- **What's wrong:**
  - Every text node is shaped again each frame with `u.gpa` (malloc and free per label per frame). Ellipsized labels are shaped log(n) more times.
  - `textField` reshapes the text before the caret every frame.
  - `interactionOf` scans all targets for every interactive element, which is O(elements × targets) per frame. This grows with timeline clips, bin rows and inspector sliders.
- **Fix:** cache shaped runs by (font, string hash), kept like `remember` slots. Index `targets` by id in a hash map, rebuilt in `end()`.

## Minor

1. **m1. Escape out of any text field or context menu also deselects the clip.** Ui.zig:450-453 sends Escape to the app after it drops focus. widgets.zig:241 closes the menu, but `frame()` has already run `keymap` (Escape: select null). Fix: once Escape is consumed by focus or a menu, don't put it in `keys_now`. Or let the shell run the app keymap only when nothing consumed the key.
2. **m2. No live preview on some sliders.** The title size slider (panels.zig:992-1000) and the audio gain slider (734-736) show the old value while dragged and only apply on release. This breaks the "live while dragged, one edit on release" rule the other cards follow. Fix: preview the text style and track gain live, like `previewStyle`.
3. **m3. Duplicated maps instead of the compositor's.** `.move` (panels.zig:374-377) rebuilds scene coordinates with `pl`/`k` plus `fromCamera`, instead of `s.windowFromScene(pl).invert()`. `cameraHandles` (526-529) maps with `pl + q*k` by hand, which is what `windowFromScene` already returns in camera view (`shownCamera` = identity). Fix: use `windowFromScene` and its inverse everywhere.
4. **m4. Generic widgets implemented inside editor panels.**
   - The transform gizmo (corners, sides, knob, `near`, 15° rotate snap) is duplicated between `pictureArea` and `cameraHandles` (panels.zig:328-391 vs 537-567).
   - The Transform card (678-718) re-implements `sliders()` (869-895).
   - Colour-swatch rows appear three times (806-828, 1004-1016, 858-864).
   - Inline text editing with a blinking caret (448-490) and the click-to-edit timecode field (190-216) are hand-rolled.
   - `section` and `field` duplicate `widgets.card` and `widgets.formRow`.
   - Fix: lib/ui widgets (`transformGizmo`, `swatchPicker`, `inlineTextEdit`, `editableValue`), with editor panels as wiring.
5. **m5. Hard-coded colours and sizes instead of the theme.**
   - The orange accent `{0.98,0.56,0.12}` (equal to `theme.primary`) is repeated at panels.zig:510, 581, 608, 1634, 1637, 1655; the camera label text colour is at 609.
   - The bin selection `{1,1,1,0.03}` (74), section background (1092), chip off state (967) and divider (163).
   - The title bar background and glyphs (shell root.zig:249, 278, 300).
   - The textField fills (widgets.zig:471), menu separator (256), dock tab strip `{0,0,0,0.45}` (dock.zig:247) and recording dot (panels.zig:1209).
   - Fix: add theme tokens (accent, selection, divider, chrome, danger).
6. **m6. The wheel and middle-drag reach the program monitor and lists under modal dialogs.** panels.zig:241-257 and Ui.zig:679-683 decide `over` from the rect, not from hover. Fix: gate on `interaction.hovered`, or on "no modal open".
7. **m7. The scrollbar can't be grabbed where interactive children cover its 12 px strip.** Ui.zig:684-687: the scroll container only gets `began` if it is the hit target, so in the inspector the press goes to a slider. Fix: hit-test the bar strip ahead of children, for example as a floating hoverable child composed last.
8. **m8. A quick slider click delivered in one batch does nothing.** If press and release arrive in the same frame, `pressed` is never true, so `dragged` is null, `s.live` is null, and nothing commits (inspector sliders, title size). Fix: on `released`, apply `interaction.fraction` when there was no drag.
9. **m9. "Dip to black" is two separate edits, so two undo steps.** panels.zig:1069-1081. Fix: one Op that sets both clips.
10. **m10. Title hit test and caret are approximate while typing.** `clipUnder` uses `clipBox(c.source)` (panels.zig:629), not `shownSource`, so it tests against the committed words' box. The caret is placed by the cursor's character share of the box (484-487), so it's misplaced with proportional fonts. Fix: use `shownSource`, and take the caret x from the text layout.
11. **m11. Handle and slider ranges disagree.** The scale handle clamps to 0.05–8 (panels.zig:381) but the slider covers 0.05–2 (687). Camera zoom is 0.25–8 on the handle (558) but 0.25–4 on the slider (909). Past the slider's range the thumb sits pinned at the end, and touching it jumps the value. Fix: share one range table.
12. **m12. Title bar double-press timing.** shell root.zig:253-262 uses `monotonicNs` (not `u.now`) and counts any press within 400 ms. Moving the window by dragging and then clicking the bar quickly maximizes it. Fix: count only presses that weren't drags.
13. **m13. Dock tab menus and drag.**
    - `tabMenu` builds its item list with `allocPrint` for every tab every frame, even with no menu open (dock.zig:277-292).
    - A tab drag isn't cleared if its tab stops being composed mid-drag (for example a layout reset from `update`), so the drop highlight lingers.
    - Context-menu ids are hand-picked magic numbers (0x9806_0001, 0xB100_0000+i, 0xD0C0_0000+p, 0x7EAD_0000+ti, 0x71E1_000x). They don't collide today but nothing guards it. Fix: derive the id from the element's Ui id, which the Interaction could carry.
14. **m14. The UI derives the scrub playhead.** `programBar` turns `ui_state.drag` (an f32 fraction) back into ns (panels.zig:189, 1163). The memory rule is that the player publishes the playhead. Also, Workspace.zig:117-118 has an orphan doc comment ("The window's close request was taken (once).") above `bin_selected`.
15. **m15. Coupled magic numbers.** The 44 px monitor control height is passed to `shell.cell` (Workspace.zig:157-158) and repeated as `height(44)` in panels.zig:182, 1204 and 1256. Fix: one constant.

No issues found in lib/flex (a thin Yoga wrapper), lib/editor/root.zig, or app/editor/main.zig, which is properly thin wiring.
