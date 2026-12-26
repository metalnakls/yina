# Movie discovery in Welcome

Design proposal. The current carousel contains shows only. The rules below are starting values for a future implementation.

## What appears

Keep the selected show and all resume cards in place. Fill up to three spare slots with unopened movies. Take one from each eligible folder before taking a second from any folder. Prefer recent additions and keep the order stable while Welcome is open. Never move the card under a pointer or interrupt a swipe to publish a result.

Use the same glass, title wrapping and video proportions as the show cards. Omit the episode capsule, progress stroke, bright tip and glow until there is real playback progress. A thumbnail request must never create a history entry, advance the player or set a checkpoint.

## Where to look

When discovery is enabled, start with the user's Movies directory. Consider another local folder only after three distinct movies there have been watched on at least two different days in the last 60 days. Count each movie once. A manual play qualifies after ten minutes or reaching the end. Opening a file briefly, watching a series or hovering a preview does not qualify a directory.

Use the exact containing directory. Never infer permission for a parent or sibling. Enumerate its immediate files only. Reject hidden entries, aliases, symbolic links, packages, directories, cloud placeholders that need downloading and unavailable volumes. Do not probe network or removable storage automatically. A separate per-folder inclusion can permit a mounted library. Keep the home directory and volume roots out of discovery.

Use the video extensions in `Utility`, exclude known show folders and episode filenames, and skip trailers, extras and short clips. Reject a candidate with an existing history entry or checkpoint, even when there is no current progress. Match by volume and file identity where available to avoid rediscovering a watched or dismissed movie after a rename. If identity or play status is uncertain, skip that candidate.

## What a removal means

| Signal | Effect |
| --- | --- |
| One **remove** | Hide that movie immediately. Do not refill its slot from the same folder in this session. Subtract half a watch from the folder's rank for 30 days. The movie stays hidden. |
| Two distinct removals among the last three suggestions from that folder, with no new qualifying play | Pause the folder for 30 days. Suppress its remaining suggestions and cancel its pending thumbnail requests. |
| A new qualifying play from a paused folder | Lift the automatic pause and clear its removal streak. Keep individual dismissals. |
| An explicit folder exclusion | Hide every suggestion from that folder and its descendants, cancel work and discard discovery previews. Never relearn it until the user explicitly reinstates it. |

Rank eligible directories by distinct qualifying watches in the last 60 days minus their active removal penalties, then by most recent qualifying play. Movies remains a candidate even with no history. Apply pauses and exclusions before ranking. A single disliked film in a heavily used library costs it a little priority. A private folder can be excluded immediately without training the ranking system.

Keep the card context menu to one action, **remove**. Manage source folders, pauses and permanent exclusions separately in Settings. Removing a suggestion never deletes the file, edits playback history or hides unrelated resume cards.

## Local state and timing

Use a detached history snapshot from `HistoryController`. Its entries are deduplicated and a missing mpv checkpoint can also mean playback finished. Track the qualifying playback signal separately, keyed to the retained history identity. Do not infer ten minutes of viewing from duration alone. Delete learned signals when their history is removed. Clearing history discards the inferred sources and suggestion cache. Keep explicit privacy exclusions and dismissals separate so clearing history cannot undo them.

Respect clean start and disabled history recording. In either case skip discovery, including any restored suggestions. Keep all source and ranking data local. Check exclusions before listing a folder, before fetching artwork and again before publication. Keep discovery thumbnails out of the system recent documents list and the timeline cache.

Publish the existing cards first. On a bounded worker, inspect at most the three best eligible directories per refresh. Read metadata before requesting a frame. Decode only the selected candidates, with at most one preview request in flight. Reuse Welcome's generation and cancellation rules. Never block first display, wait for a share or leave a background directory watcher running.

## Cases to check before enabling

Use fixture directories to cover a single bad recommendation, two consecutive dismissals, an explicitly excluded folder with frequent plays, removal during a thumbnail read, a renamed file, a completed movie with no checkpoint, a disabled history profile and a disconnected share. Verify the unopened card draws no progress light and survives an interrupted swipe without changing the current selection.
