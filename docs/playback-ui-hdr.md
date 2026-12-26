# Playback UI and HDR

The floating and docked controls, time preview, information
overlays and playback sidebars share the current playback window's HDR headroom.
The main window resolves the foreground from the display and video layer.
Moving to an SDR display, disabling HDR or entering Low Power Mode returns the
OSC to SDR. The HDR video setting lives in the View menu. Standalone Settings
and system menus follow the system appearance.

Colors retain their semantic hue, alpha and light/dark appearance; HDR exposure
is applied to those colors rather than substituting different whites for every
control. Watched progress stays white. AppKit supplies the slider’s hit area and thumb geometry. Sidebar cells retain their original colors when reused
or when HDR is disabled. Material rebuilds retain the current dynamic range.

Implementation uses Apple's [NSColor HDR exposure](https://developer.apple.com/documentation/appkit/nscolor),
[CALayer.preferredDynamicRange](https://developer.apple.com/documentation/quartzcore/calayer/preferreddynamicrange)
and [contentsHeadroom](https://developer.apple.com/documentation/quartzcore/calayer/contentsheadroom).
Layer HDR tags alone do not brighten an SDR source color. Overlay content is
above its native glass material to retain its HDR values.

`PlaybackControlStyle.foreground(headroom:)` supplies the SwiftUI play, pause
symbols, the seeking indicator and AppKit transport arrows. The button applies the
corresponding SwiftUI dynamic range to all three states. Run
`python3 other/tests/osc-button-color-smoke.py` for the rendered comparison.
The fixture checks floating and docked glyphs in extended-linear pixels and
in an AppKit bitmap at the window's backing scale. Live glass over video
requires the macOS compositor. [Apple’s ImageRenderer documentation](https://developer.apple.com/documentation/swiftui/imagerenderer)

## Timeline

The played track retains the existing 45% HDR lift. The floating and docked OSCs use a
native SwiftUI `Slider` with its thumb continuously visible. In HDR the slider presents the thumb at playback white using the native knob dimensions. Embedded Quick Settings reads the same live headroom as the timeline. Image-adjustment glyphs mask playback white above their glass background. `OSCTimelineState`
projects the player's position, chapter marks and A–B points.
`PlaybackControlStyle.Timeline` darkens chapter marks on the played track and
uses translucent track white for upcoming marks. Marks fade over the last
point before the thumb and stay hidden beneath it. SwiftUI draws the HDR thumb
above the marks. The native slider keeps its own thumb and tracking.

Slider edits send seek and scrub-hold actions to `PlayerCore`. Both timeline hosts use
`OSCTimelineGeometry.fraction` (0–1) for hover time and label placement.
The thumb and A–B markers use percentages (0–100). The tooltip can show the
full duration while the thumbnail requests a frame before EOF. The paused
decoder checks the position once after restart and rejects a mismatched frame.
Leaving the timeline cancels a visible or pending preview once. Further mouse
movement outside the timeline leaves the decoder’s idle cleanup deadline alone.
Run `python3 other/tests/timeline-preview-smoke.py` for hover times and
windowless libmpv rendering, `python3 other/tests/osc-button-color-smoke.py` for the
SwiftUI row and `python3 other/tests/timeline-style-smoke.py` for AppKit tracking.

`python3 other/tests/playback-ui-hdr-smoke.py` checks actual AppKit colors in four
appearances, extended-range values, alpha, SDR restoration, recycled-cell colors,
and layer configuration across both material styles. A real HDR display is still
needed to judge perceived brightness and the native glass compositor.
