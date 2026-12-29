# Native UI guide

Read the owning feature guide and follow the input from its entry point to the rendered view. Update this map when an owner or verification command changes.

## Where to make a change

| Change | Owner | Focused verification |
| --- | --- | --- |
| What Play, Pause or a seek does | `PlayerCore` sends every input through `PlaybackTransport`. [Transport contract](playback-transport.md) | `other/tests/playback-transport-smoke.swift` |
| Browser links and AppleScript | `AppDelegate` receives links. `MediaLink` decodes one open request. `AppleScriptSupport` exposes the same player actions through [yina.sdef](../yina/yina.sdef). | [Playback examples](playback-transport.md#external-controls) |
| Track labels, selection and subtitle size | `MPVTrack` formats labels. `PlayerCore` matches streams. `MainMenuActions` changes the scale of the selected subtitle layer. [Track controls](track-controls.md) | `other/tests/subtitle-language-pairing-smoke.swift` |
| Subtitle presets and fonts | `SubtitleStyles` owns appearance. `MPVController` requests the [Cyrillic Garamond face](unified-settings.md#subtitle-styles) for text or a Quick Settings sample. mpv renders both. | `python3 other/tests/subtitle-style-smoke.py` or add `--download` for the pinned font |
| Keyboard layout | `KeyCodeHelper` normalizes recorded and typed keys. `PlayerWindowController` tries the physical key if a non-ASCII character has no binding. | Record a Cyrillic shortcut and compare it with the existing binding for the same physical key. Display and trigger a whitespace-only action safely. |
| Network and mounted SMB buffering | `PlaybackCacheBudget` in `MPVController` limits forward reads to 30 seconds locally or 60 on a stream or share, subject to a 150 MiB packet budget and any smaller preference. Explicit advanced mpv options take precedence. `PlayerCore.prepareWindowLoad` keeps packets in memory. A storage change during playlist playback refreshes read-ahead using `PlaybackInfo.isRemotePlayback`. The bundled mpv defaults to 50 MiB for backward buffering. The initial snapshot and mpv’s `paused-for-cache` observation drive the buffering button. | `python3 other/tests/playback-cache-smoke.py` and `python3 other/tests/remote-playback-recovery-smoke.py` |
| Floating cards, snap, hover and glass | `ShowFolderShelfView` handles input, frame pacing and backdrop masks. `ShowCarouselLayout.poses` applies per-card offsets to the rear path. `ShowCarouselMotion` tracks scroll direction, finger travel and snapping. `ShowCardDrag` and `ShowCardSpring` handle window drag. `ShowCardMove` handles arrivals and exits. `ShowCardPose.defocus` softens the whole shelf on launch and quit. `ShowCardPose.playVisibility` limits the sphere to sharp cards. `playLens` places it for rendering and input. `ShowCardLight` animates the resume point. `ShowCarouselRenderer` and `ShowCarousel.metal` blur each back card with its labels, then composite the cards over one shared shadow. [Welcome cards](welcome-shelf-lifecycle.md) | [Gesture timing](welcome-shelf-lifecycle.md#presentation-and-input) or [offscreen Metal render](welcome-shelf-lifecycle.md#render-a-fixture) |
| Card framing, loading and picture controls | `ShowCardFraming` finds the active picture. `PlaybackInfo` saves the mpv equalizer for `ShowCardPicture`. `cardMidtones` adjusts linear light once during texture upload. `ShowFolderCardView.placeStill` presents a cached frame while Metal prepares. The same button stays active through the first matching drawable. `ShowFolderShelfView` staggers reveals after a cache miss. `ShowCarouselRenderer.labelMask` sets the title, subtitle and episode typography. `developingLight` in `ShowCarousel.metal` controls the loading material independently of the picture. [Episode previews](welcome-shelf-lifecycle.md#episode-previews) | `python3 other/tests/welcome-artwork-quality-smoke.py` for framing or [Metal render](welcome-shelf-lifecycle.md#render-a-fixture) for the reveal and opacity |
| Empty Welcome window | `InitialWindowController` shows the clear button from `ShowFolderShelfView.installEmptyCard` after the last departure. The button uses `AppDelegate.openFile`. | With no movies or shows, click the empty glass to open the picker. |
| HDR card frames and glints | `PlayerCore.savePlaybackPosition` passes the last confirmed position to `WelcomeArtworkRequest`. `FFmpegController` preserves PQ and HLG and applies per-frame Dolby Vision metadata before `ThumbnailCache` writes lossless RGB. `ShowFolderShelfView` passes screen headroom to Metal. [Card HDR](welcome-shelf-lifecycle.md#hdr-frames-and-glass) | `python3 other/tests/welcome-hdr-smoke.py` with optional `--dolby CLIP PNG` player references |
| Opening a card into fullscreen | `InitialWindowController` carries Command through media preparation. `WelcomeCardPlayback` expands the card picture and reveals video on the first decoded render from `ViewLayer`. `MainWindowController` keeps the unified toolbar and requests [native auto-hide](https://developer.apple.com/documentation/appkit/nsapplication/presentationoptions-swift.struct/autohidetoolbar) before AppKit enters fullscreen. `FullscreenTitlebar` clears the detached window’s backing on reveal. [Playback handoff](welcome-shelf-lifecycle.md#playback-handoff) | `python3 other/tests/short-file-fullscreen-smoke.py` for routing. `other/tests/window-chrome-fade-smoke.swift` checks rollover pixels. Record a real resume with cached artwork. Inspect the top edge with Quick Settings open and closed and check the restored window. |
| Unopened movie cards | `WelcomeMovieDiscovery` selects sources, applies removal feedback and publishes suggestions through `InitialWindowController`. [Movie discovery](welcome-movie-discovery.md) | `other/tests/welcome-movie-discovery-smoke.swift` in playback preflight |
| Which episode appears on the welcome screen | `InitialWindowController.reloadShowFolders` and `ShowFolder.restoredCards`. `ShowFolder.episodeCaption` splits display text only. [Welcome shelf](welcome-shelf-lifecycle.md) | `python3 other/tests/welcome-episode-resume-smoke.py` |
| Folder playlists and subtitle discovery | `DraggingDetect` skips hidden subtrees. Playlist, subtitle and welcome scans exclude directories named like media. `AutoFileMatcher` shares the media listing with wildcard subtitle discovery and visits each subtitle directory once. | `python3 other/tests/folder-media-smoke.py` and `python3 other/tests/matcher-series-smoke.py` |
| Launching Welcome | `AppDelegate.routeInitialWindow` opens the shelf immediately on a [default AppKit launch](https://developer.apple.com/documentation/appkit/nsapplication/launchisdefaultuserinfokey). A false or missing hint can also mean a plain launch. Wait one main queue turn in that case and for Command-resume or the open panel. Explicit requests take priority. The shelf owns renderer preparation. | `python3 other/tests/finder-open-smoke.py` |
| Opening from Welcome, History or Command-launch | PlaybackOpening resolves detached history and selects one URL on the worker. PlaybackResume checks fallback against native mpv options. PlayerCore submits only the accepted generation. | python3 other/tests/command-resume-smoke.py and python3 other/tests/welcome-open-io-smoke.py |
| Where an episode resumes after close or quit | `AppDelegate` dismisses fullscreen first on Quit. `PlayerCore.savePlaybackPosition` drains background bookmark writes before stop. [Position recovery](playback-position-recovery.md) | `python3 other/tests/playback-close-position-smoke.py` |
| What the playback button shows or announces | `PlaybackControls` publishes the transport state. One SwiftUI `PlaybackButton` renders it in the floating and docked OSC. [PlaybackButton.swift](../yina/PlaybackButton.swift) | `python3 other/tests/osc-button-color-smoke.py` |
| Playback material, foreground or motion | `PlaybackControlStyle` owns clear glass, foreground, arrow press feedback and visibility transitions. The platform progress indicator owns seeking motion. AppKit and SwiftUI use the same role. [PlaybackControlStyle.swift](../yina/PlaybackControlStyle.swift) · [HDR and display changes](playback-ui-hdr.md) | `python3 other/tests/osc-button-color-smoke.py` |
| Main player surface and overlay hierarchy | `PlayerRootView` in `MainWindow.swift` owns the video viewport, PiP placeholder and native overlay arrangement. `MainWindowController` owns the existing views and native window lifecycle. [Player layout](player-root.md) | `python3 other/tests/player-root-smoke.py` |
| OSC sizing, placement or dragging | `FloatingOSCTransport`, `DockedOSCTransport` and `OSCTimelineView` render playback controls in SwiftUI. `OSCTimelineState` projects playback state, and `OSCDesignMetrics` owns spacing. `MainWindowController` switches placement, and `OSCFloatingView` routes hits to controls or the drag surface. [Positioning](osc-position.md) | `python3 other/tests/transport-controls-smoke.py` |
| Timeline thumb, track or chapter marks | `OSCTimelineState` and `OSCTimelineView` own the SwiftUI timeline. `PlaybackControlStyle.Timeline` sets chapter contrast and keeps the thumb clear. [Timeline](playback-ui-hdr.md#timeline) | `python3 other/tests/osc-button-color-smoke.py` for rendering, `python3 other/tests/timeline-style-smoke.py` for AppKit tracking |
| System Picture in Picture and window transitions | `MainWindowController` owns state and native actions; `VideoPIPViewController` owns host callbacks. The private framework declarations live in `yina/PiPBridge`. [PiP transitions](pip-transition-state.md) | `python3 other/tests/pip-boundary-smoke.py` |
| Full display height in native fullscreen | `MainWindowController` uses mpv’s picture geometry and the View menu preference to arm `NotchFullscreen` before AppKit enters its Space. `FullscreenTitlebar` clips the detached controls to the original fullscreen frame so only the movie extends beside the camera. [Fullscreen playback](#fullscreen-playback) | `other/tests/notch-fullscreen-smoke.swift` and `other/tests/window-chrome-fade-smoke.swift` |
| Downscaled 4K playback | [Metal `render_picture`](../other/metal-deps/patches/mpv-metal-macos.patch) uses bilinear chroma for inherited Lanczos when both axes shrink. It uses the current picture crop on every draw. Explicit `cscale` settings and screenshots keep their own filters. [Measurements](history/perf-investigation.md#film-comparison) | `bash other/tests/metal-videotoolbox-smoke.sh --chroma` with the patched library |
| Native HDR video | `VideoView` selects the source transfer. Native PQ uses the full automatic PQ range with mpv’s clip mapper to preserve the source black point. ColorSync maps the result to the display. HLG and conversion to SDR keep their own policies. | `python3 other/tests/hdr-source-policy-smoke.py` |
| Screenshot color | `PlaybackInfo.sourceIsHDR` selects the source range independently of display settings. The [Metal renderer](../other/metal-deps/README.md#picture-adjustments-and-hdr-screenshots) captures reshaped Dolby Vision, PQ and HLG. Older libraries use software capture. `MPVController` substitutes high-depth PNG for HDR under JPEG or WebP. `PlayerCore` copies the encoded file named in mpv’s reply. | `python3 other/tests/hdr-screenshot-smoke.py` checks the software fallback. Add `--metal` for the updated renderer and Midtones. |
| Show title, traffic lights or auto-hide | `FadeableViewController` fades the native titlebar container and the OSC in one animation group. It resolves the container again when AppKit rebuilds the toolbar. `MainWindowController` hides the cursor again after Command-scroll settles while controls are hidden. [FadeableViewController.swift](../yina/FadeableViewController.swift) | `other/tests/window-chrome-fade-smoke.swift` |
| Visibility during a seek or buffering | `MainWindowController.seekStateDidChange` holds the OSC. The SwiftUI playback button shows progress during cache stalls, remote recovery and delayed resumes. | `python3 other/tests/buffer-indicator-state-smoke.py` |
| Quick Settings sections, EQ or track selection | `PlaybackSettingsModel` owns selection and the editable snapshot. `PlaybackSettingsWindowController` binds it to the active player. [Quick Settings](unified-settings.md) · [Track behavior](track-controls.md) | `other/tests/playback-settings-smoke.swift` |
| [Midtones](unified-settings.md#midtones) | `PlaybackSettingsModel` shares the manual control and two exclusive automatic modes. `PlayerCore.setVideoEqualizer` sends the strength, mode and ceiling. `MPVController` observes those per-video options and the Metal renderer’s read-only `midtones-current`. Only the control style is global. | Run `other/tests/playback-settings-smoke.swift` with `--midtones`. See [the renderer check](../other/metal-deps/README.md#verifying-the-picture) for scene changes. |
| Quick Settings Atmos toggle | `MPVController` checks the selected E-AC-3 profile and spatial movie capability of the selected output. `PlaybackSettingsWindowController` binds the default-on preference to the shared toggle below Audio in the left column. The AVFoundation audio driver feeds the original stream to AVPlayer. | `other/tests/mpv-atmos-smoke.m` and `other/tests/playback-settings-smoke.swift` |
| Audio card Auto Gain | `PlayerCore.toggleAutoGain` owns the per-track boost and cancellation. `AudioGainScan.h` measures untagged files. [Quick Settings](unified-settings.md) | `other/tests/auto-gain-smoke.c` and `other/tests/playback-settings-smoke.swift` |

Change a resting glyph in `PlaybackButtonState.Action.symbol`. The seeking branch of `PlaybackButtonGlyph` owns its circular progress view. The control keeps its action, alignment, focus and accessibility identifier across playback states. Give a new recurring effect a semantic owner and map its Sketch Layer Style or Symbol Source to that role when maintaining the design. Preserve the settings chosen for the source material.

`AppDelegate` owns Welcome independently of the player. Browsing the shelf and dragging across it leave mpv idle until an open action reserves a player. Only request display diagnostics, mpv defaults comparisons and library versions when their log level is active. Otherwise those requests can start a second mpv core solely for logging. `FFmpegController` passes the preview operation to FFmpeg so a canceled request can interrupt opening, probing and seeking when FFmpeg polls for cancellation.

`AutoFileMatcher` keeps fuzzy distances and candidate indices local to the scan. `PlayerCore.loadPlaybackExtras` publishes a complete folder result on the main queue after checking the media identity and scan ticket. The next episode in that playlist can reuse the result. A new open or stop clears it. Verify release of file records after completion and cancellation with `python3 other/tests/subtitle-lifetime-smoke.py`.

Holding Command during launch or reopen resolves the latest entry’s Finder bookmark on the media preparation queue. After a rename, the old checkpoint is a one-open fallback behind the resolved file’s native checkpoint. An explicit open takes priority. Empty history uses the configured launch action. Verify with `python3 other/tests/playback-close-position-smoke.py`.

The right timeline label defaults to local finish time (for example, `2:20 PM`). Clicking cycles through total duration, remaining time and finish time. The player remembers the last selection. Both layouts use `DurationDisplayTextField.DisplayMode`. Add the unplayed media time divided by playback speed to the local clock, independently of countdown scaling. While paused, a visible finish time refreshes at its next minute boundary. Check the cycle with `python3 other/tests/osc-swiftui-actions-smoke.py`.

The Settings command opens Quick Settings. The legacy settings host is scoped to the Key Bindings and Plugins windows.

`ApplicationMenus` hosts the SwiftUI menu bar and Dock content. `MenuController` owns player command bindings and projects the playlist and chapter state. AppKit owns Services, recent documents, plugin adapters and the Window menu integration. Verify with `other/tests/main-menu-smoke.swift`.

File → Playlist exposes the playback queue. The Chapters menu appears when chapters are available. `AppEnvironment.sharedShowEnabled` is off. The File menu keeps its Shared Show slot hidden and disabled. Players create no sharing session, the welcome window subscribes to no rooms, and the LAN transport refuses discovery, hosting and joining. Ordinary playback, mounted volumes and local bookmarks work independently. Verify with `python3 other/tests/shared-show-disabled-smoke.py` and `other/tests/main-menu-smoke.swift`.

Playback history captures Finder bookmarks when adding entries. Archive writes serialize stored values without probing media paths. Verify with `other/tests/legacy-history-import-smoke.swift`.

History uses a SwiftUI table in `HistoryWindowController`. `HistoryRow.snapshot` formats dates off the main thread using one formatter per style. The table mounts the first page, then exposes the whole archive. Visible and selected rows resolve Finder bookmarks and progress on a bounded queue. Search and folder grouping reuse those results and check remaining paths for renames one at a time. Closing or reloading cancels pending work and invalidates stale actions. Verify the large table, blocked reads, filtering and selection with `python3 other/tests/history-table-smoke.py`.

Control–Command–L opens the SwiftUI Log table in `LogWindowController`. The controller flushes logs while visible. Native scroll notifications track whether to follow new entries.

For a direct windowed open, `PlayerCore.addInitialWindowSizeHook` reads the container's track list in mpv's `on_preloaded` hook and lets decoding continue while AppKit sizes the window. `MPVTrack.initialVideoSize` requires one video stream with unambiguous dimensions. Cropped, rotated and anamorphic video waits for output geometry.

`MainWindowController.videoWindowFrame` computes both the early frame and the one confirmed by mpv. Only confirmed geometry releases the startup hold. The first size applies immediately and later resizes honor the animation setting. Welcome owns its fullscreen transition separately.

`UIHelper.colorWell` enables opacity on each well so launching the player can leave the shared color panel unopened.

`ViewLayer.plMetalShaderCacheDirectory` supplies the [playback shader cache](../other/metal-deps/README.md#playback-shader-cache) to the renderer. Use the [first-frame timing procedure](history/perf-investigation.md#first-video-frame-2026-12-27) to distinguish a cache hit, a completed draw and a visible frame.

Playback and PiP recordings, Metal frame probes and media opening timings compile only in Debug. Run `python3 other/tests/pip-trace-smoke.py` to check both trace writers with isolated output.

## PiP shutdown

PiPTransitionState controls whether retirement can dismiss an attached video. Window close can start dismissal before player shutdown retires the controller. Only the active presenter may dismiss once. The playback preflight runs pip-transition-state-smoke.swift. The opt-in playback-app-smoke.py also requires both app processes to exit normally.

## Fullscreen playback

**View → Use Full Display Height** is on by default. On a display with a camera housing it extends picture to the top edge when the video reaches the top of the standard fullscreen viewport. A pinch inward returns to the standard height. A pinch outward restores full height on eligible video. The rendered aspect ratio is preserved and the top playback controls stay below the housing.

`NotchFullscreen` follows Horizon’s AppKit lifecycle: install the three fullscreen frame hooks before entry, raise the affected window above the fullscreen menu strip while it is key and restore its normal level when it loses key focus or exits. Raycast and other keyboard-focused overlays can appear above the video while playback stays in the same Space. The hooks forward the original geometry for other windows. If the required AppKit signatures are unavailable, the player uses standard fullscreen.

Compile the focused check with `swiftc yina/NotchFullscreen.swift other/tests/notch-fullscreen-smoke.swift -o <probe>`. Running the probe checks geometry and runtime signatures without opening a window. With approval, launch it as a regular AppKit app bundle with `--live --sample` to check the pixels on both sides of the housing, the disabled state and the restored window frame.

## Implementation steps

1. **Record the current behavior.** Identify the system controls, window chrome,
   layout constraints, and user-visible states the change touches. Preserve
   native controls, titlebar, traffic lights, toolbar, proxy icon, materials,
   keyboard behavior, and accessibility unless the request says otherwise.
   **Done when** the existing behavior and the requested difference are clear.

2. **Choose a documented native API.** Use AppKit or SwiftUI controls, layout
   guides, constraints, and materials that provide the requested behavior. For
   content under a titlebar, use the documented full-size content layout guides.
   If a native implementation is unavailable or uncertain, ask the user before
   writing custom code. **Done when** the chosen API and its expected behavior
   are documented, or the user has answered the question about custom code.

3. **Keep metrics local and sourced.** Preserve existing app-specific metrics
   when they still fit. Group values with their owning surface and reuse a value
   only when it represents the same design decision. Use system sizing and
   spacing behavior where available. Get user approval before adding invented
   spacing or sizing values; never present yina-specific values as Apple
   standards. **Done when** every changed metric has an identified source and
   no unapproved value was added.

   Current OSC reference: `OSCDesignMetrics.dockedHorizontalInset` is
   `LayoutValue(16, 12)` and is shared by both docked horizontal edges;
   `floatingHorizontalInset` is 8 points between items. Floating outer horizontal
   padding follows AppKit’s `layoutMarginsGuide`. Docked vertical padding remains
   `LayoutValue(12, 8)`, floating vertical padding remains 8 points, and the
   docked slider uses `DockedOSCLayout.playSliderInset` at 6 points on top and
   bottom. These preserve existing yina design values.

4. **Implement and check the requested states.** Keep content aligned with
   constraints and layout guides. Check minimum, typical, and maximum supported
   sizes, appearance changes, keyboard navigation, VoiceOver order, resizing,
   and full-screen transitions when relevant. **Done when** each relevant state
   has been checked and the changed controls remain usable and aligned.

5. **Respect runtime limits and report evidence.** Follow any task restriction
   on launching yina or accessing personal media. When runtime validation is
   allowed, use fixtures only. A build or structural check does not prove live
   appearance or interaction. **Done when** the report names the checks run and
   explicitly marks unverified runtime, appearance, or accessibility behavior.

## Settled behavior and exception

- Welcome uses one transparent borderless window. Keep the gaps between
  cards clear and the saved episode bound to its folder through every swipe.
  Two or three shows stay in a row. Four settle into a front pair and a
  defocused rear pair. Larger sets wrap around a lower return path.
  Use the same projected geometry for rendering and input. Apply pointer
  smoothing to parallax only. Keep direct manipulation and clicks immediate.

- Playback overlays must yield to the native window size. Use AppKit's
  `dragThatCannotResizeWindow` for the OSC's preferred size and saved position;
  `defaultHigh` can enlarge the window and break portrait video sizing. Retain
  required viewport bounds. Verify with a real resizable `NSWindow`, because a
  fixed-parent view test cannot catch this interaction. See
  [portrait window sizing](portrait-window-sizing.md) for the reproduction and
  Apple references.
- Empty titlebar blur accessories must not request the window's initial width.
  Use the documented `.bottom` placement, leave the initial width at zero, and
  update only height when metrics change. AppKit owns the remaining dimension.
  Verify native blur and actual portrait playback together.

- Playback controls, time preview, buffering and information
  overlays share the playback display's HDR headroom. The floating and docked
  OSC hosts explicitly use dark Aqua so their foreground stays white over video
  in both system themes. Other semantic colors keep their light/dark appearance,
  hue and alpha when given HDR exposure; the
  floating controls no longer opt out of that exposure. Native slider-thumb
  geometry stays intact. OSC icons use explicit opaque white rather than the
  translucent semantic label tint. Watched progress remains white, with the
  floating and docked played tracks using 45% of the available HDR lift.
  Material rebuilds retain the current content dynamic range. System menus
  and standalone Settings keep their native appearance.

## References

- [Apple HIG: Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/)
- [Apple HIG: Layout](https://developer.apple.com/design/human-interface-guidelines/layout/)
- [AppKit `NSWindow` style masks](https://developer.apple.com/documentation/appkit/nswindow/stylemask-swift.struct)
- [AppKit `NSWindow.titlebarAppearsTransparent`](https://developer.apple.com/documentation/appkit/nswindow/titlebarappearstransparent)

The application menu opens `AboutWindowController`. Its native glass window displays the application icon, name and bundle version with a single close control.
