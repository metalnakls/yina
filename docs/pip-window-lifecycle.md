# Picture in Picture window lifecycle

Entering PiP from full screen keeps YINA's original full screen window in its native Space. The video view moves into the system PiP window and returns to that same full screen host when PiP closes. YINA no longer exits and recreates a full screen Space for this transition. Its original host controls hide immediately while PiP owns the transport controls.

Switching away from the fullscreen Space opens PiP while a video is playing and keeps playback running. Switching back during playback closes that PiP session and restores the video to the fullscreen window. PiP opened manually keeps its regular behavior.

When the fullscreen window’s Space is already active, an automatic return passes that window to the native PiP controller without separately activating YINA. The native controller determines the animation timing.

For a windowed host, the existing PiP preference still chooses whether to keep the window visible, hide it, or minimize it. An already minimized window stays minimized. The pause-on-PiP preference remains independent of that window action. Closing PiP activates the app only when restoring a hidden, minimized, or full screen host; a visible windowed host is left in place.

The system PiP controller retains ownership of its own window placement and chrome timing. YINA uses the original host as the native replacement window and does not move either window between Spaces. The entry policy is covered by a standalone test. Actual cross-Space return animation and system control auto-hide timing remain unverified in a signed app runtime.

The dedicated `YINAPiPBridge` module declares `PIPViewController.init` as a designated initializer. The system implementation bypasses `NSViewController.init(nibName:bundle:)`; without this declaration, Swift inherits the Objective-C path without initializing `VideoPIPViewController`'s stored properties. Its window-observer array then has null storage and crashes on the first host layout. `python3 other/tests/pip-layout-smoke.py` exercises the production default initializer and layout against the system PiP framework, including observer replacement, cleanup and reentry.

Paused PiP return keeps the last Metal drawable fitted while the view changes size. A frame-change notification can request rendering before Core Animation updates `drawableSize`, so the Metal layer requests a new frame after each drawable-size change as well. This prevents the paused PiP-sized drawable from filling and cropping the returned window until Play is pressed. `python3 other/tests/paused-metal-resize-smoke.py` uses the production layer and libmpv with generated media to reproduce that ordering and check presented dimensions, letterbox pixels, backing-scale changes and continued pause. It requires local GPU access.

## Temporary automatic entry trace

The full-screen entry-flash investigation records four seconds on every PiP entry,
without enabling Advanced logging or screen recording. Captures are JSON Lines at
`~/Library/Logs/tsmc.yina/PiPTransitions/pip-*.jsonl`; the latest 40 are retained.
Each capture includes a wall-clock start and monotonic event offsets, window/Space
and occlusion notifications, 60 Hz main-thread window/layer/HDR snapshots, placeholder visibility, explicit
backdrop reveal boundaries, requested color-rendering options, and Metal acquire,
presentation, and render timing. A delayed tick exposes a main-thread stall.
The trace does not record screen pixels, video frames, media paths, or subtitles.
It establishes transition timing/state, not proof of visible compositor output.

Records are capped at 4,096 per entry and written in batches on a utility queue.
The timer, observers, and render hooks are detached after four seconds. Reentry
ends the preceding capture before starting another. Normal playback has no trace
sampling or file writes. `python3 other/tests/pip-trace-smoke.py` verifies automatic
shutdown, concurrent callbacks, JSON persistence, visibility data, and retention.
This diagnostic should be removed once the flash is identified and fixed.

The November 8 entry-stutter capture continued rendering with stable HDR state.
Its backdrop became visible about 16 ms after entry, before the video host changed
at roughly 137 ms. Full-window backdrop compositing during the handoff is a
candidate, not a confirmed root cause. The serial render queue is another
candidate: previous logging measured completed renders, not time waiting in it.
The expanded trace records enqueue-to-dequeue delay, render lock/update time,
mpv next-frame flags/target time, render begin/end, and display-link timestamps.
A single outstanding asynchronous mpv query samples pause/cache/position/drop
state every quarter-second; it never blocks the UI or accumulates polling work.
Subtitle-session and Live Text entry boundaries distinguish preparation cost
from the system presentation call. No transition behavior is changed by this
instrumentation, and no visual-stutter fix is claimed.

## Backdrop handoff change

The source-window PiP placeholder now uses a plain black SwiftUI surface. It previously
used a behind-window visual-effect view covered by an opaque black child, so its
blur was invisible but still participated in the window's composition. Entry no
longer reveals that placeholder on the next main-loop turn. A video-view window
move schedules a guarded reveal only once the video has a nonnil host distinct
from the source window. Closing/returning and rapid reentry callbacks recheck the
current PiP state and host before acting. The native PiP animation is retained.

`python3 other/tests/pip-backdrop-smoke.py` exercises the production reveal guard
with real AppKit reparenting, including a nil intermediate host, closing and
reentry. Existing PiP layout/presentation and entry-policy checks also pass.
This removes a plausible compositor pressure point identified in the traces;
the infrequent user-visible stutter has not been independently reproduced, so
normal-use confirmation is still needed. The expanded trace remains enabled.
