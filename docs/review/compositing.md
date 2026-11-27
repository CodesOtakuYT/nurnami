# Review: compositing, vector/text layers, export drawing

Scope: lib/media/Composite.zig + composite.comp, lib/editor/{VectorLayers,TextLayers,Export,Scene}.zig,
the compositing path in lib/editor/ProjectSession.zig, lib/runtime/Compositor.zig, lib/vector, lib/text, lib/geom.

## Root cause: the title shows as a solid orange rectangle

**The compositor is not the cause. The orange box is the UI's focus ring, drawn over the title while it is being typed in place.**

- `lib/editor/panels.zig:456`: commit bef1083 ("Titles are typed in place") places an invisible `u.box(... .textInput() ...)` exactly over the title's box (lo..hi of its corners) and focuses it with `u.focusNextInput()` (panels.zig:441).
- `lib/ui/Ui.zig:1258`: every focused node gets a "focus ring" drawn as a **filled** rect, 3 px larger than the node, in `theme.colors.primary`. The code expects the node's own fill (`n.m.fill`, Ui.zig:1260) to cover the inside. The title box has no fill (`.none`), so the "ring" becomes a solid rectangle over the whole title. That hides the words, which are composited underneath.
- `lib/ui/Theme.zig:28`: `primary = { 0.98, 0.56, 0.12, 1 }`. This is the same value as `ShapeStyle.fill`'s default (timeline/Project.zig:50), which is why it looked like a shape fill. The shape clips have nothing to do with it.

How this was checked: in a throwaway worktree (since removed), I ran a headless scenario with a video, a rect, its duplicate on a higher track, an ellipse on another track, and a title moved to (0.3, 0.3). I typed "HELLO W" in place (`previewText`), then committed it (`set_text`). For each step I replayed the Compositor's exact pairing into a host image: `prepareTexts` at lane 0's time, then `imageAt` and `transformAt` per lane, then `Composite.record`. I also ran a full export.
- In every frame the title lane got its own text image with `baked = false` and the title's transform. Each shape lane got its vector image with `baked = true`.
- The words rendered correctly in the preview composite and in the export.
- The lane pairing is consistent: `prepareTexts` enumerates all lanes, aux included, and only `continue`s on aux, so `i` is the same index the Compositor and `imageAt` use (ProjectSession.zig:633-640 vs Compositor.zig:252-256).

**Fix (in ui, not here):** draw the focus ring as an outline, using `Quads` stroke/line or a border-only rect, not as a filled rect behind the node. Alternatively, have the in-place title box opt out of the ring with a modifier and let the orange caret mark focus. A scenario assertion on the composited/UI frame would keep this from coming back.

## Critical

### C1. Every keystroke in a title adds a permanent project source and a 16 MB GPU image that is never freed
- `ProjectSession.zig:443` `previewText` → `textSource` (763) → `Project.addText` (timeline/Project.zig:597-600) appends a new `Source` per distinct prefix. Those sources become part of the saved document.
  - Seen in the user's `~/.local/state/nurnami/edit/recovery.nurnami`: sources "T", "Ti", "Tit", "Titl", "Title", "Titleh", "h", "he", … are all saved.
  - `thumbs`, `sizes`, `deeps` and `waves` also grow per keystroke.
- `TextLayers.ensure` (TextLayers.zig:69-107) then creates a canvas-sized `r16g16b16a16_sfloat` image for each new source: 1920×1080×8 B ≈ 16.6 MB. Nothing ever frees it; `images` only grows, until `replace` or a canvas change.
- **Scenario:** typing a 40-character title costs about 660 MB of VRAM and 40 junk sources in the file. Undo history and the bin show them too.
- **Fix:**
  - Keep the live preview text outside `Project`: a session-owned "live title" with its own single TextLayers slot that is redrawn in place.
  - Drop unreferenced text images. Key the cache by (words, style) with reference counts.
  - Free images through `ctx.retire` (see M1).

## Major

### M1. VectorLayers frees images and heap slots while frames in flight still use them
- `VectorLayers.zig:78-81` → `free` (55-59) calls `heap.release` and `ctx.resources.destroy(.image)` immediately. Both are immediate (gpu/Heap.zig:210-217, gpu/Resources.zig:142-155).
- This runs whenever the output size changes (monitor resize, DPI, panel drag). A composite recorded in an earlier frame and still executing then samples a destroyed image, or a slot already rewritten for another image (`Composite` passes raw `slot()`, Composite.zig:144).
- The vector library already has the right tool: `Picture.retire` uses `ctx.retire.after(&rec.timeline, …)` (vector/root.zig:722-728). The Compositor keeps outgrown images in `retired` for the same reason (Compositor.zig:228-231).
- **Fix:** retire both slots and the image after `rec.open`'s value, as `Picture.retire` does. Also give lanes that disappear a way out: today `images` keeps one image per lane index forever.

### M2. Hidden video tracks still show their titles and shapes (preview and export)
- `build` gives a muted (hidden) video track an all-gap edit list (ProjectSession.zig:892).
- `Scene.clipOn` (Scene.zig:30-46), `imageAt` (ProjectSession.zig:611-622) and `prepareTexts` (625-641) never check `muted`. They return the clip, its own image and its full-opacity transform. Export uses the same Scene (Export.zig:251-259).
- **Scenario:** hide a track that holds a title. The title stays on screen and in the export. Video clips on the same track disappear.
- **Fix:** have `Scene.clipOn` return null for lanes of hidden video tracks: one place, used by all three callers.

### M3. Blur on shapes ignores zoom and clip scale, and is stretched by the output's aspect; preview and export differ
- composite.comp:76-77: `r = vec2(radius*cs.y/cs.x, radius) / lscale`.
- For baked layers, `scale` is forced to 1 (Composite.zig:144) and `uv` is output-pixel/size (139-140). The radius then comes out as a fraction of the **output** height:
  - It does not follow the clip's scale, the camera zoom or the monitor zoom, unlike every non-baked layer.
  - Its x/y ratio uses the canvas aspect while uv is in output units, so it is elliptical when the monitor's aspect differs from the canvas.
- **Scenarios:**
  - A blurred shape blurs by the same number of screen pixels whether the monitor is zoomed in or out.
  - Export (output = canvas × zoom) matches the preview only when the monitor happens to show the canvas at 1:1.
- **Fix:** pass each baked layer's canvas→output linear scale (`sceneToOutput(view,size).mul(layerMatrix(xf)).linearScale()` / output height) as `scale`, and use the output aspect for baked layers. Better: compute r in output pixels on the CPU for every layer.

### M4. Non-baked blur ignores stretch
- composite.comp:77 divides by `l.scale` only. The uv map includes `scale*stretch_x/y` (Composite.zig:94).
- A stretched layer (stretch_x = 3) blurs three times less along x than intended.
- **Fix:** pass the per-axis scale (scale·stretch_x, scale·stretch_y) and divide per axis.

### M5. Titles are rasterised once at canvas resolution and then resampled (design gap vs "titles stay vector until export")
- TextLayers.zig:1-5 and 69-107: glyphs are drawn once into a canvas-sized image. The composite then scales, rotates and zooms it bilinearly.
- Shapes, in contrast, are drawn as vectors per output (VectorLayers).
- **Scenario:** a title scaled to 3×, or the monitor zoomed in, shows soft, blown-up glyph pixels. The export of a scaled title is soft too.
- **Fix:** route titles through the same path as shapes. Either build glyph outlines into a `vector.Scene` through the clip/camera/view Map (FreeType outlines are available), or rasterise glyphs per output at `Map.scale()` sizes. Either way it becomes one "drawn layer" owner instead of two.

## Minor

### m1. The "own image" decision exists three times
`imageAt` (ProjectSession.zig:611-622, via `tr.clipAt` plus `shownSource`), `prepareTexts` (via `Scene.clipOn`) and Export (Export.zig:251-259, an inline re-implementation) each decide which clip a lane shows and whether it brings its own picture. They agree today. M2 shows how a rule added to one of them gets missed by the others. Move it into `Scene`, as `Scene.drawnOn(lane, t)` returning shape/text/none, and have all three use it. This is the "centralize" rule.

### m2. One time for drawing, another for picking
In Compositor.zig:247-257, `prepare` draws vector layers at lane 0's `last_drawn`, while each layer's image and transform use that lane's own `last_drawn`. When `dirty` forces a composite while lanes are inconsistent (Compositor.zig:243), a shape lane can show a vector image drawn for another time, or a stale one from an earlier clip. Pass the same `t` to both: `prepare` should take per-lane times, or the composite should use t0 throughout.

### m3. The VectorLayers cache key misses the canvas
In VectorLayers.zig:31-36, `Key` has no `view.canvas`. `build` scales the shape by the canvas (VectorLayers.zig:139-142). `followSettings` (ProjectSession.zig:297-303) resets texts but not `vectors`. After a canvas change with an unchanged output size, shapes keep their old geometry until something else in the key changes. Add `view.canvas` to the key.

### m4. The Composite layer-record ring is not tied to GPU progress
Composite.zig:15 and 135-147 give `ring = 8` slots and reuse them round-robin. The Compositor records two composites per frame (Compositor.zig:263, 268), so a fifth frame in flight overwrites layer records a pending frame still reads. Allocate the records from `rec.upload` (timeline-tracked) instead.

### m5. The atlas writes into an image the GPU may be sampling
In text/Atlas.zig:86-95, new glyphs are written with host image copy (`uploadRect`) into a live texture, with no wait for earlier frames that sample it. Glyphs already in the cache are not touched, so the writes only land in fresh rects. Those rects can be shared with unused regions that a linear sampler reads at glyph edges. This is low risk but unsynchronised.

### m6. The text cache ignores style-independent inputs
In TextLayers.zig:69-70, `ensure` keys only by source id. That is correct only because every style or word change makes a new source (C1). If C1 is fixed by editing a source in place, the key must include words, style and canvas.

### m7. Retired swapchain views are released immediately
In runtime/root.zig:863 (outside scope, found while tracing), `Layer.retire` calls `heap.release` on the swapchain storage views right away. The last composite into those images may still be pending. Use the same retire-after-timeline approach as M1.

## Checked and fine

- Matrix order:
  - `layerMatrix` = T(centre+offset)·R·S·T(−centre).
  - `cameraMatrix` is the inverse convention.
  - `sceneToOutput` = view·camera.
  - The shader uv = scale(1/cs)·(sceneOut·layer)⁻¹. This is consistent with `VectorLayers.Map.matrix`, which uses the same functions, and the stroke scale uses `linearScale`.
- Focus regions are evaluated in scene space (`p.scene` = sceneToOutput⁻¹), as documented.
- The lane indices of `prepareTexts`, `imageAt`, `transformAt` and the Compositor all agree (aux lanes keep their index).
- Barriers:
  - Text: attachment_write → compute_sample.
  - Vector: compute_write → compute_sample.
  - Vector scratch reuse is ordered within a command buffer.
- Export and preview use the same Scene, Composite and VectorLayers maps (the export view is identity × zoom). Apart from M3, they draw the same.
