# PiP transition ownership

`PiPTransitionState` owns desired entry, native phase, session generation, and
source-window restoration policy. `MainWindowController` performs AppKit effects
only after an accepted transition. The public `pipStatus` is a read-only
compatibility projection for existing UI and subtitle observers.

Phases are windowed, waiting for video, entering, active and exiting. A pending
media-open intent can coexist with an exiting session. Completing that session
leaves the intent waiting rather than briefly restoring the source window.

Each native presentation receives a fresh `VideoPIPViewController` tagged with
its generation and current video aspect ratio. Native actions, layout callbacks,
will-close and did-close must come from that controller and an accepted session.
Duplicate completion and callbacks from an older controller are ignored before
reattachment, subtitle cleanup or window restoration. The old delegate is cleared.

Entry waits for playback readiness and a stable fullscreen state. URL/CLI PiP
options record presentation intent after reserving the media open; they no longer
attach PiP to whichever old window happened to be available. The playback owner
consumes pending source-window presentation when PiP owns it. A second user toggle
cancels waiting intent. Failed/canceled loads and explicit stop clear pending
intent; an internal stop for an already queued replacement preserves it.

`MainWindowController` updates the shared `PiPPlaceholderState`, and `PlayerRootView` renders the native SwiftUI symbol and hint. The backdrop is revealed only after the video is attached outside the source
window. Final close clears the backdrop and consumes pendingShow even if AppKit
omits will-close. A restoring close also shows a source window that has never
been shown; non-restoring close and source-window close do not resurrect it.
The native PiP transition animation and fullscreen Space policy remain in use.

Repeated unchanged native layouts no longer request redraws or resubscribe to
window notifications. Host/geometry changes still refresh subtitles and redraw
paused video. Observer cleanup also runs on controller destruction.

System PiP is a remote presentation host: its AppKit window can report occluded
while actually visible. The Metal visibility guard explicitly accepts that host
while the session owns it. Do not replace the real-system-PiP regression fixture
with an ordinary NSWindow reparenting test.

## Native framework boundary

`MainWindowController` owns the PiP lifecycle and playback state. Its system
controller and host callbacks are implemented by `VideoPIPViewController`.
The existing private PIP.framework interface is isolated in the
`yina/PiPBridge` Clang module and imported only by those two owners. The module
declares only selectors used by this feature; it is not a public macOS API and
its availability can change. Apple DTS has stated that sample-buffer display
layer PiP is unsupported on macOS, so this boundary retains the mpv Metal
surface and system PiP host rather than introducing a second decoder.

`FFmpegController.m` uses the typed `FFmpegLogger.h` C bridge to the Swift logger.
This avoids importing the application-wide generated Swift header, which would
otherwise expose unrelated PiP declarations to the decoder.

## Focused checks

- `pip-boundary-smoke.py`: strict Swift module import and offscreen Objective-C
  runtime checks for framework methods, argument encodings and delegate selectors.
- `ffmpeg-logger-bridge-smoke.py`: compile, link and execute the decoder logging
  bridge without the generated Swift interface.
- `pip-transition-state-smoke.swift`: pending intent/cancellation, attachment,
  duplicate and stale callbacks, close during entry, missing will-close,
  no-restore policy, reentry during dismissal and media replacement.
- `pip-layout-smoke.py`: actual native controller initialization, factory session
  identity/delegate cleanup/portrait ratio, host replacement, observer lifecycle,
  unchanged-layout redraw suppression and real system PiP presentation.
- `pip-backdrop-smoke.py`: production helpers with real AppKit windows, nil-host
  handoff, backdrop sequencing, waiting-toggle cancellation, never-shown source
  restoration and non-restoring close.
- `paused-metal-resize-smoke.py`: production Metal rendering with generated media,
  including actual system PiP frame presentation despite occlusion=8192.
- Existing PiP subtitle session/geometry and fullscreen entry-plan fixtures remain
  relevant. Short fixtures do not prove the rare compositor stutter is eliminated;
  automatic transition tracing remains enabled.

## Signed-app check

On December 1, 2026 the signed local build `202612010418` opened a generated
640 × 360 H.264 MKV through `--clean-start --pip`. It released its startup
pause and selected VideoToolbox. The automatic trace recorded 46 positive
drawable presentations after attachment to the system PiP host. The original
source window stayed hidden during the capture. The close transition started
at 3.73 seconds. The external check then observed that same source window
onscreen and verified that the playback clock continued advancing. It closed
only the isolated test process.

The entry fixture is `other/tests/pip-app-startup-smoke.py`. This run also
checked window return outside the entry fixture. The clip had no subtitle track.
Subtitle restoration and placement were exercised separately with the session
and geometry fixtures above.
