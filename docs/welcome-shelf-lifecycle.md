# Welcome cards

Welcome displays one card per resumable show and up to three suggestions for unopened movies. There is no file list. History and the system recent documents menu retain their own data. When there are no movies or shows, `ShowFolderShelfView.installEmptyCard` provides one clear glass button without text or an icon. Clicking it invokes the existing `AppDelegate.openFile` picker. File drops use the global open policy.

## Presentation and input

`InitialWindowController` owns one transparent, borderless window. Its `ShowFolderShelfView` runs a `CAMetalDisplayLink` while the window is visible and cards are present or finishing their exits. Temporary occlusion pauses the link and holds the last drawable, HDR mode and orbit. Closing clears the showing flag before AppKit can deliver a late visibility change. Closing or finishing the last removal invalidates the link and discards the layer so an old episode cannot flash on reopen. Close also cancels artwork work and pending media preparation. Run `python3 other/tests/welcome-shelf-lifecycle-smoke.py` to exercise the presentation gate.

Each card has a native button and a masked `NSGlassEffectView` using the clear style. The system glass extends beyond the face. `ShowFolderCardView.updateSilhouette` clips its blur at the same cubic corners and straight edges as Metal. The mask follows the card's perspective without fading inward. The glass material and shader control translucency. Keep the glass active behind clear areas throughout the reveal, including on the back row. The rear material retires over the last 6% as the photograph takes its place. For a normal launch into Welcome, AppDelegate starts preparing the shared Metal renderer on a worker during launch. The shelf asks for the same renderer on its own worker. This lets compilation of the bundled shader overlap window creation without blocking the main thread. Unsupported devices retain native buttons. Reduce Transparency disables the desktop material. Reduce Motion and Disable Animations skip tilt, drift, spring travel and artwork fades.

Sharp front cards draw directly to the window. For each defocused card, `ShowCarouselRenderer` draws the picture, labels, glass and reflections together into a separate region at display resolution. `ShowCarousel.metal` applies a horizontal Gaussian blur there and a vertical blur during back-to-front compositing. The radius follows depth. Transparent margins let the image soften past the rounded outline without mixing in a neighbor. The renderer reuses the two intermediate textures until the shelf closes or empties. Generate SDR image mipmaps in linear light and use the projected pixel footprint for rear photographs and text. Generate the label mask at 4× when the text or card size changes.

`ShowCarouselRenderer` draws one soft shadow beneath the whole group in the final pass. Its bounds follow the projected faces and shrink as outer cards fade away. Each pane casts a short neutral contact shadow. Keep the movie and loading colors inside the bevel. The progress tip casts its own light.

Drag any card or the space between cards to move the window. A card click becomes a native window drag after three points. During the drag, the display link samples the pointer in screen coordinates. Each card follows the filtered velocity on a separate damped spring. The grabbed card stays closest to the pointer. The other cards trail farther and take longer to settle. The spring also drives a slight tilt and stretch in the projected plane. The window keeps its crop until the springs settle. The logical layout stays fixed as the window changes size.

`ShowCardDrift` holds the ambient bob, tilt and moving reflections at their current phase throughout a drag. Fast pulls build up the trailing movement sooner. The display link samples the last movement even when the mouse button comes up between frames. After release, the springs get 160 ms on their own. Drift speed then eases back over 560 ms. Another drag pauses the motion immediately. Artwork, the progress reveal and the play piece keep their own timing.

Run `python3 other/tests/welcome-scroll-anchor-smoke.py` to check drag response, rebound and carousel snapping at 60, 90 and 120 Hz.

Scroll with a mouse or trackpad, or use the arrow keys to change the selection. `ShowCarouselMotion` accumulates the first two points of precise travel before locking the axis. It smooths small steps at low speeds and uses the full finger travel for haptics and snapping. Trackpad pauses hold position until AppKit reports release or cancellation. Only devices without gesture phases use a timeout. Measure that timeout on the input clock. Display-link presentation times can be several frames ahead.

The spring predicts one destination from release velocity and ignores the system momentum tail. A fast flick can coast up to six additional card positions before rounding. The window can grow during a swipe and shrinks to fit once the cards settle. Small rows keep their order, four shows share the front and back equally, and larger libraries follow a looping path. There are at most ten visible cards. Direction changes can interrupt a snap. Each card keeps a random offset for its return path. `ShowCarouselLayout.poses` varies the spacing, height, size and tilt only at the back. The offset drops to zero at the front and under Reduce Motion.

The first batch comes into focus together over 340 ms from the first draw. A visible Welcome window quitting with cards pulls them out of focus together over 210 ms while shutdown work proceeds. Empty, hidden and reduced-motion windows skip this wait.

Later arrivals and departures blur the whole card, including the lettering. Keep the last presented pose of each surviving identity. `ShowCardMove` interpolates the projected corners to the new layout, including changes in aspect ratio. Removed cards leave hit testing immediately. The final departing card keeps the surface visible until the empty prompt can fade in. A quick reversal reuses the same native button and texture.

The rim starts at 2.65 card points along a straight edge. The curved corners add up to 2.75 points, and the side turning toward the light adds up to 1.35 more. The same width drives the refraction and side sample. A short internal reflection gives the exposed corner depth. The progress light follows its own path.

Hovering over a sharp front card turns it slightly left. `ShowCardPose.playVisibility` draws the sphere back behind the face before that card blurs. The same factor reduces the sphere's hit area. The rest of each card, including the back row, remains clickable. The glass sphere travels around the lower edge, gaining a little apparent size as it comes forward. `ShowCardPose.playLens` supplies the center, radius and phase to both input and Metal. The sphere and play piece stay sharp and travel together. On pointer exit a quicker spring takes them behind the face, which hides both at once. Hover and scroll velocity move short highlights around the rim.

The shelf targets 120 fps for all visible animation, including the ambient drift. The display's maximum refresh rate caps the request. In Low Power Mode the shelf requests 15 Hz at rest and up to 60 Hz during interaction, loading, reveals and focus pulls. To measure actual presentation, count positive `MTLDrawable.presentedTime` samples during a visible swipe. A display-link callback alone does not establish that a frame reached the screen.

For launch timing, record the launch request and entry into Swift main on the same monotonic clock. Their difference includes system validation and library loading. Report the first launch after signing separately from a repeat. Track window ordering, first fit, artwork cache writes and the first presented frame with a visible card independently. Ignore fully transparent frames during the opening focus pull. Compare frame intervals only across uninterrupted visible swipes, since covering the window pauses its display link.

The shader traces rays through water and glass to the movie image. Keep the image beyond the focal plane so detail survives in the center. Feather the refracted card edge and its reflection on the back wall before drawing the jelly and the front highlights. The play triangle sits just behind the sphere's equator. Its lit fold reaches the same white as the title. The thin outer curves transmit more of the picture than the milky core. The front window reflection travels across the triangle and a faint reflection bends along the lower wall. The sphere's silhouette picks up light only from the illuminated directions.

`ShowCarousel.metal` takes four subpixel samples inside the visible sphere and resolves their premultiplied colors in linear light. This smooths the triangle, refraction and outer edge together. Keep the sampling pattern fixed relative to the display pixel as the card turns. The movie, labels and other cards retain their normal sampling cost.

`ShowFolderCardView` drives a separate `ShowCardSpring` from the projected sphere's velocity. `playBend` moves the tip and its inner reflection together. The base stays anchored and the sphere keeps its shape and hit area. Slow ambient drift falls below the spring threshold. Reduce Motion holds the triangle still.

Click anywhere on a visible card or its sphere to resume the episode or start the movie. Return opens the selected target, including during a snap. The projected rounded silhouette determines the hit area. A click stays with its original card through small hover movements. The **remove** item hides a show until its next play or dismisses a suggested movie and lowers the source’s ranking. Keep the card identity on both the button and menu item. Removing a card leaves media and playback history intact.

## Playback handoff

Only a winning Welcome open can start the transition. The player verifies its preparation token and waits for the media worker while the cards remain interactive. Command-click or Command-Return opens fullscreen directly even after the modifier is released. Otherwise the fullscreen-on-open preference applies. Reduce Motion and Disable Animations skip the card expansion.

The chosen pane turns forward as its lettering clears. A cached picture follows the glass into the player. Native fullscreen entry starts after the 160 ms focus motion even when a drive is still seeking. With no picture the first decoded frame can take the same route. A forced clear cannot replace the cover. `ViewLayer` reports the first successful video render because the compositor can discard a drawable behind an opaque picture without presenting it. Remove the cover over 100 ms and release the transport hold. A single redraw at 150 ms helps paused media. If the renderer stalls for 1.5 seconds after output readiness the same fullscreen route releases the hold.

AppKit sizes the window once during entry. Core Animation expands the video container from the selected pane’s screen coordinates while releasing its crop and corners. Close Welcome on entry even if its picture still covers the loading video. The same player and audio session continue through the move. Keep the full unified title bar in fullscreen. AppKit moves the filename and traffic lights into a separate window. Hide only the solid layer behind that row and leave the native controls and reveal intact. Check the row height and the movie’s top edge separately. Exit restores the windowed toolbar and normal playback frame. Close, replacement, minimization, PiP and failed entry clear the observer, hold and viewport override.

## Episode resume

On launch and reopen, the shelf uses saved folder identities and the newest matching entries in local playback history. Ignore standalone file entries in older snapshots. A dedicated history queue can publish the episode, target, progress and artwork key while the availability queue is blocked on a volume. The media worker resolves the selected Finder bookmark. Full validation handles moved files and newly discovered shows, then saves the shelf. Both passes reject obsolete generations.

Run `python3 other/tests/welcome-episode-resume-smoke.py` for first display, dismissal, selection and renamed media. Run `python3 other/tests/welcome-open-io-smoke.py` for rapid selections while media workers are blocked.

## Episode previews

The glass starts at its last known picture aspect. Older snapshots can use dimensions from the local artwork header on the history queue. Only unknown cards start at 16:9. Card widths and heights are capped at 240 and 196 design points respectively. Width-to-height ratios outside 0.42 to 2.8 crop to the nearest bound. Metal places all type above the reflections. Contact and cast shadows follow the glyphs, with stronger contrast over light and transparent areas. The default system title starts at 19.5 pt bold, the subtitle at 11.5 pt medium and the episode number at 10.5 pt semibold with monospaced digits. The title can wrap and shrink to fit. The episode number has its own backing, independent of the material. When the filename includes an episode name, it appears below the show title. Movie suggestions omit both labels. The resume URL and accessibility action keep the original filename. The window scales the entire composition down to fit a smaller screen.

The shelf accepts timeline previews that cover the calculated shape at 2× scale. It retains dedicated 960-pixel frames even for unusually wide sources. A reused button clears its picture when the episode or checkpoint changes. Memory and disk lookups reject frames more than 1/24 second from the checkpoint. A matching local frame can appear before the original volume responds. A change in file size or modification date triggers a refresh.

`ShowCardFraming` inspects a bounded luminance plane on the artwork worker. A crop requires matching black strips on opposite sides and a broad transition into visible detail. The card retains a first dark frame. When the source aspect still matches, it can reuse a known crop if the old margins are still dark. A dark stop frame keeps its own pixels and can reuse the known margins. Only the preview is cropped. Keep the cache and player frame intact.

After the initial focus pull, additional cards arrive about 76 ms apart, capped at 320 ms per batch. Deal the ten materials in `ShowCarouselRenderer.Exposure` without replacement. On longer shelves, a card entering the visible group trades a duplicate for an unused material. Keep the phase and material of cards that stay visible. A 32 KiB displacement texture shapes the moving materials. Its two channels store neighboring slices of noise for the flame volume. Only the sand samples the fine grain. Loading and loaded cards use the same rim.

Each card integrates its own pace from the display interval. The flames rise slowly, the sand drifts, the leaves pause between gusts and the swells gather speed and ease off. At the back, each exposure runs at 5% of its front speed. Integrate the depth adjustment into elapsed time to preserve continuity when a swipe reverses.

For each visible loading canopy, `leafVertex` bends the branches and rotates leaves about their stems. `leafShadow` stores the near and far shadows, transmitted light and folded leaf detail in a reusable 512 × 320 texture. The tips cast softer shadows. Composite the sky only through gaps so the blades leave no bright outline over the movie. The same light reaches the glass edge and the play lens. The renderer skips this pass after the picture clears.

During a cache lookup the card waits for its local picture. A hit enters the shared focus pull with its picture already visible. A previous stop from the same dedicated cache entry can appear immediately while the decoder refreshes it. Only a miss starts a loading material. After a fresh decode `ShowFolderShelfView.scene` starts the largest visible ready card. The next reveal can start 550 ms later. A newer picture replaces queued artwork in place or crossfades over one focus interval on the same episode and shape.

In `ShowCarousel.metal`, `Exposure.opacity` controls how much of the native glass shows through each material. `Exposure.cover` holds the picture back until the card gets its turn. The moving material then lights, refracts and focuses the incoming frame according to its local brightness. Clear areas reveal the native glass while waiting. The movie becomes opaque to the rim as the material clears, even on a bright desktop.

- Fire travels upward in one pulse. Hot pockets open behind its leading edge and join to uncover the picture.
- A gust carries loose sand across the pane. The dense bank gives way after the airborne grains.
- Sunlight brings the picture into focus between the branches. Leaf shadows stay on the picture until the wind lifts them away.
- The water rocks between the sides at the bottom. One rising sheet bends the picture along its trailing edge.
- Frost grows from branching veins. A warm seam thaws the pane across the crystals.
- Aurora curtains separate along a moving fold of light.
- Ink stretches between opposing currents. The picture breaks through the thinner pigment first.
- Silk gathers into folds. The hem pulls its shadow across the picture.
- Projector light opens between two moving gate blades.
- Three prism facets separate the colors and carry a displaced slice of the picture along the last edge.

Reduce Motion presents the available frame immediately. An unsuccessful request leaves a still surface.

The texture worker samples a three-by-three grid of local colors after the crop and picture adjustments. The shader interpolates nearby swatches along each edge. Neutral regions contribute no tint. Artwork textures and mipmaps are prepared on content changes. There is no synchronous GPU readback on a display tick.

`PlaybackInfo.rememberCardPicture` saves observed equalizer settings on close and updates them after pending mpv changes finish. Automatic Midtones uses the lift applied to the last scene when available. Cards without a snapshot use numeric picture settings in advanced mpv options when enabled. Framing follows the show or movie. Picture settings follow the file. Both stores use opaque identifiers and retain at most 32 records each. Clearing history clears both. Run `python3 other/tests/welcome-artwork-quality-smoke.py` for framing and picture fixtures.

The texture worker applies brightness, contrast, saturation, gamma and hue to the source signal. The optional `cardMidtones` pass then works in linear light before mipmap generation. It uses the player’s strength from 0 to 100 and protects black and peaks at or above 600 nits for HDR or 203 nits for SDR. Older snapshots use zero. At zero the renderer skips this pass and its pipeline creation. The disk frame stays unadjusted.

The progress tip follows the lower glass edge. Keep `ShowFolderCardMetrics.progressTip`, `ShowCardPose.contains` and the shader’s cubic corner equation in sync. `ShowCardLight` draws the taper up to the saved position, then holds the tip there. Each show has its own timing, brightness and dispersion. The reflection moves along the played portion and fades before repeating. Reduce Motion and Disable Animations set the final position immediately and freeze the reflections. An unopened [movie suggestion](welcome-movie-discovery.md) has no progress light or episode capsule.

## HDR frames and glass

Use one 960-pixel picture for the final engine checkpoint when history, resume and caching are enabled for a show. For BT.709 video with BT.1886 gamma between 960 and 1920 pixels wide and at most 1080 high, request a single subtitle-free RGBA frame from the player before the stop command. Copy the reply while mpv owns it. Resize and encode off the main thread. A changed media identity or invalid payload falls back to the original source. Both routes apply the video transfer before saving sRGB. Larger or HDR sources keep the tagged single-frame decode. Skip that seek for a matching cache entry. The history barrier releases after the atomic write or 750 ms. During a normal window close the request can continue for two seconds. A missed save retries on the next shelf refresh. Nothing samples active playback.

For a single saved-position frame `FFmpegController` keeps PQ or HLG in a tagged 16-bit image. When the decoded frame carries Dolby Vision metadata it resamples the base planes and applies the frame’s polynomial or multiple regression curves, color matrices and PQ transfer. The result is BT.2020 PQ even when the source has no transfer tag. Version 6 stores one lossless RGB PNG per title. Older cards remain usable while their sources are offline and refresh once available. Timeline previews keep their SDR format.

`ShowCarouselRenderer` converts HDR artwork to extended linear sRGB in a half-float texture. ColorSync represents 203 nits as one unit. Match the PQ video layer’s 100-nit reference on the film and its temporary fullscreen cover. Use the same policy for SDR only when playback sends it to the EDR output. Leave ordinary SDR at unit scale. Fade the vignette and reflections with the lettering. Apply the display limit without increasing the exposure of the labels and glass. See [Apple’s Metal guidance](https://developer.apple.com/documentation/metal/performing-your-own-tone-mapping).

Run `python3 other/tests/welcome-hdr-smoke.py` with FFmpeg and the prepared dependencies. The fixture checks the player’s SDR stop frame without a readable source, the transition before a late first frame and a fresh launch with offline PQ and HLG clips. It compares card and fullscreen reference whites, tests SDR fallback and verifies Midtones and the progress highlight. Pass `--dolby CLIP PNG` for each eight-stripe Dolby Vision fixture and its neutral 16-bit PQ player screenshot. Compare rendered RGB at all eight centers including after relaunch. Measurements use an offscreen Metal surface.

## Render a fixture

From the checkout root, use a disposable output directory already excluded from Time Machine for `$scratch`.

```sh
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$scratch/Modules" \
  yina/AppEnvironment.swift yina/OSCExtendedDynamicRange.swift yina/ShowFolder.swift yina/ShowCarousel.swift \
  yina/ShowCarouselRenderer.swift yina/ShowFolderShelfView.swift \
  other/tests/welcome-carousel-smoke.swift -o "$scratch/carousel"
"$scratch/carousel" --clean-start --reveals --hover --render "$scratch/carousel.png"
```

The default fixture uses synthetic shows. It does not open a window or play media. `--reveals` moves a twenty-show deck forward and backward and checks that the visible materials stay distinct and stable. It checks native mask coverage along the rim and corners, then renders all ten materials over a test picture. It checks for motion and translucency while waiting, full coverage, a moving boundary between material and finished picture, and an opaque final frame with no last-frame cut. The optional PNG shows the settled Metal pass. On a warm launch each cached card should show its picture as it comes into focus. With fresh decodes the largest ready card should reveal first. Desktop blur, live input, hardware feedback and accessibility need a running window. The same source list with `welcome-shelf-dismiss-smoke.swift` as the last input covers the native button and menu paths.

For standalone interactive previews such as Jelly Play, include `other/tests/welcome-preview-controls.swift` and call `installWelcomePreviewMenus(for:)` after setting the window title. Give the window close and minimize support. Leave modified keystrokes to AppKit so the standard app and window commands work even in a borderless preview.

In Clear Cards, `welcomePreviewCount(for:)` maps 0 to the shared empty glass and 1–9 to the card count. The plus key fills all ten slots. Preserve each remaining card and its light when resizing the shelf. Reuse cached artwork under distinct preview identities for larger counts. Scroll to browse, press S to hold the materials and Space to reveal the pictures. B toggles View → Clear Glass between regular and clear system glass. Apply the selected style to new cards too. Use the bracket keys to rotate the materials and R to shuffle. `WelcomePreviewStudy` keeps three comparisons on the same deck. T cycles the larger title, compact text and original fonts. P cycles the current tilt, a front-facing pane with stronger picture and text parallax, and a gentler tilt. C cycles the original corners, a rounder shape and a drop that spreads into the movie frame. Keep these shortcuts in the preview window.
