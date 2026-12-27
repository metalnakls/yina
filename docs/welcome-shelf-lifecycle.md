# Welcome cards

Welcome displays one card per resumable show and up to three suggestions for unopened movies. There is no file list. History and the system recent documents menu retain their own data. When there are no cards, the existing “play something” prompt appears in the center. File drops use the global open policy.

## Presentation and input

`InitialWindowController` owns one transparent, borderless window. Its `ShowFolderShelfView` runs a `CAMetalDisplayLink` while the window is visible and cards are present or finishing their exits. Closing clears the showing flag before AppKit can deliver a late visibility change. Occlusion and close invalidate the link. Close also cancels artwork work and pending media preparation. Run `python3 other/tests/welcome-shelf-lifecycle-smoke.py` to exercise the presentation gate.

Each card has a native button and a masked AppKit backdrop. The window server blurs the desktop under the front cards. Their masks fade out as the glass becomes opaque further back. The shader is bundled as a text resource and compiled once on the renderer queue. Unsupported devices retain native buttons. Reduce Transparency disables the desktop material. Reduce Motion and Disable Animations skip tilt, drift, spring travel and artwork fades.

Front cards draw directly to the window. For each returning card, `ShowCarouselRenderer` draws the picture, labels, glass and reflections together into a separate region at display resolution. `ShowCarousel.metal` applies a horizontal Gaussian blur there and a vertical blur during back-to-front compositing. The radius follows depth. Transparent margins let the image soften past the rounded outline without mixing in a neighbor. The renderer reuses the two intermediate textures until the shelf hides or empties.

`ShowCarouselRenderer` draws one soft shadow beneath the whole group in the final pass. Its bounds follow the projected faces and shrink as outer cards fade away. Each card keeps a short contact shadow. The reflection below its lower edge samples progressively softer levels of the artwork texture and fades toward both corners.

Drag any card or the space between cards to move the window. A card click becomes a native window drag after three points. During the drag, the display link samples the pointer in screen coordinates. Each card follows the filtered velocity on a separate damped spring. The grabbed card stays closest to the pointer. The other cards trail farther and take longer to settle. The spring also drives a slight tilt and stretch in the projected plane. The window keeps its crop until the springs settle. The logical layout stays fixed as the window changes size.

`ShowCardDrift` holds the ambient bob, tilt and moving reflections at their current phase throughout a drag. Fast pulls build up the trailing movement sooner. The display link samples the last movement even when the mouse button comes up between frames. After release, the springs get 160 ms on their own. Drift speed then eases back over 560 ms. Another drag pauses the motion immediately. Artwork, the progress reveal and the play piece keep their own timing.

Run `python3 other/tests/welcome-scroll-anchor-smoke.py` to check drag response, rebound and carousel snapping at 60, 90 and 120 Hz.

Scroll with a mouse or trackpad, or use the arrow keys to change the selection. `ShowCarouselMotion` accumulates the first two points of precise travel before locking the axis. It smooths small steps at low speeds and uses the full finger travel for haptics and snapping. Trackpad pauses hold position until AppKit reports release or cancellation. Only devices without gesture phases use a timeout. Measure that timeout on the input clock. Display-link presentation times can be several frames ahead.

The spring predicts one destination from release velocity and ignores the system momentum tail. A fast flick can coast up to six additional card positions before rounding. The window can grow during a swipe and shrinks to fit once the cards settle. Small rows keep their order, four shows share the front and back equally, and larger libraries follow a looping path. There are at most ten visible cards. Direction changes can interrupt a snap.

When a card arrives or leaves, keep the last presented pose of each surviving identity. `ShowCardMove` interpolates the projected corners to the new layout, including changes in aspect ratio. Removed cards leave hit testing immediately. The final departing card keeps the surface visible until the empty prompt can fade in. A quick reversal reuses the same native button and texture.

Hovering turns the card slightly left and brings a glass sphere from behind the lower corner. `ShowCardPose.playLens` supplies the center, radius and phase to both input and Metal. The sphere uses the playback controls’ fade preferences, with a quicker return spring on pointer exit. `playPeak` holds the depth reached during entry so the full sphere fades in front of the card on exit. Hover and scroll velocity move short highlights around the rim.

The shelf targets 120 fps for all visible animation, including the ambient drift. The display's maximum refresh rate caps the request. In Low Power Mode the shelf requests 15 Hz at rest and up to 60 Hz during interaction. To measure actual presentation, count positive `MTLDrawable.presentedTime` samples during a visible swipe. A display-link callback alone does not establish that a frame reached the screen.

The shader traces rays through water and glass to the movie image. Keep the image beyond the focal plane so detail survives in the center. The soft play triangle sits just behind the sphere's equator. Its neutral, milky layers scatter light at different depths. The front window reflection travels across the triangle and a faint reflection bends along the lower wall. The sphere's silhouette picks up light only from the illuminated directions.

`ShowCarousel.metal` takes four subpixel samples inside the visible sphere and resolves their premultiplied colors in linear light. This smooths the triangle, refraction and outer edge together. Keep the sampling pattern fixed relative to the display pixel as the card turns. The movie, labels and other cards retain their normal sampling cost.

`ShowFolderCardView` drives a separate `ShowCardSpring` from the projected sphere's velocity. `playBend` moves the tip and its inner reflection together. The base stays anchored and the sphere keeps its shape and hit area. Slow ambient drift falls below the spring threshold. Reduce Motion holds the triangle still.

Click anywhere on a visible card or its sphere to resume the episode or start the movie. Return opens the selected target, including during a snap. The projected rounded silhouette determines the hit area. A click stays with its original card through small hover movements. The **remove** item hides a show until its next play or dismisses a suggested movie and lowers the source’s ranking. Keep the card identity on both the button and menu item. Removing a card leaves media and playback history intact.

## Playback handoff

Only a winning Welcome open can start the transition. The player verifies its preparation token and waits for the media worker to finish while the cards remain interactive. When fullscreen on open and animations are enabled, the picked card faces forward and the ordinary player window fits just inside its glass edge. The native controls stay hidden until the transition finishes.

After output becomes ready, the first presented Metal drawable triggers a short crossfade to live video. The same player, audio session and video layer continue through AppKit’s fullscreen animation. The normal window frame is calculated separately for exiting fullscreen. Close, replacement, minimization, PiP, a missing drawable and failed fullscreen entry restore the window and controls. Other opens and Reduce Motion use the usual presentation path.

## Episode resume

On launch and reopen, the shelf uses saved folder identities and the newest matching entries in local playback history. Ignore standalone file entries in older snapshots. A dedicated history queue can publish the episode, target, progress and artwork key while the availability queue is blocked on a volume. The media worker resolves the selected Finder bookmark. Full validation handles moved files and newly discovered shows, then saves the shelf. Both passes reject obsolete generations.

Run `python3 other/tests/welcome-episode-resume-smoke.py` for first display, dismissal, selection and renamed media. Run `python3 other/tests/welcome-open-io-smoke.py` for rapid selections while media workers are blocked.

## Episode previews

The glass follows the aspect of its decoded frame. A 16:9 placeholder stands in until the first frame arrives. Card widths and heights are capped at 240 and 196 design points respectively. Width-to-height ratios outside 0.42 to 2.8 crop to the nearest bound. The episode number sits near the top. When the filename includes an episode name, it appears below the show title. Movie suggestions omit both labels. The resume URL and accessibility action keep the original filename. The window scales the entire composition down to fit a smaller screen.

The shelf accepts timeline previews that cover the calculated shape at 2× scale. It retains dedicated 960-pixel frames even for unusually wide sources. Matching decodes survive history refreshes. The controller discards stale disk and decode results. A reused button clears its artwork when the episode changes. A missing frame displays slowly turning currents of light. The first image emerges through that motion as soon as it is available. An unsuccessful request leaves a still surface. An updated frame for the same episode and shape crossfades over two seconds. The artwork worker samples colors from each side of the frame for a faint tint in the edges of dark glass. A colorless frame can reuse the previous palette of the same episode. Textures and mipmaps are prepared on content changes. There is no synchronous GPU readback on a display tick.

The progress tip follows the lower glass edge. Keep `ShowFolderCardMetrics.progressTip`, `ShowCardPose.contains` and the shader’s cubic corner equation in sync. `ShowCardLight` draws the taper up to the saved position, then holds the tip there. Each show has its own timing, brightness and dispersion. The reflection moves along the played portion and fades before repeating. Reduce Motion and Disable Animations set the final position immediately and freeze the reflections. An unopened [movie suggestion](welcome-movie-discovery.md) has no progress light or episode capsule.

## HDR frames and glass

For a single saved-position frame, `FFmpegController` keeps PQ or HLG samples in a tagged 16-bit image. The dedicated card cache uses HEIC for HDR and JPEG for SDR. Version 5 marks a card processed by this path. A previous JPEG can appear immediately, then refresh when the video is available. The smaller timeline strip stays in its existing SDR format.

`ShowCarouselRenderer` converts HDR artwork to extended linear sRGB in a half-float texture. The Metal shader uses the same display headroom as the playback controls for the title and the illuminated face of the play control. The episode number and subtitle stay dimmer. The shader raises frame highlights while protecting shadows and rolls bright colors into the available range. The surface uses premultiplied linear light. The HDR preference and the current display determine whether to request EDR. Extra frame brightness also follows the tone mapping preference and Low Power Mode. See [Apple's Metal guidance](https://developer.apple.com/documentation/metal/performing-your-own-tone-mapping).

Run `python3 other/tests/welcome-hdr-smoke.py` with FFmpeg and the prepared local dependencies. It decodes generated PQ and HLG bars, compares fresh and cached cards at 4× headroom, checks the 1× fallback and draws a progress highlight over an SDR frame. It measures offscreen pixels. The actual display and desktop composition determine perceived brightness.

## Render a fixture

From the checkout root, use a disposable output directory already excluded from Time Machine for `$scratch`.

```sh
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$scratch/Modules" \
  yina/AppEnvironment.swift yina/OSCExtendedDynamicRange.swift yina/ShowFolder.swift yina/ShowCarousel.swift \
  yina/ShowCarouselRenderer.swift yina/ShowFolderShelfView.swift \
  other/tests/welcome-carousel-smoke.swift -o "$scratch/carousel"
"$scratch/carousel" --clean-start --hover --render "$scratch/carousel.png"
```

The default fixture uses synthetic shows. It does not open a window or play media. The PNG covers the Metal pass. Desktop blur, live input, hardware feedback and accessibility need a running window. The same source list with `welcome-shelf-dismiss-smoke.swift` as the last input covers the native button and menu paths.

For standalone interactive previews such as Jelly Play, include `other/tests/welcome-preview-controls.swift` and call `installWelcomePreviewMenus(for:)` after setting the window title. Give the window close and minimize support. Leave modified keystrokes to AppKit so the standard app and window commands work even in a borderless preview.
