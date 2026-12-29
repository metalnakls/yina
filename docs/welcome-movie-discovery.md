# Movie discovery in Welcome

Welcome keeps its show resume cards and fills up to three spare places with unopened movies, within the 20-card limit. A movie uses its filename without the extension, with no episode capsule or progress light. Opening it follows the same playback handoff as a show. Artwork never creates playback history or a checkpoint.

## Sources

Discovery runs only when playback history is enabled and the app is outside clean start. `WelcomeMovieCatalog` considers the user's Movies directory and immediate children with a movie-library word in their name. It also learns exact containing directories from retained playback history. A watched directory never grants access to its parent or siblings.

- A movie must run at least 20 minutes. Three distinct films played to the end or to a position of at least ten minutes over two or more days in the last 60 days qualify a folder.
- Existing versions discarded checkpoints at completion. To bootstrap, older long movie entries without a qualifying checkpoint count at one quarter weight. They can help qualify a folder with at least five distinct films spread over three days. Brief opens after the first discovery scan carry no weight.
- Rank by total weight minus active removal penalties, then by most recent play. For each eligible source, try one movie before taking a second movie from any source. Prefer newer additions within a directory. Keep existing cards in place as other results arrive.
- Under `/Volumes`, require a current visible mount. A network share root can qualify through its own playback history. Local volume roots, the home directory, the Desktop, Documents and Downloads roots are skipped. The app never mounts a share or searches the network.

Discovery reads immediate files only. Hidden files, symbolic links, aliases, packages, ubiquitous items, known show folders, recognizable episodes, GIFs, trailers and extras are excluded. The catalog rejects retained history paths and mpv checkpoints, including filename-only checkpoints. New playback bookmarks also record the file identifier and volume UUID when available, so renaming a file can preserve its watched status without resolving a bookmark on a disconnected volume. Older bookmarks and filesystems without stable identifiers may only match by path.

## Feedback

| Signal | Effect |
| --- | --- |
| **remove** | Hide that movie and hold its source's remaining lineup for this Welcome session. Subtract half a watch from the folder's score for 30 days. |
| Two removals among a folder's last three distinct suggestions | Pause the folder for 30 days. Withdraw its remaining suggestions and cancel their artwork. |
| A qualifying play after a removal | Clear the automatic pause and penalty. Individual dismissals remain. |
| Folder exclusion | The local defaults array `YINAWelcomeMovieExcludedFolders` accepts absolute paths and paths starting with `~/`. It excludes those directories and descendants until removed from the array. There is no Settings interface for this yet. |

Removing a suggestion never deletes the file or changes playback history. Source and dismissal identifiers are local SHA-256 digests. History removal clears corresponding playback signals. Clearing history forgets inferred sources and keeps dismissals and exclusions. Suggested cards and their artwork stay out of Welcome's saved show snapshot and timeline cache.

## Work limits

The existing show pipeline remains independent. Discovery checks retained history for opened files and considers up to 240 recent long movies as source evidence. It inspects the first 128 entries under Movies for library children, then at most three ranked directories and 1,024 entries per directory. Up to 32 candidates per directory are checked for checkpoints and indexed duration. If Spotlight lacks duration, a 128 MiB minimum serves as a heuristic, so unusually large clips may appear and small movies may be missed.

Local and mounted-directory operations run on separate serial utility queues. Results wait for the shelf to settle. Generation checks discard stale work on refresh and close. Movie cards reuse the dedicated frame cache under the movie identity. On a miss one movie at a time seeks to 90 seconds for a preview. Closing Welcome releases the in-memory images. Disk entries share the existing thumbnail budget.

The synthetic fixture in `other/tests/welcome-movie-discovery-smoke.swift` uses a clean temporary profile. It exercises eligibility, exclusions, renames, removals, pause recovery, snapshot isolation, cancellation and the invisible progress tip.
