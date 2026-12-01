# Welcome cards after fullscreen entry

The card shelf is a separate native child window above the welcome window. Its visibility previously depended only on `window.isVisible`. During close/Space transitions AppKit can still report the parent visible after `willClose`, and a queued artwork/layout update could order the shelf front again.

The welcome controller now owns an explicit showing/closing state. Close clears it before invoking AppKit. Hiding the shelf sets its alpha to zero, disables mouse events, detaches it from its parent and orders it out. Late updates cannot reattach it; explicitly showing the welcome window permits reattachment. Card geometry, native scrolling and materials stay unchanged.

`python3 other/tests/welcome-shelf-lifecycle-smoke.py` reproduces the closing-window race with real `NSWindow` objects and the production visibility method. It failed before the change and passes afterward, including reopen and empty-shelf transitions. It does not automate a live fullscreen Space transition in the running player.

## Episode resume

The shelf can show its saved snapshot while history refreshes in the background. Mouse and keyboard resume requests wait for that refresh, then resolve the chosen card against current history. The player still reads the episode’s saved timestamp from mpv. `python3 other/tests/welcome-episode-resume-smoke.py` checks the stale-card click.

## Recent files

Opening the welcome window restores its snapshot. A single recents scan follows show-folder classification so episode rows already represented by cards stay out of the list. History edits and volume changes trigger a fresh scan. Returning to the app checks file availability. Shared Show publishes a list change when a displayed room changes, including its paused state. Playback position updates stay with the live session.

## Episode previews

The shelf restores previews independently of the history scan. It can show the latest cached frame for an episode while it generates a sharper or more current frame. The previous image stays visible until its replacement arrives, then the artwork crossfades over two seconds. Reduce Motion and Disable Animations skip the crossfade.
