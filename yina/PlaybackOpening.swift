import Foundation

/// A worker produces one immutable result. Keep the recovered position attached
/// to the selected URL through sorting, cancellation and the main-thread handoff.
struct PlaybackOpening {
  let url: URL
  let container: Bool
  let isRemoteFile: Bool
  let renamedPosition: Double?

  static func prepare(_ original: [URL], history: [PlaybackHistory],
                      isBluRay: (URL) -> Bool, playable: ([URL]) -> [URL]) -> PlaybackOpening? {
    precondition(!Thread.isMainThread)
    var moved: [URL: PlaybackHistory] = [:]
    let entries = Dictionary(history.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
    let urls = Utility.resolveURLs(original.map { url in
      guard let entry = entries[url] else { return url }
      let resolved = entry.resolvedURL()
      if resolved.isFileURL, entry.originalURL.standardizedFileURL != resolved.standardizedFileURL {
        moved[resolved] = entry
      }
      return resolved
    })
    let container = urls.count == 1 && (Utility.playlistFileExt.contains(urls[0].pathExtension.lowercased()) ||
      (urls[0].hasDirectoryPath && isBluRay(urls[0])))
    guard let first = (container ? urls : playable(urls)).first else { return nil }
    let remote = first.isFileURL && (try? first.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
    let recovered = moved[first].flatMap { entry in
      entry.mpvProgress?.second ?? PlaybackResume.lastPosition(for: entry.originalURL)
    }
    return PlaybackOpening(url: first, container: container, isRemoteFile: remote, renamedPosition: recovered)
  }
}
