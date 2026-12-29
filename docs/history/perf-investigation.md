# Performance investigation

Working notes for the open CPU / memory issue. Not user documentation.

## Playback power and scaling (2026-12-29)

**Downscaled 4K uses bilinear chroma on either power source.** The
[Metal renderer](../../other/metal-deps/patches/mpv-metal-macos.patch)
checks the decoded long edge (3840–4096 pixels) and requires both
dimensions of the visible picture to shrink. For that draw only it
replaces inherited Lanczos with bilinear on the color planes. An explicit
[`cscale`](https://mpv.io/manual/stable/#options-cscale) or a customized
inherited filter wins. Screenshots and the main picture filter keep
their existing behavior.

The earlier Lanczos path used 1920 × 2160 and 3840 × 2160 textures even
for a 960 × 540 output. Bilinear removes the first pass. It can soften
colored edges. See [moving HDR footage](#moving-hdr-footage) for the
comparison on the updated renderer.

### What the renderer spent on test patterns

GPU milliseconds per frame. Each figure is the median of three run means.
The small target models PiP. The large target includes letterboxing.

| Source → output | Target pixels | Inherited Lanczos | `cscale=bilinear` | `cscale=bicubic_fast` |
| --- | --- | ---: | ---: | ---: |
| 4K PQ → PQ | 960 × 540 | 9.16 | 3.16 | 3.64 |
| 4K PQ → PQ | 3024 × 1964 | 10.17 | 4.77 | 5.20 |
| 4K SDR → SDR | 3024 × 1964 | 10.00 | 4.23 | — |
| 4K SDR → expanded PQ | 3024 × 1964 | 9.90 | 4.94 | — |
| 1080p SDR → SDR | 3024 × 1964 | 7.60 | 6.20 | — |
| 1080p SDR → expanded PQ | 3024 × 1964 | 7.41 | 6.85 | 6.07 |

The small PQ case went from five render encoders per frame to four.
The large PQ case went from six to five. Neither needed a compute encoder.
Switching off SDR expansion alone gave no consistent GPU win. The panel's
power cost is outside this measurement.

| 4K PQ target | Median CPU as % of one core | Median physical footprint |
| --- | ---: | ---: |
| Small · Lanczos → bilinear chroma | 4.65 → 5.15 | 320 → 302 MiB |
| Large · Lanczos → bilinear chroma | 4.24 → 4.94 | 561 → 591 MiB |

CPU varied between launches. The larger target's footprint ranges overlap
(560–607 and 545–591 MiB). There is no general CPU or memory saving here.
Also setting `dscale=bilinear` and `correct-downscaling=no` on the small
target reached 0.46 ms with two render encoders and 214 MiB. That skips
anti-aliasing during a 4× reduction. Check fine patterns in motion before
considering it. Avoid applying the entire [mpv fast profile](https://github.com/mpv-player/mpv/blob/v0.42.0/etc/builtin.conf)
because it changes dithering and HDR processing too. [IINA's investigation](https://github.com/iina/iina/issues/5697#issuecomment-3321412031)
also traced higher GPU load to scaling.

### Film comparison

Three frames from Netflix's [Meridian](https://opencontent.netflix.com/)
([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)) cover street
signs, a face in shadow and cars in daylight. The P3-D65 PQ masters were
3840 × 2160 RGB TIFFs with 16 bits per channel. Frames 00552, 07592 and
17535 were encoded together as HEVC Main 10 with 4:2:0 chroma at CRF 10.
Each pair used the same paused VideoToolbox P010 frame. Only `cscale`
changed. The original setting restored the exact 1440 × 810 pixels in
all three scenes.

The table counts pixels where **every** RGB channel stayed within one
BGRA10_XR code step. It compares the rendered P3 PQ surfaces before
display adaptation. A code step is a digital difference. Its visibility
depends on color and brightness.

| Target | Street | Face | Cars |
| --- | ---: | ---: | ---: |
| 960 × 540 | 100.00% | 99.97% | 99.64% |
| 1440 × 810 | 99.98% | 98.29% | 96.87% |
| 3024 × 1701 | 99.54% | 86.05% | 82.68% |

The largest single-channel difference on the large target reached 28
steps in the car scene. A cluster of differences sits near a license
plate. The [Apple output comparison](playback-engines-2026-12-01.md#native-hdr-output-2026-12-29)
uses the same three frames.

### Moving HDR footage

Three moving shots from a 4K Dolby Vision Profile 8.1 MKV were decoded
through VideoToolbox in P010. The offscreen test stepped two renderers
through 72 consecutive frames per shot at each of two sizes. All 432
pairs had matching timestamps. For each pixel take the maximum absolute
difference over RGB channels on the BGRA10_XR PQ surface. For motion
compare the change in each channel since the previous frame between the
two filters. The table shows the lowest percentage across the three
shots at each size. It includes normal dithering.

| Target | Within one code step | Frame-to-frame change within two steps |
| --- | ---: | ---: |
| 960 × 435 | 99.98% | 99.9987% |
| 3024 × 1370 | 99.60% | 99.9426% |

The largest cluster of changing differences in the toughest shot was
around backlit hair. Five consecutive crops showed no obvious color
trail. The largest difference in a single channel reached nine steps
at screen size. These are short samples before display adaptation.

To check the new default we fixed dithering to ordered in both test
contexts. The output then matched forced bilinear pixel for pixel at
both reduced sizes. At native size and enlarged it matched forced
Lanczos. The two explicit settings produced different pixels. Run
`bash other/tests/metal-videotoolbox-smoke.sh --chroma` against the
patched library for a generated paused resize test. It checks cropped
4K, cinema 4K and 1080p. Use `YINA_TEST_MPV_LIBRARY` for a staged build.

### Real-time playback cost

In separate runs on the updated library we played the three shots at
23.976 fps with no readback. After 48 warmup frames each run measured
72 fresh frames. We varied the order of the filters. These are
medians across shots. Each cell shows forced Lanczos → new default.

| Target | GPU ms/frame | Render encoders/frame | CPU % of one core | Footprint MiB |
| --- | ---: | ---: | ---: | ---: |
| 960 × 435 | 8.05 → 3.66 | 5 → 4 | 5.99 → 5.65 | 278 → 265 |
| 3024 × 1370 | 10.81 → 6.66 | 6 → 5 | 6.59 → 4.38 | 447 → 433 |

Both paths kept direct hardware decode and PQ. All 864 measured frames
had GPU completion times and neither drop counter increased. GPU time
fell by 55% and 38% respectively. The short CPU and footprint samples
overlap. The process energy counter varied in both directions.

A second comparison sampled the macOS `GPU Energy` counter in the
[IOReport Energy Model](https://docs.rs/crate/macmon/latest/source/src/sources.rs)
on AC power. Divide the change in nanojoules by elapsed seconds and
10⁹. Each pair used the same shot and target for 192 fresh frames per
setting after 48 warmup frames. Two pairs had playback drops and one
also had a zero counter reading. Repeating those pairs with intermediate
samples every 12 frames gave complete intervals without drops.

The estimated whole-GPU power fell in all six valid pairs. At 3024 × 1370
the differences ranged from 0.55 to 0.84 W. At 960 × 435 they ranged
from 0.33 to 2.71 W. Other apps contribute to this counter. The wide
range at the smaller size makes the magnitude especially uncertain.
These offscreen tests cannot establish battery life or panel power.

### Scope and reproduction

- The test pattern probe used the installed patched mpv 0.42.0
  and libplacebo 7.387.0 on M1 Pro. Their Mach-O UUIDs matched the prepared
  libraries. Use the [Metal smoke harness](../../other/metal-deps/metal-smoke.m)
  as a starting point. Replace its polling and screenshot steps with the
  libmpv update callback and an offscreen layer. Enable advanced control
  and leave `video-sync=audio` at its default.
- Use a moving 24 fps test pattern. Compare 3840 × 2160 HEVC Main 10
  tagged BT.2020/PQ and BT.709 SDR plus 1920 × 1080 H.264 SDR.
  Check the decoded transfer. The first encoder output lost its PQ tag
  and was excluded. These patterns measure work only.
- Each process used direct VideoToolbox (P010 or NV12) with frame
  interpolation off. There was no audio track or subtitle track.
  Use auto peak for native PQ and P3 PQ with Reinhard at 1600 nits for
  the SDR expansion example. The latter is a fixed comparison target.
- Skip 24 fresh frames. Sum [Metal command buffer GPU durations](https://developer.apple.com/documentation/metal/mtlcommandbuffer/gpuendtime)
  over the next 48 frames and divide by 48. Measure process CPU time
  over elapsed time and sample `ri_phys_footprint` at the end. Vary the
  run order. Some starts dropped frames during warmup. No drop counter
  increased during the measured intervals.
- This excludes the app UI and display link as well as WindowServer and
  the panel. It measures neither battery life nor startup speed. Actual
  system PiP and sustained battery drain still need on-screen checks.

### What to test next

1. Compare the same scenes in Release at fixed brightness on battery.
   Alternate settings after warmup. Measure energy per playback minute
   alongside frame drops and audio sync. Check saturated edges and
   gradients in motion with both subtitle tracks. Verify the real PiP
   drawable size when entering and leaving PiP. Watch the first
   presented frame for shader stalls when switching.
2. Keep native HDR. [Low Power Mode](../../yina/VideoView.swift#L502-L507)
   already suppresses SDR expansion. The [display callback](../../yina/VideoView.swift#L195-L214)
   reports swaps. [Drawing](../../yina/ViewLayer.swift) follows mpv updates
   or explicit redraws. A blanket 60 Hz cap gives uneven 24 fps cadence
   on a fixed-rate display. Measure wakeups separately.
3. The [Metal backend](../../other/metal-deps/patches/libplacebo-metal.patch)
   made 144 redundant layer assignments per 48 frames. Each frame set
   the format and EDR flag and color space again. Cache stable settings
   while still updating frame metadata.
   The [embedded renderer](../../other/metal-deps/patches/mpv-metal-macos.patch)
   also uploads packed subtitle images on every draw containing them.
   [Upstream mpv](https://github.com/mpv-player/mpv/blob/v0.42.0/video/out/vo_gpu_next.c#L346-L388)
   checks the bitmap change ID. Track it with the actual texture across
   recycling. Both savings remain unmeasured.
4. For a longer session track actual `hwdec-current` through seeks and
   episode changes. Compare equivalent memory snapshots after preview
   teardown and check for a plateau. Keep remote buffering intact.
5. [Apple's rendering guidance](https://developer.apple.com/documentation/xcode/improving-your-app-s-rendering-efficiency)
   makes a direct sample-buffer comparison worthwhile for plain video.
   [mpv #18954](https://github.com/mpv-player/mpv/pull/18954) proposes a
   separate output driver with narrow Dolby Vision support. It bypasses
   gpu-next picture controls. [Apple DTS](https://developer.apple.com/forums/thread/830764)
   also identified a limitation with sample-buffer PiP on macOS. Keep
   the existing Metal path available.

## Symptom

- Reported: app reaches ~1 GB and pins CPU near 100% after being left running
  for one to two hours in the background.
- Reproduced once as visibly laggy video playback.

## Evidence collected

Two `sample` traces in `yina-traces/` (outside Git, they are large and
machine-specific):

| File | When | Footprint | Notes |
|---|---|---|---|
| `cpu-sample.txt` | 10 min after launch, idle | 658 MB | fully idle, no busy frames |
| `cpu-sample2.txt` | 1 h after launch, video playing | 939 MB | threads still mostly blocked |

### What was inactive during these samples

These samples did not capture the reported CPU spike and cannot rule out an
intermittent fault in the paths below.

- **No runaway loop or spin.** Every thread is parked in a blocking primitive
  (`__psynch_cvwait`, `__workq_kernreturn`, `__select`, `mach_msg2_trap`).
  The first sample contains zero non-idle frames.
- **Not audio.** `AQConverterThread`, `audioqueue.source` and
  `audio.IOThread.client` are all blocked in `_pthread_cond_wait`, which is
  normal CoreAudio behaviour.
- **Not the EDR path.** `updateOSCExtendedDynamicRange(force:)` was the heaviest
  yina-owned frame in the first trace (15 samples), but it is guarded by a 0.05
  headroom delta and is not a plausible source of sustained load.
- **Not logging or telemetry.** `Logger.enabled` is
  `enableAdvancedSettings && enableLogging`, both defaulting to false, and
  `enableAdvancedSettings` is 0 in the live preferences domain.

### What the traces DO show

- Footprint grows 658 MB -> 939 MB over roughly 50 minutes. This is the real,
  unexplained finding.
- The only sustained non-idle work is AGX GPU colour conversion
  (`agxsTwiddleAddressCommon` in `AGXMetalG13X`, ~1900 samples) plus ffmpeg
  HEVC decode. On an HDR display this is the expected cost of the colour
  pipeline, not a fault. It plausibly explains laggy playback while the CPU
  reads as idle, because the work is on the GPU.
- `PlayerCore.syncUITime` fires from a timer and blocks in
  `mp_dispatch_lock` / `mpv_get_property`. It is waiting on mpv, not spinning.
  It is a plausible *contention* point if mpv is busy, but it is not burning
  CPU on its own.

## Open questions

1. What owns the 658 -> 939 MB growth? A `vmmap -summary` taken while the app
   is up, compared against the 152 MB `Malloc Large` baseline observed at the
   10-minute mark, would separate frame backing stores from a genuine leak.
2. What produces the 100% CPU? Neither trace captured it. The 100% reading
   was not reproduced in any sample so far, so it may be a distinct,
   intermittent condition.

## Slow media opening (2026-10-05)

The user confirmed that the player-window lifecycle fix stops the video-open
crash, but reported a slow opening. Existing system logs show Metal starting
during opening; they do not establish which yina stage accounts for the delay.
No playback or app interaction was performed for this investigation.

In Debug builds, `PlayerCore` records cumulative opening timings in the system log under
subsystem `tsmc.yina`, category `MediaOpening`, independently of the session
logging preference. Stages cover options, renderer/window setup, load request
and return, file-loaded callback, and showing the window. Only the player
number, stage, and elapsed milliseconds are recorded; paths/URLs are omitted.
Separate `mpv initialized` and `core ready` durations cover first-core startup,
including plugin loading. Those durations use their own start points; the
remaining stages measure cumulative time from the main-window open request.

Read the timings after a user opens media:

    /usr/bin/log show --last 10m --style compact --predicate 'subsystem == "tsmc.yina" AND category == "MediaOpening"'

Media still loads after player-window setup. The existing file-opening
architecture check passes; starting earlier could reintroduce callbacks into
uninitialized views. No opening-speed improvement is claimed yet.

## First video frame (2026-12-27)

An instrumented yina 12 Release build opened a silent local 640×360 H.264 clip
at 24 fps with a clean profile. One warm launch with stack sampling took
**1.848 s** from process launch to the first presented video drawable.

| Interval | Elapsed | Work on the path to the first frame |
|---|---:|---|
| Launch to file request | 889 ms | AppKit, menus, color panel, player window, engine and renderer setup |
| Request to file loaded | 174 ms | mpv open and load hooks |
| File loaded to first video draw | 126 ms | Video configuration and delivery to the render queue |
| First video draw | 636 ms | `mpv_render_context_render`, including libplacebo shader work |
| Render return to presentation | 24 ms | Metal presentation |

These are rounded intervals from one trace. File preparation took under 1 ms
on its worker. The call to `mpv_initialize` took 3 ms. Its completion reached
the UI later, after other initialization and player window work. Creating
`NSColorPanel.shared` in `applicationDidFinishLaunching` took 139 ms here and
up to 269 ms in the other traces. The two first launches of freshly signed
builds spent 884 and 1,104 ms before Swift main, versus 90–138 ms on relaunch.

The render queue sampled inside `pl_render_image_mix`, GLSL translation and
`make_library` waiting on the Metal compiler. The [Metal backend](../../other/metal-deps/patches/libplacebo-metal.patch)
can reuse translated shader source and still calls `newLibraryWithSource`.
The samples identify work inside the render interval without assigning the
whole interval to compilation.

Correlate `MPV_RENDER_PARAM_NEXT_FRAME_INFO` with the matching drawable's
positive `presentedTime`. Exclude initial empty draws, redraws before video,
hidden targets and discarded drawables. In a separate launch the first
video draw and eight more drawables had zero presentation times while
AppKit resized the window. Keep tracing through the resize. On another
launch the clock advanced at 2.69 s even though the host never became
eligible to draw. Playback position alone cannot measure the first frame.

### Shader cache comparison

The embedded Metal renderer had no cache attached when it looked up a video
shader. The [renderer patch](../../other/metal-deps/README.md#playback-shader-cache)
now reuses the translation from GLSL to Metal source across launches.

For the same silent clip, separate processes drew through the signed
renderer with VideoToolbox on an offscreen 1280×800 layer. A first run with
an empty translation cache took 1,610 ms to render the first video frame.
It also incurred Metal compiler work, so it is separate from the paired
comparison below. These measurements end when the draw returns.

| Translation cache | Draw times in ms | Median | Shader work per draw |
|---|---|---:|---|
| Disabled | 146.8, 114.4, 112.9 | 114.4 ms | 10 shader stages translated |
| Warm | 31.0, 29.7, 29.4 | 29.7 ms | 5 pass hits, 0 stages translated |

A separate comparison of translated source, archived Metal libraries and
full pipeline archives gave medians of 27.9, 28.2 and 28.2 ms respectively.
The five source entries used 20 KiB on disk. The archives used 184 KiB and
writing them inline took the draw to 133 ms with the translation cache warm.
Truncating one disposable entry rebuilt just that pass and the next process
hit all five again.

### Window sizing and presentation

The initial window was acquiring 1280×800 drawables while the configured
video needed 640×360. Applying the final frame without animation shortened
the resize to about 10 ms. Two or three drawables still disappeared because
the file-loaded property replies arrived after the first video draw began.
The preloaded hook exposed the container dimensions about 140 ms earlier.
Sizing there eliminated the extra scaling passes on this clip. All five
relaunches presented the first video drawable.

Three relaunches with translated shader source took 750, 863 and 987 ms to
the first presented frame. The two uncached comparisons took 1,002 and
1,027 ms. But the first launch of the newly signed build took 3,238 ms.
It spent 1,014 ms before Swift main and 1,026 ms in the first draw despite
three translation hits. That result motivated saving compiled pipelines
after creation on a utility queue.

### Compiled pipelines across builds

The preceding build wrote all three archives after its first video frame
was presented. A fresh signed Release build then used those archives with
the same generated 640×360 H.264 clip. The test window stayed above other
windows during measurement. Each launch used a clean profile and shared
only the isolated shader cache. All four loaded the three translations and
compiled pipelines, kept the color panel unopened and presented the first
640×360 video drawable without a discard.

| Launch | Before Swift main | First video draw | Launch to presentation |
|---|---:|---:|---:|
| First after signing | 1,054 ms | 49 ms | 1,806 ms |
| Relaunch 1 | 68 ms | 45 ms | 746 ms |
| Relaunch 2 | 69 ms | 46 ms | 771 ms |
| Relaunch 3 | 69 ms | 45 ms | 754 ms |

The relaunch median was **754 ms**. The first launch after signing had an
existing shader cache. A new shader combination still needs compilation.
Separate launches vary in loader and UI time, so the difference in total
time cannot all be attributed to shader caching.

## Retention fixes

The logger's pending buffer and visible log list now retain at most 10,000
entries. Pending entries are trimmed in batches, and append notifications are
coalesced before reaching the main queue. The full session still goes to disk;
Save All exports that file when logging is enabled.

Completed JavaScript timeouts now release their timers and callbacks. Pending
timer creation can be cancelled before it reaches the main run loop, and timer
ownership is synchronized across plugin queues.

Thumbnail error paths release their FFmpeg contexts and file descriptors. HDR
preview images own their pixels after conversion. Welcome artwork reads only
the selected cache frame, and cache eviction can run repeatedly under one
serialized budget check. These changes address concrete retention and repeated
work; they do not establish the cause of the intermittent 100% CPU report.

Focused regressions run with `bash other/tests/optimization-smoke.sh`. Recheck
the long-running symptom with hot CPU samples and before/after VM summaries.

Validation on 2026-10-04 passed cache v2/v4 compatibility, malformed-cache
rejection, concurrent cache budgeting, bounded logs with full file export,
plugin timer cancellation and callback release, and FFmpeg error cleanup/HDR
pixel ownership under Address Sanitizer. A synthetic 101-frame cache took
0.485 seconds for 50 single-preview reads before the change and 0.094 seconds
afterward. This benchmark measures the cache reader, not full welcome-window
latency or the reported long-running CPU/memory symptom.

## Deliberately not changed

Tone mapping stays enabled. An earlier hypothesis that HDR tone mapping was the
cause of the lag was investigated and rejected: the display is HDR-only, so
this is the normal colour path, and upstream enables it by default. The code
default was aligned to `true` to match upstream `2b2f3c8c`.

## Black playback investigation (2026-10-05)

- Removing background track suspension did not resolve the user's black-screen report.
- Two stack samples of the user's running playback process showed the mpv play loop,
  Matroska reads, and subtitle processing, with the VO thread waiting. They did not
  capture video rendering or drawable acquisition; this alone does not establish
  why rendering is absent.
- Opening stage logs reached renderer initialization, file loaded, and window shown
  within 186 ms for the traced opening.
- The media contains H.264 video and AC-3 audio. An isolated probe using the installed
  libraries selected video/audio track 1 and obtained 1916 x 1076 video dimensions,
  both with null output and with a Metal render context. It used no window or sound
  and disabled configuration and watch-later persistence.
- macOS denied debugger attachment to the installed app, so live view and track
  state could not be read through the debugger.
- Added system-log snapshots at file loaded and window shown: selected tracks,
  codecs, pause state, video/layer bounds, attachment, and hidden state. mpv warnings
  and errors now reach `PlaybackFailure` even when file logging is disabled; message
  text is private because it can contain media paths or URLs. No preferences changed.
- Fresh diagnostics showed `vid=no`, no video decoder, and zero media dimensions,
  while the attached, visible view and layer both had 640 x 360 bounds. A fatal
  `vo/libmpv` event preceded renderer initialization. The isolated harness reproduced
  "No render context set" when force-window was enabled before context creation,
  although its later load recovered video selection. This distinguishes an observed
  initialization fault from a fully reproduced black-screen sequence.
- Moved force-window activation after programmatic window initialization and its
  render-context setup. Added an opening-order regression check. A user playback
  check is still required.
  Stack samples and temporary probes are outside the repository.

- The user reopened build `202610051120`: the early fatal VO error disappeared,
  but `vid=no` and absent video dimensions persisted. The order fix addresses a
  real initialization error but does not yet resolve black playback.
- Added selection snapshots after mpv initialization, plugin setup, window setup,
  and load stages, plus explicit app video-track requests. These record only
  option values and counts, to locate when video selection becomes disabled.

### Verified outcome

The user selected the video track and confirmed the picture appeared, then quit,
reopened, and confirmed the same video opened normally without selecting a track
again. Fresh logs show `vid=1`, `option_vid=1`, H.264 decoding, and 1916 x 1076 media
dimensions. The blank view was caused by video selection being None, rather than
an incorrectly sized or hidden video view. The exact origin of the earlier disabled
selection is not proven; background suspension previously changed `vid` to `no`,
but no current app track request was logged during the failed openings. That
suspension path remains removed. The separate early VO initialization error is
fixed. No user preferences or watch-later files were edited by the investigation.
# Captured AVFoundation CPU loop — 2026-10-07

The user reported 99% CPU, and a live read confirmed 97.4%. Captures and detailed handoff notes are saved outside Git at `/Users/wsb/yina/yina-traces/cpu-spike-20261007-1528/`. The hot sample identifies mpv's `avfoundation event` queue: 7,533 of 7,580 thread samples were under its dispatch drain, dominated by `AVMediaDataRequester` and mpv's audio-feed callback. The sampled footprint was about 849 MiB, peak 939 MiB; this does not prove a leak.

The pinned AVFoundation driver stopped media-data requests at EOF, but left them registered after a zero-sample read without EOF. A ready renderer can immediately invoke that empty callback again. An isolated AVFoundation probe produced 6,378,033 callbacks in one second; stopping requests reduced that to one.

`other/metal-deps/patches/mpv-metal-macos.patch` now handles zero-sample reads through the same stop/restart contract as EOF. `ao_start()` re-registers requests when audio returns. The regression harness extracts the actual patched callback and lifecycle, with a scripted mpv buffer and real muted AVFoundation renderer: baseline fails; patched empty-read, data-return, pause/resume, EOF and shutdown checks pass. `other/tests/mpv-avfoundation-smoke.sh` also validates the rebuilt libmpv with muted synthetic audio through five pause/resume cycles with advancing time, EOF, reopen and stop. Native EOF checks use the end-file event, since its property can disappear when media unloads; resume checks allow asynchronous audio timing.

The old Meson build references the pre-rename checkout, and Homebrew FFmpeg/libass have drifted from the lock. For this targeted fix, only the changed audio-driver object was recompiled using packaged headers; pinned objects were relinked against existing `deps/lib` libraries. No public exports were added or removed, and no other packaged dependency changed. The patch applies to clean sources at the exact manifest pin. A future full clean dependency build must resolve lock drift explicitly, not silently upgrade the stack.

This fixes a reproduced callback loop. Long-session confirmation in the user's app remains pending; the app was not operated during investigation or testing.
