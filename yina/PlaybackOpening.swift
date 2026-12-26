import Foundation

/// Read the nested URL once. Repeated arguments use the last value, as in mpv.
struct MediaLink {
  static let schemes: Set<String> = ["yina", "iina"]
  let url: URL
  let newWindow: Bool
  let fullscreen: Bool
  let pip: Bool
  let pause: Bool?
  let fileOptions: [String: String]

  init?(_ components: URLComponents, allowedOptions: Set<String>) {
    guard let scheme = components.scheme?.lowercased(), Self.schemes.contains(scheme),
          let host = components.host?.lowercased(), host == "open" || host == "weblink",
          let items = components.queryItems else { return nil }
    var query: [String: String] = [:]
    for item in items {
      let value = item.value ?? ""
      guard value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
      query[item.name] = value
    }
    guard let target = query["url"], !target.isEmpty else { return nil }
    if target.hasPrefix("/") {
      url = URL(fileURLWithPath: target)
    } else {
      guard let media = URL(string: target), let scheme = media.scheme?.lowercased(),
            !Self.schemes.contains(scheme), media.isFileURL || media.host?.isEmpty == false else { return nil }
      url = media
    }
    newWindow = query["new_window"] == "1"
    fullscreen = query["full_screen"] == "1" || query["mpv_fullscreen"] == "yes"
    pip = !fullscreen && query["pip"] == "1"
    switch query["mpv_pause"] {
    case "yes", "1": pause = true
    case "no", "0": pause = false
    default: pause = nil
    }
    var options: [String: String] = [:]
    for (key, value) in query where key.hasPrefix("mpv_") {
      let name = String(key.dropFirst(4))
      guard name != "fullscreen", name != "pause", allowedOptions.contains(name) else { continue }
      options[name] = value
    }
    fileOptions = options
  }
}

/// A worker produces one immutable result. Keep the recovered position attached
/// to the selected URL through sorting, cancellation and the main-thread handoff.
struct PlaybackOpening {
  let url: URL
  let container: Bool
  let isRemoteFile: Bool
  let renamedPosition: Double?
  var link: MediaLink?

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
