# Welcome cards

Welcome displays one card per resumable show. There is no file list. History and the system recent documents menu retain their own data. When there are no shows, the existing “play something” prompt appears in the center. File drops use the global open policy.

## Presentation and input

`InitialWindowController` owns one transparent, borderless window. Its `ShowFolderShelfView` runs a `CAMetalDisplayLink` while the window is visible and cards exist. Closing clears the showing flag before AppKit can deliver a late visibility change. Occlusion and close invalidate the link. Close also cancels artwork work and pending media preparation. Run `python3 other/tests/welcome-shelf-lifecycle-smoke.py` to exercise the presentation gate.

Each folder has a native button and a masked AppKit backdrop. The window server blurs the desktop under the front cards. Their masks fade out as the glass becomes opaque further back. Metal softens the returning cards past their outlines. It composites the pictures, native text masks, reflected light and short mirrors in a single transparent pass. The shader is bundled as a text resource and compiled once on the renderer queue. Unsupported devices retain native buttons. Reduce Transparency disables the desktop material. Reduce Motion and Disable Animations skip tilt, drift, spring travel and artwork fades.

Drag a card, scroll or use the arrow keys to change the selection. Finger travel controls position directly. The spring predicts one destination from release velocity and ignores the system momentum tail. The resting layout depends on the number of shows. Small rows keep their order, four shows share the front and back equally, and larger libraries follow a looping path. There are at most ten visible cards. Direction changes can interrupt a snap. The system haptic performer handles hover and the detents during direct manipulation.

Clicking a visible card resumes that episode. Return resumes the selected target, including during a snap. The projected rounded silhouette determines the hit area. Blank space drags the window. The **remove** item in the context menu hides the show until it is played again without deleting media or history. Keep the folder identity on both the button and the menu item.

## Episode resume

On launch and reopen, the shelf uses saved folder identities and the newest matching entries in local playback history. Ignore standalone file entries in older snapshots. A dedicated history queue can publish the episode, target, progress and artwork key while the availability queue is blocked on a volume. The media worker resolves the selected Finder bookmark. Full validation handles moved files and newly discovered shows, then saves the shelf. Both passes reject obsolete generations.

Run `python3 other/tests/welcome-episode-resume-smoke.py` for first display, dismissal, selection and renamed media. Run `python3 other/tests/welcome-open-io-smoke.py` for rapid selections while media workers are blocked.

## Episode previews

The glass follows the aspect of its decoded frame. A 16:9 placeholder stands in until the first frame arrives. Card widths and heights are capped at 240 and 196 design points respectively. Width-to-height ratios outside 0.42 to 2.8 crop to the nearest bound. On narrow cards the title wraps above the bottom-right play symbol. The window scales the entire composition down to fit a smaller screen.

The shelf accepts timeline previews that cover the calculated shape at 2× scale. It retains dedicated 960-pixel frames even for unusually wide sources. Matching decodes survive history refreshes. The controller discards stale disk and decode results. A reused button clears its artwork when the episode changes. An updated frame for the same episode and shape crossfades over two seconds. Textures and mipmaps are prepared on content changes. There is no synchronous GPU readback on a display tick.

The progress tip follows the lower glass edge. Keep `ShowFolderCardMetrics.progressTip`, `ShowCardPose.contains` and the shader’s cubic corner equation in sync. Animated light moves independently of the saved position. The renderer refracts the underlying picture near the curved sides and keeps text on a separate plane. The [movie discovery proposal](welcome-movie-discovery.md) describes future unopened cards.

## Render a fixture

From the checkout root, use a disposable output directory already excluded from Time Machine for `$scratch`.

```sh
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$scratch/Modules" \
  yina/AppEnvironment.swift yina/ShowFolder.swift yina/ShowCarousel.swift \
  yina/ShowCarouselRenderer.swift yina/ShowFolderShelfView.swift \
  other/tests/welcome-carousel-smoke.swift -o "$scratch/carousel"
"$scratch/carousel" --clean-start --hover --render "$scratch/carousel.png"
```

The default fixture uses synthetic shows. It does not open a window or play media. The PNG covers the Metal pass. Desktop blur, live input, hardware feedback and accessibility need a running window. The same source list with `welcome-shelf-dismiss-smoke.swift` as the last input covers the native button and menu paths.
