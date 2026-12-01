# Floating control position

The floating OSC stores its vertical position relative to the displayed video
image. Changing the surrounding letterbox area no longer changes that position
when the image stays at the same screen coordinates and size. Rotation uses the
same cached display aspect ratio as the player window.

Existing saved positions migrate when video geometry first becomes available.
Only the playback row starts an OSC drag. Dragging exposed video moves the window. Quick Settings cards consume their own interactions. The controls remain draggable, including deliberate placement in a letterbox
area, and remain constrained to the available viewport.

`python3 other/tests/osc-geometry-smoke.py` exercises the production geometry,
including equal image rectangles in different viewports, migration, portrait
rotation, and small windows. Live fullscreen transition animation remains a
separate runtime check; the supplied screenshots were historical references.

The floating and docked transport rows are SwiftUI. The floating host and its transport stack are constrained to the full bar width so the timeline expands with the glass. The row reserves the playback button height. The glass view takes the row height plus its vertical insets in both settings states. `other/tests/transport-controls-smoke.py` checks the hosted width at multiple window sizes. `OSCTimelineState` receives
the player snapshot; `OSCTimelineActions` sends seek, scrub and A–B interactions
back through the existing player. Docked Force Touch speed controls retain AppKit's
multilevel accelerator at the platform boundary. Quick Settings continues to
use its existing host.

Narrow portrait windows shorten the preferred transport width to leave 24 points on each side when centered.

Quick Settings temporarily centers the floating transport at the 8.5% bottom anchor. While centered its glass responds to presses and dragging the bar pulls it slightly before release returns it to the anchor. Closing animates back to its saved position. Drag snapping captures either axis within 16 points and releases beyond 24 points.

The floating bar anchors its AppKit constraints to the controls overlay. SwiftUI sizes that overlay and the video viewport together; video geometry still determines the saved drag position. See [player layout](player-root.md).
