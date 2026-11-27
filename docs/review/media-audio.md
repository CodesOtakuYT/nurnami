# Review: media / container / formats / capture / audio / pipewire / fft

Scope: lib/media (except Composite.zig and the composite shaders), lib/container, lib/formats, lib/capture, lib/audio, lib/pipewire, lib/fft. I read every Zig file in that scope. I read shaders only where a finding depended on them (fft_spectrum and fft_load: the peak reset checks out). I checked each finding against the code and dropped the speculative ones.

Counts: critical 0, major 8, minor 22.

---

## Major

### M1. Source timestamps ignore the stream's start_time ("ns from stream start" is false)
- **Where:** lib/media/Decoder.zig:242, lib/media/AudioDecoder.zig:133, lib/container/Demux.zig:118-124 (no `start_time` anywhere in lib/ apps/ tools/).
- **Issue:** `pts_ns = av_rescale_q(pts, time_base, ns)` uses the raw container pts. `Demux.seek(ns)` passes `ns` straight through as the stream timestamp. Every doc comment says "ns from stream start". EditList spans, `EditList.whole(duration)`, thumbnail times and cut spans all assume the file starts at 0.
- **Scenario:** An MPEG-TS file (start_time is often 1.4 s or more), or an MP4/MKV whose first video pts is not 0 (camera and phone recordings, files cut by other tools). `whole()` gives [0, duration), but the frames are stamped [s, s+duration). The last `s` of the file is never played, because `pts >= sp.out` ends the span early. Playback starts with a gap of `s` (AudioPlayback fills it with silence, VideoSource shows nothing). An exact seek to t lands on t-s. When audio and video start at different offsets, A/V sync is off by the difference.
- **Fix:** Normalise once, in container.Demux. Read `fmt.start_time`, or the per-stream `start_time`, at open and store it as `origin`. Expose packet/frame time as `pts - origin` and seek to `ns + origin`. Decoder and AudioDecoder then use Demux's conversion instead of each calling `av_rescale_q` themselves.

### M2. VideoSource without a canvas never re-sizes its slots: later frames of another size or depth are written out of bounds or into the wrong format
- **Where:** lib/media/VideoSource.zig:663 (`if (s.extent.width == 0) try s.setup(f)`), 676, 704-708. Converter's precondition is "extent ≥ frame size" (lib/media/Converter.zig:397).
- **Issue:** The slot pool is created once, from the first frame's size and depth (RGBA8 for 8-bit, RGBA16 for deeper). Nothing compares later frames against it. `Options.paths` is allowed with `canvas = null` (runtime/VideoStream.zig:92 passes `o.canvas` through, and it can be null).
- **Scenario:** Two files of different resolution, or 8-bit followed by 10-bit, played without a canvas. Another case is a single stream that changes resolution mid-file (concatenated MKV, adaptive capture). The converter dispatches over the larger frame into a smaller storage image (out-of-bounds storage writes, undefined behaviour). It can also write 16-bit data through an RGBA8 storage view, or crop a smaller frame inside a stale larger image.
- **Fix:** Either require a canvas whenever `paths.len > 1` (assert it, with no silent path), or compare `f.width/height/slotFormat(f)` against the pool in `deliver` and rebuild the pool through a recycle-aware path. The consumer must see the new extent through the published Ready, not through `s.extent`.

### M3. Re-encoded GOPs in smart render and cut use a different YCbCr matrix than the decoder, a visible colour shift at every splice
- **Where:** lib/media/Encoder.zig:327-353 (`signalOf`: unspecified → `.bt709`). lib/media/Decoder.zig:248 (unspecified → BT.601 when height ≤ 576). Used in lib/media/smart_render.zig:330-333 and 373, reached by lib/media/cut.zig through `sr.Segment`.
- **Issue:** The two layers each have their own "unspecified" default. The decoder converts SD-unspecified Y'CbCr to RGB with BT.601. The segment encoder converts it back with BT.709 (`.signal = signalOf(params)`). `tags_from` keeps the stream tagged "unspecified", so players decode the whole file as 601.
- **Scenario:** Cut or smart-render an SD (≤ 576 lines) H.264 or HEVC file without colour tags. Every re-encoded GOP comes out hue- and saturation-shifted next to the byte-copied GOPs: skin tones and reds visibly jump at each cut.
- **Fix:** One function for "the stream's effective colour", from codecpar or frame, with the height rule, in one place (Decoder or gpu.color). The decoder's `Color` and `signalOf` both use it.

### M4. Transcode rewrites the transfer tag: BT.709 sources come out tagged sRGB (IEC 61966-2-1)
- **Where:** lib/media/Encoder.zig:339-344 (`signalOf`: every SDR trc → `.gamma22`) and 115-116 (`.gamma22 => AVCOL_TRC_IEC61966_2_1`). Used by lib/media/transcode.zig:37 without `tags_from`.
- **Issue:** The planes are copied untouched ("the signal (and its tags) is the source's"), but the output is tagged with `signal`. `signalOf` collapses BT.709, BT.601, gamma 2.2 and unspecified into `gamma22`, which is written back as sRGB. The same collapse maps primaries other than the five known ones to BT.709, and both BT470BG and SMPTE170M matrices to SMPTE170M.
- **Scenario:** `transcode` of any ordinary BT.709 file gives an HEVC file tagged trc=sRGB, and colour-managed players render it with a different tone curve. The tags are silently changed from the source's.
- **Fix:** Since transcode copies planes, pass `tags_from = p` there as smart_render does. Better, make "copy the source's tags" the default whenever the input is a copied decoded frame. `signalOf` should be used only for the conversion maths, never for tagging.

### M5. Screen capture destroys a slot's fence semaphore while consumer GPU work may still wait on it
- **Where:** lib/capture/Screen.zig:205-215 (`dropSlot`). lib/gpu/SyncFileSemaphore.zig:22 destroys immediately.
- **Issue:** `dropSlot` defers the image through `retire.after(held…)` when the slot is held, but always calls `s.fence.deinit` at once. A held slot's consumer submission waits on `fence.wait(...)`.
- **Scenario:** PipeWire renegotiates, for example on a window resize or a portal source change. It calls `remove_buffer` (or `deinit`) on a buffer the consumer took and submitted a wait for, before that submission ran. That destroys a semaphore referenced by a pending queue submission, which is invalid Vulkan and can crash on NVIDIA.
- **Fix:** Retire the fence the same way as the image, adding a semaphore kind to `retire.after` if it has none. Don't special-case it.

### M6. Camera and Screen stream state machines miss every state but ERROR: an unplugged camera or a stopped share stays `.streaming`
- **Where:** lib/capture/Camera.zig:159-165 and 211. lib/capture/Screen.zig:141-147 and 186. lib/audio/Stream.zig:323-327 keeps only a `streaming` bool.
- **Issue:** `state` becomes `.streaming` as soon as a Format param arrives, before buffers or PW_STREAM_STATE_STREAMING. Afterwards only `PW_STREAM_STATE_ERROR` changes it. UNCONNECTED and PAUSED (camera unplugged, portal share ended, node gone) are ignored, so the published state claims streaming while no frames come. The camera's MJPEG worker failing to create its decoder (Camera.zig:227-230) also leaves `.streaming` with no frames ever. This goes against "engines publish one status".
- **Scenario:** The user unplugs the webcam or stops the screen share from the KDE tray. The UI keeps showing a live camera or screen (frozen last frame) and recording carries on with nothing new, with no error to show.
- **Fix:** One transition function per stream that maps `pw_stream_state` plus negotiation progress plus worker health to `State` (negotiating → fixating → awaiting_buffers → streaming → paused/ended/failed), driven from `onState`, `onParam`, `add_buffer` and the worker. Callers read only that.

### M7. Stream.recent() (the spectrum of what is heard) reads ring slots that were already overwritten with future audio
- **Where:** lib/audio/Stream.zig:286-305 (the comment at 288-289 claims the frames are safe). The writer is at 247-264.
- **Issue:** `space() = capacity - (write - read)`, so `push` reuses a frame's slot as soon as `read` passes it. `recent` reads frames `[heard - len, heard)` with `heard ≤ read`. When the ring is full (`write = read + cap`, the normal case for a producer that pushes "as space allows"), every frame before `read` has already been overwritten by frame + cap.
- **Scenario:** During normal playback the analyser shows the spectrum of audio a full ring ahead (about a second at the usual ring sizes), not what is audible.
- **Fix:** Keep a separate history ring that `processPlayback` copies into as it hands frames to PipeWire, or reserve `len` frames of headroom: `space() = cap - (write - read) - history`.

### M8. Screen frame timestamps are taken when the consumer takes the frame, not when it arrived; audio capture uses PipeWire's clock
- **Where:** lib/capture/Screen.zig:270 (`.at_ns = sys.time.monotonicNs()` inside `take`). The doc at lines 32-33 says "Monotonic ns when the frame arrived". Compare lib/audio/Stream.zig:349-353, which stamps capture with `pw_time.now - delay`.
- **Issue:** Video is stamped at consumer poll time and audio at the device's capture time, so the two clocks disagree by the consumer's latency, which varies with frame pacing.
- **Scenario:** Screen recording with audio (tools/record) has A/V offset and jitter of up to a display frame or more. It is worse when the consumer stalls.
- **Fix:** Stamp in `onProcess` (store `at_ns` per slot). Better, read `spa_meta_header.pts` / `pw_stream_get_time_n` there so both capture paths use the same reference.

---

## Minor

### Error paths that leave half-built state or leak
1. **Frames locked forever on an error between lock and unlock.** In lib/media/Converter.zig:403-407 `lock_frame` is taken, then `heap.ycbcr` can fail, so `submitted` (the unlock) never runs. The callers have the same gap between `record` and `submitted` when `rec.submit` fails: VideoSource.zig:683-684, Thumbnails.zig:187-188, smart_render.zig:407-408, Eval.zig. Encoder.zig:219-253 (`encodeImage`) has the same pattern. FFmpeg then blocks on that frame's mutex. **Fix:** an errdefer unlock inside `record`, or a lock/unlock scope object.
2. **container/File.zig:156-170:** the fd leaks if `statx` fails, the fd and buffer leak if `avio_alloc_context` fails, and every `openat` errno (EACCES, EISDIR…) is reported as `FileNotFound`. That is a silent remap, so map the errno instead.
3. **media/AudioDecoder.zig:48-61:** no errdefer for the codec context or the SwrContext. `av_packet_alloc` and `av_frame_alloc` results are not checked for null.
4. **media/AudioEncoder.zig:399-417:** swr, fifo and frame leak on later failures, and `self` (c_allocator) leaks if `params` allocation fails.
5. **media/Encoder.zig:133-167:** `frames_ref`, `rec` and `params` have no errdefer, so a failed `av_hwframe_ctx_init` or `avcodec_open2` leaks them.
6. **media/Frames.zig:476-519:** if `av_vk_frame_alloc` or `Timeline.init` fails, the created image is not destroyed (only `s` is freed).
7. **media/VideoSource.zig:716-724:** if `setupSize` fails part-way, the images and heap slots already created leak, because `destroy` frees only when `extent != 0`.
8. **media/Thumbnails.zig:161-191:** a thumbnail image (and `tsampled`) created before a failure leaks, because `destroy` frees only slots marked ready.
9. **media/AudioMix.zig:252-253:** if `lanes.append` fails, `play` (AudioPlayback) is never deinit'd.
10. **media/cut.zig:384-385:** `out` and the span copies leak if `dupe(out)` or `Thread.spawn` fails. Also `progress()` divides by zero when `spans.len == 0`.
11. **media/Interpolator.zig:331-333:** shader creation inside the return literal has no errdefer, so earlier shaders leak if a later one fails. **fft/root.zig:19-25** has the same pattern.
12. **capture/Screen.zig:249-270:** `take()` clears `latest` before importing. If the import, the fence init or the fence export fails, the pw_buffer is neither queued back nor held, so it is lost to the producer for good. If `createImage` succeeded but `SyncFileSemaphore.init` failed, the next take skips the import and panics on `s.fence.?`.

### Centralisation / principles
13. **Threads spawned outside sys.thread:** media/cut.zig:385, media/GpuAudio.zig:65, media/Thumbnails.zig:58, capture/Camera.zig:202. VideoSource and Subtitles use `sys.thread.spawn`. The Camera worker also blocks on a raw `read(work_ev.fd)` (Camera.zig:237) instead of the EventFd primitive.
14. **CPU waits in GPU paths:** VideoSource.zig:647 (`scratchFor`, waits for the whole recorder on a size change), Frames.zig:524 (`freeSurface` CPU-waits the frame semaphore inside FFmpeg's buffer free, which can be on the decode thread), GpuAudio.zig:170 (once per chunk), smart_render.zig:374/395/442 (`enc.timeline().wait` per frame). VideoSource.destroy and Thumbnails.destroy call `deviceWaitIdle`. These are the dirty-sync patterns the principles warn about. Convert them to retire/timeline-based recycling.
15. **Dead code:** `Decoder.rewind` (Decoder.zig:160-164) and `AudioDecoder.rewind` (AudioDecoder.zig:111-116) have no callers and duplicate `seek(0)`.
16. **Subtitles publish `loaded = true` on failure too** (Subtitles.zig:77-80). Consumers cannot tell "all cues loaded" from "load failed". Undecodable packets are also skipped silently (line 94). Publish a status enum.

### Timing / correctness
17. **AudioPlayback trims one extra frame at every seek or join:** `skip = nsFrames(from - pts) + 1` (AudioPlayback.zig:441) drops a frame even when `from - pts` is exact. That is about 21 µs per join, against the "sample-exact" claim.
18. **AudioDecoder never flushes swresample at EOF** (AudioDecoder.zig:136), so the resampler's buffered tail is lost when rates differ (for example a 44.1 kHz source). Chunk pts also ignore swr's delay. swr is configured once from the codec context, so a mid-stream change of layout, rate or format feeds it mismatched input.
19. **AudioPlayback.init (single file) with a span whose source is > 0** indexes `silent`/`decs`/`paths`, which are all empty (AudioPlayback.zig:351). Assert `source == 0` in that mode.
20. **AudioEncoder ignores `pts` after the first call** (AudioEncoder.zig:443). Discontinuities in the input are silently closed up, with no assert or gap handling.
21. **FrameQueue holds a lone last frame forever when `fps_ns == 0`** (FrameQueue.zig:106). A single-frame stream never reports `.eof`.
22. **VideoSource spins forever on a full ready ring:** `while (!s.ready.push(...)) spinLoopHint()` at VideoSource.zig:378, 589, 622 and 694. The ring holds 16 entries and up to 8 of them are slots, so more than about 8 unpolled flush or EOF markers (repeated seeks while the consumer does not poll) leave the thread spinning. `destroy()` then deadlocks, because the spin does not check `stop`. Check `stop` in the spin, or size the ring for slots plus one marker and coalesce markers.

### Format coverage (single target, but failures are silent)
- Encoder.copy (Encoder.zig:298-305) assumes 4:2:0 with two planes, `w/2` truncates odd widths, and 12-bit sources map to P010 (`signalOf` depth > 8 → 10). A 4:2:2, 4:4:4 or 12-bit transcode records an invalid `vkCmdCopyImage` instead of failing at open. Assert the format in `transcode` and `Segment.start`.
- Camera MJPEG frames that do not fit a slot (4:4:4 JPEG) are dropped with `continue` every frame and no error (Camera.zig:250). Report it through the camera's state.

---

## Checked and fine
- PipeWire runs entirely on the loop thread, so Stream's ring has no cross-thread access.
- The VideoSource Spsc handoff orders slot writes, `space` and `slot_flow` before Ready.
- Preroll and join lane swapping releases frames on the right decoder.
- Converter's AVVkFrame semaphore protocol.
- Encoder plane-copy synchronisation.
- nal Annex B ↔ length-prefixed conversion, and pod builder/reader layout.
- The fft spectrum peak is reset on every load.
- The YCbCr sampler is used only for decoded YCbCr (ycbcr-mapping rule respected).
- Audio and PipeWire tests are gated behind `test-gui` (build.zig:314-315).
