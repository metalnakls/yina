# Quick Settings

During playback, Command-comma, a one-second press on the transport, or a secondary click on it toggles Quick Settings inside the on-screen controls. Quick Settings overlays the video viewport independently of the movable playback bar. Opening uses a 0.46-second ease and closing uses a 0.3-second smooth move. The left and right columns slide sideways. The subtitle style arrows fade and blur. The form stays mounted during the closing slide. Reduce Motion and Disable Animations switch the layout immediately. All transport placements use the same video overlay. Command-comma, Escape and Command-W dismiss the expanded controls. Clicking the video outside the controls hides them. When the active player cannot host Quick Settings, the controller uses a resizable native panel.

Audio and subtitle tracks sit on the left with EQ. Video tracks, crop, HDR and picture adjustments sit on the right. The side columns use 24-point edge insets. Both columns stay visible in portrait and square windows. While Quick Settings is open the minimum window size preserves the video aspect ratio with a 620-point shorter side, capped by the available display area. Only the individual track lists scroll. Hovering a truncated track title scrolls its full text to the edges of the title highlight while the language label stays fixed. Leaving the row restores the ellipsis. Shared track rows keep locale codes on one line and progressively blur as they scroll past the header or lower edge. The native vertical lists accept diagonal scrolling without horizontal elasticity. The OSC uses shared SwiftUI glass cards for subtitle, audio and video tracks, timing, crop, HDR, EQ and image adjustments. Quick Settings leaves mpv subtitles at their playback position. During gaps in text subtitles or with subtitles off it draws “yina subs.” through mpv using the selected style. The sample clears when a cue appears or settings close. Visible image subtitle tracks retain their own rendering. The Subtitle track header has earlier and later arrows that adjust timing by 0.1 seconds per press. Two borderless style buttons extend outward from the text. Their chevrons scale with the subtitle font and use the same HDR white as the adjustment icons. Their layout follows the cue text and font metrics and the buttons share the persisted style action with the fallback panel. The fallback panel provides subtitle style selection. The EQ shows fixed columns of pulsing dots while the playback transport is playing an audio track. Pausing freezes the pattern. Resuming continues from the held phase. Reduce Motion holds the dots still. The Audio card’s SwiftUI Auto Gain button applies a constant boost for the selected track. It uses ReplayGain tags when available or scans a file on a silent decoder for integrated loudness and true peak. The button shows scan progress and reuses the measured gain for that track while the file remains open. Press again to cancel or restore the original gain. The EQ curve redraws from the current bass, mid and treble gains. It edits three groups of the ten-band equalizer and double-click resets a group. A full-width Atmos toggle appears directly below Audio in the left column for a detected Dolby Digital Plus Atmos track on a spatial-capable output. It defaults to on and retains the user’s choice between films. HDR and the View menu share one availability check and toggle action for native HDR and supported SDR expansion. The fallback panel retains the segmented Picture, Audio and Subtitles form.

## Midtones

Press Command-comma during playback. **Midtones** is below HDR on the right.
Leave Contrast at 0 when trying Midtones.

- **Auto** chooses the lift for each scene. The slider follows the picture.
- **Up to 50** does the same with a ceiling. Move the slider to change that
  ceiling. The button shows the limit and the number beside Midtones shows
  the lift in use.

Press the active button again to return to the previous manual strength.
With both buttons off, set Midtones to 0 for the original picture.
The lift tapers off toward highlights. Peak values above 600 nits stay at
their original level in native HDR. SDR white stays put.

Use the ellipsis to choose **Midtones** or **Midtone Lift** as a slider or
**Midtone Lift** as a button. Changing the control keeps the same strength.
The button switches between 0 and the previous strength, initially 50.
The control choice is shared across videos. Manual strength, mode and
ceiling follow the picture settings in mpv’s watch-later data. Reset
restores manual control at 0 with a ceiling of 50. Older libraries show
only the controls they support.

## Subtitle styles

The arrows and the fallback panel share `SubtitleStyles.apply`. The five presets use mpv’s `force` mode on both tracks. Embedded restores `no` for authored styles. A fresh profile starts with Bitchy. Keep the values in `DefaultPreferences.plist` in sync with that preset. Existing selections and custom fonts survive launch.

The regular Garamond face needs Cyrillic coverage. If the installed face lacks it or is missing, a visible text track or the Quick Settings sample triggers a shared request for the [merged font](https://github.com/metalnakls/Garamond). The app verifies the pinned size and SHA-256 before using the file under `~/Library/Caches/tsmc.yina/Fonts/`. Core Text registers it for the current process. Playback, the sample and PiP use Times New Roman while waiting or offline. A late download cannot change the selected preset. Clean starts skip downloads.

Run `python3 other/tests/subtitle-style-smoke.py --download` to render English and Russian cues through the bundled mpv with an isolated cache. Add `--preview /path/to/Subtitles.png` for a strip of the five rendered presets. Omit `--download` for an offline run.

### Compare mpv with Core Text

Run `python3 other/tests/subtitle-style-smoke.py --compare /path/to/output --download` on a Mac with Metal and FFmpeg with 10-bit libx264. For an offline comparison use `--font /path/to/AppleGaramond.ttf` in place of `--download`. The probe checks the merged face against its pinned digest. It writes 1× and 2× sheets for SDR and BT.2100 PQ.

The left column captures mpv's Metal drawable before display mapping. The right column draws the same English and Russian lines with Core Text. It matches the [libass line height](https://github.com/libass/libass/blob/0.17.5/libass/ass_font.c#L267-L280) and approximates [blur](https://github.com/libass/libass/blob/0.17.5/libass/ass_render.c#L968-L986), outlines, shadows and boxes. The half-blur and zero-blur rows affect only the probe.

On the 2× sample with blur off the Garamond text occupied 459 × 151 pixels in mpv and 455 × 151 in Core Text. Both lost contrast against the 180-nit field because the preset has no outline and a fully transparent shadow. **Keep the 0.42 blur.** The softness is intentional.

### Adaptive contrast study

The [offscreen Metal prototype](../other/tests/subtitle-adaptive.metal) compares the original with a moving shadow, dark ink, brighter HDR white and local exposure. Core Text supplies one cached Garamond mask per cue. Metal meters the picture behind it. Playback still uses mpv.

In the moving reflection the shadow left a visible edge and dark ink could reverse partway through a word. The follow-up player changes brightness across the caption as a whole. It leaves the movie outside the glyphs intact.

The 2× study uses a 16-pixel metering grid with 42 ms attack and 260 ms release. Reset its history on cuts and seeks. Pass the soft glyph coverage and its 5 px and 15 px Gaussian blurs in the three mask channels. The scene uses linear RGB in nits with 203-nit paper white and a 1,000-nit peak. Local exposure caps the lift of the type at 40% or the available headroom. The preview has fixed headroom and does not measure the display.

### Auto HDR playback prototype

The [test app](../other/tests/subtitle-player/) runs separately from yina. **O** uses the original mpv pass. **A** lets a reflection brighten the letters it passes under. Both modes use the same libass glyphs and 0.42 blur. Open a movie with **Command-O** and select a track or **Show Sample** in the subtitle menu. **Command-1** returns to the muted water fixture.

The [Metal shader](../other/tests/subtitle-player/Exposure.metal) samples the current drawable through the libass masks. One GPU threadgroup per track measures a 16 × 4 grid fitted to the visible text. Coverage weights and a soft neighborhood filter smooth out individual sparkles. Bilinear interpolation carries the light across strokes and letter gaps. Only glyph pixels change. Auto HDR needs a shader-readable drawable. Original keeps the framebuffer-only path. Colored and image overlays retain the original renderer.

Each area moves from 180–203 nits on dark water into HDR over reflections. White tops out at the lower of 1000 nits or 203 times the screen’s current headroom. SDR stays within its own range. There is no gray crossover or shadow. At the display ceiling a clipped reflection can still hide a stroke. Each area follows a critically damped response in perceptual signal space. It moves immediately and reaches 95% of a step in half a second. A paused seek samples the destination directly.

For a local rebuild run `python3 other/tests/subtitle-player/build.py renderer --objects <libplacebo-meson-build>` with the prepared Metal renderer objects. Then run its `app --movie <clean-six-second-PQ-clip>` step. The app expects the installed yina frameworks and the Cyrillic Garamond face. Run the unsigned build with `--measure <output-directory>` before the `sign` step. This test times the final Metal command buffer after warmup and captures stills only after timing. It excludes the window compositor and does not measure battery drain.

On the 2560 × 1440 PQ water fixture at 24 fps and 1.55× headroom the field ranged from 184 to 188 nits on dark water and 274 to 309 over glare. At 1.50 seconds the left and right halves averaged 265 and 209 nits. At 2.90 seconds they averaged 205 and 250. These are targets before glyph coverage and display mapping. At simulated 4× headroom glare produced 590 to 782 nits. The largest step over 67 moving frames at 4× was 0.015 in normalized PQ signal.

The offscreen run used VideoToolbox and two lines of dialogue throughout. After 48 warmup frames the test alternated modes in balanced blocks of 144. Over 576 frames per mode the original and Auto HDR median GPU times were 4.31 and 4.46 ms. Means were 4.32 and 4.42 ms. Process CPU time was 1.04 and 1.11 seconds respectively. There were three display drops in Original and one in Auto HDR with no decoder drops. Check sustained playback before integrating the effect.

## Owners

Subtitle text and window size changes use `refreshCue` to update the current caption, secondary caption visibility and sample overlay. Track and filter changes still rebuild the playback snapshot. Verify with `python3 other/tests/quick-settings-refresh-smoke.py`.

- `PlaybackSettingsWindowController.show(for:section:toggle:)` routes commands, binds to the active player and chooses the host. It sends user actions to the player and feeds playback snapshots to the model. [PlaybackSettingsWindowController.swift](../yina/PlaybackSettingsWindowController.swift)
- `SubtitleStyles` owns the persisted subtitle appearance. mpv renders the subtitle.
- `PlaybackSettingsModel` owns the shared editable snapshot. `PlaybackSettingsCards` builds the embedded cards; `PlaybackSettingsView` builds the fallback form with native controls. `PlaybackSettingsPanel` owns fallback window sizing and restoration. [PlaybackSettingsView.swift](../yina/PlaybackSettingsView.swift)
- `OSCFloatingView` limits the playback material to the transport row as the settings expand, leaving the individual cards over the video. `MainWindowController.setQuickSettingsHost` attaches the overlay to the video viewport and keeps the OSC visible. `OSCSettingsExpansion` keeps the form mounted until its SwiftUI removal transition completes and reuses it when opening interrupts a close. [OSCSettingsExpansion.swift](../yina/OSCSettingsExpansion.swift)

An EQ drag publishes one complete snapshot and sends one action per changed whole-decibel value. `PlaybackSettingsModel` checks every frequency in the edited group so custom gains survive in the other groups. `PlayerCore` builds the mpv filter only when the queued operation runs.

The standalone fixture covers section selection, EQ update counts and band preservation, panel geometry and appearance. From the checkout, compile and run it in an excluded temporary directory.

```sh
xcrun swiftc -parse-as-library yina/PlaybackSliderThumb.swift yina/PlaybackSettingsView.swift \
  other/tests/playback-settings-smoke.swift -o "$TMPDIR/yina-settings-smoke"
"$TMPDIR/yina-settings-smoke"
```

The first opening lays out the full track cards beyond the video edges before starting their slide. Compile `yina/OSCSettingsExpansion.swift`, `yina/PlaybackSettingsView.swift`, and `yina/PlaybackSliderThumb.swift` with `other/tests/osc-settings-expansion-smoke.swift` to measure the cold slide and check interrupted reopening and reduced-motion dismissal in an unshown AppKit window.
