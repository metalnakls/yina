# Playback transport

PlayerCore reduces transport inputs on the main queue. PlaybackTransport owns the
media phase, requested and observed pause, temporary scrub holds, seek status,
and EOF. PlayerCore publishes the result to PlaybackInfo and the player's
observable PlaybackControls. The transport keeps loading until libmpv has loaded metadata
and the video output has usable geometry, or the file has no selected video.

App transport requests share one reply-driven lane. The latest absolute slider
position replaces only an adjacent pending slider position, including a bounded
Shared Show position. A request already sent to mpv keeps its reply. Relative
seeks, frame steps, EOF replay and playlist commands preserve their order.
The last drag target still precedes resume. A manual open or playlist
step waits for the pause write before asking libmpv to change entries. A failed
step restores the prior play intent. A seek queued for the old entry is dropped
when the next entry starts. An EOF replay waits for its rewind command before
unpausing, and the seek indicator follows the engine restart event. Natural
playlist advance stays gapless by default. With pause-on-open enabled, the
libmpv load hook holds the new file until the pause write completes. Explicit
play or pause during loading determines what happens when the output is ready.

The event reader identifies each file start with a serial and the libmpv playlist
entry ID. Transport requests also carry a media generation, so a late reply
cannot settle a replacement. A scrub hold can be released without overriding an
explicit pause. The remote-recovery hook restores file-local start and track
options before continuing, and a successful reconnect leaves the recovered
position paused.

The player window opens while media preparation runs. With fullscreen-on-open enabled the transition starts before mpv loads metadata or seeks. Short clips follow the same presentation preference and retain automatic looping. A direct PiP launch waits for a playable surface.

Folder enumeration, subtitle matching and the initial Now Playing metadata update begin once the output is ready and the transport has submitted the playback command. A file switch invalidates the previous folder scan immediately.

Command-modified scrolling and one-finger trackpad movement cannot seek or hold playback. The player still honors scroll mappings for volume and speed. Timeline dragging owns the slider hold. Verify with `python3 other/tests/command-scroll-smoke.py` and `python3 other/tests/osc-swiftui-actions-smoke.py`.

## Playback button

The floating and docked controls read `PlaybackControls.button`.
Its action follows the transport's effective pause intent. A pending seek shows
the native circular progress indicator in the same slot. Play and Pause have
static glyphs. Reduce Motion or Disable Animations uses a static activity symbol.
The floating OSC owns the glass behind its plain playback button. Pressing the button still calls
`PlayerCore.togglePause(source: "play-button")`. On restart it shows the action
for the *current* intent, including a pause or resume requested during the seek.
The seeking-indicator preference changes presentation immediately. The OSC
stays visible until the transport finishes seeking with either preference value.

`python3 other/tests/osc-button-color-smoke.py` exercises the SwiftUI action,
compares rendered glyphs in light and dark at SDR and HDR headroom, and checks
their location against the button's bounds. Its AppKit bitmap check attaches
the host to an unshown window so SwiftUI gets the display's backing scale.
The fixture also switches the same mounted button through a seek and samples
Play and Pause afterward to detect leftover motion. The main window keeps the OSC visible during seeks and playback waits. The button also shows buffering during remote opening, reconnection and stalled resume. Its cache indicator honors the buffering preference. Run
`python3 other/tests/buffer-indicator-state-smoke.py` for those transitions.

The standalone transport fixture exercises reordered replies, startup readiness,
playlist rejection, natural advance, EOF replay, and stale seek cancellation.
The remote-recovery fixture uses the bundled libmpv with generated media and a
faulting stream. It checks exact reconnect position, playlist retention, and the
pause-on-open barrier before the natural load hook continues. These fixtures
cover engine and state behavior. Native window presentation and PiP animation
require an app runtime check.
