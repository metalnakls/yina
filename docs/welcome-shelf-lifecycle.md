# Welcome cards after fullscreen entry

The card shelf is a separate native child window above the welcome window. Its visibility previously depended only on `window.isVisible`. During close/Space transitions AppKit can still report the parent visible after `willClose`, and a queued artwork/layout update could order the shelf front again.

The welcome controller now owns an explicit showing/closing state. Close clears it before invoking AppKit. Hiding the shelf sets its alpha to zero, disables mouse events, detaches it from its parent and orders it out. Late updates cannot reattach it; explicitly showing the welcome window permits reattachment. Card geometry, native scrolling and materials stay unchanged.

`python3 other/tests/welcome-shelf-lifecycle-smoke.py` reproduces the closing-window race with real `NSWindow` objects and the production visibility method. It failed before the change and passes afterward, including reopen and empty-shelf transitions. It does not automate a live fullscreen Space transition in the running player.

## Episode resume

On launch and reopen, the shelf uses saved folder identities and the newest matching entries in local playback history. The first card gets its title, target, progress and artwork key together. A dedicated history queue can publish while the availability queue is blocked on a volume. Selecting a card resolves just that entry’s Finder bookmark on the media worker. Full validation handles moved files and newly discovered shows, then saves the shelf. Both passes reject obsolete generations.

Run `python3 other/tests/welcome-episode-resume-smoke.py` for first display, dismissal, selection and renamed media. Run `python3 other/tests/welcome-open-io-smoke.py` for rapid selections while media workers are blocked.

## Recent files

Opening the welcome window restores its snapshot. A single recents scan follows show-folder classification so episode rows already represented by cards stay out of the list. The scan detaches history entries on demand until it has 20 eligible rows. History edits and volume changes trigger a fresh scan. Returning to the app checks file availability. Shared Show publishes a list change when a displayed room changes, including its paused state. Playback position updates stay with the live session.

## Episode previews

The shelf restores previews independently of the history scan. It accepts timeline previews only when they have enough pixels for the 240 × 128 point card at 2× scale. Dedicated 960-pixel frames are retained even for unusually wide source material. A sharp cached frame stays visible while a more current frame is generated; timeline thumbnails that are too small do not replace it. Matching decodes survive history refreshes. The controller discards stale disk and decode results, and clears a reused card when its episode changes. The replacement crossfades over two seconds. Reduce Motion and Disable Animations skip the crossfade.

`python3 other/tests/welcome-artwork-quality-smoke.py` checks synthetic images through the production artwork conversion and pixel dimensions. It does not inspect a live shelf or its edge effect.

The shelf blurs its two edge strips using backdrop views. The central cards and their native text fields render outside those strips at the window’s backing resolution.

A nonselectable header inside the recent list reserves the visible card overlap before the first row. The transparent shadow margin of the shelf window adds no list spacing. With no cards the list omits the header. Scrolling carries the header away and lets rows move behind the covers. The shelf forwards mouse-down events in the exposed gaps to the parent window’s native drag operation. Cards receive their own clicks and the scroll view continues handling wheel events.
