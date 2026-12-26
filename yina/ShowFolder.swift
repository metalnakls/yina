//
//  ShowFolder.swift
//  yina
//

import Cocoa

struct ShowFolderHistoryItem {
  let url: URL
  let lastPlayedAt: Date
  let position: Double
  let duration: Double
  let thumbnailCacheName: String
}

struct ShowFolder: Equatable {
  static let inactivityInterval: TimeInterval = 60 * 24 * 60 * 60

  let folderURL: URL
  /// Folder name shown on the card.
  let primaryTitle: String
  let resumeURL: URL
  /// The episode filename.
  let secondaryTitle: String
  let lastPlayedAt: Date
  let position: Double
  let duration: Double
  let thumbnailCacheName: String

  var movieIdentity: String? = nil
  var isMovie: Bool { movieIdentity != nil }

  // A normalized path comes from the worker. Standardizing it again while
  // drawing can block the UI on a mounted share.
  var identityPath: String { movieIdentity.map { "movie:" + $0 } ?? folderURL.path }

  var progress: Double {
    guard duration.isFinite, duration > 0, position.isFinite else { return 0 }
    return min(max(position / duration, 0), 1)
  }

  /// The actual file that will resume, independent of its visual position on the card.
  var resumeItemTitle: String {
    Self.fileDisplayName(for: resumeURL)
  }

  /// The folder or show containing the resumable file.
  var containerTitle: String {
    folderURL.lastPathComponent
  }

  var resumeActionLabel: String {
    isMovie ? primaryTitle : "Resume \(resumeItemTitle)"
  }

  var resumeActionHelp: String {
    isMovie ? containerTitle : "Opens \(resumeItemTitle) from \(containerTitle) at your saved position"
  }

  private static func fileDisplayName(for url: URL) -> String {
    url.deletingPathExtension().lastPathComponent
  }

  /// A folder is only a show when its playable files consistently identify
  /// episodes. Folder size or container metadata are not classification signals.
  static func isEpisodeFileURL(_ url: URL) -> Bool {
    episodeCode(in: fileDisplayName(for: url)) != nil
  }

  private static func episodeCode(in name: String) -> Range<String.Index>? {
    let pattern = #"(?i)(?<![a-z0-9])(?:s\d{1,3}(?:[\s._-]*e\d{1,4})+|\d{1,3}x\d{1,4}|ep(?:isode)?[\s._-]*\d{1,4})(?![a-z0-9])"#
    return name.range(of: pattern, options: .regularExpression)
  }

  /// Keep the resume filename intact. Split only the text drawn on the glass.
  var episodeCaption: (number: String, title: String) {
    guard !isMovie else { return ("", "") }
    let name = secondaryTitle
    guard let code = Self.episodeCode(in: name) else { return ("", name) }
    let separators = CharacterSet(charactersIn: " ._–—-:[]()")
    let number = String(name[code]).uppercased()
    var episode = String(name[code.upperBound...]).trimmingCharacters(in: separators)
    if let tags = episode.range(of: #"(?i)(?:^|[. _\-\[])(?:\d{3,4}[pi]|4k|bluray|blu-ray|web[ ._-]?(?:dl|rip)|hdtv|hdr10?|hevc|[xh]\.?26[45]|aac|dts)(?:\b|_)"#, options: .regularExpression) {
      episode = String(episode[..<tags.lowerBound]).trimmingCharacters(in: separators)
    }
    if !episode.contains(" ") { episode = episode.replacingOccurrences(of: ".", with: " ") }
    episode = episode.replacingOccurrences(of: "_", with: " ")
    return (number, episode.caseInsensitiveCompare(primaryTitle) == .orderedSame ? "" : episode)
  }

  static func isEpisodeCollection(_ urls: [URL]) -> Bool {
    var paths = Set<String>()
    let distinctURLs = urls.filter { paths.insert($0.standardizedFileURL.path).inserted }
    return distinctURLs.count >= 2 && distinctURLs.allSatisfy(isEpisodeFileURL)
  }

  static func groupedFolderPaths(from items: [ShowFolderHistoryItem],
                                 volumeRootPaths: Set<String> = mountedVolumeRootPaths()) -> Set<String> {
    let grouped = Dictionary(grouping: items.filter(\.url.isFileURL)) {
      $0.url.deletingLastPathComponent().standardizedFileURL.path
    }
    return Set(grouped.compactMap { path, entries in
      guard !volumeRootPaths.contains(path), !isVolumeRootPath(path),
            isEpisodeCollection(entries.map(\.url)) else { return nil }
      return path
    })
  }

  static func make(from items: [ShowFolderHistoryItem], folderPaths: Set<String>? = nil,
                   now: Date = Date(),
                   inactivityInterval: TimeInterval = inactivityInterval,
                   dismissedAtByFolder: [String: Date] = [:],
                   volumeRootPaths: Set<String> = mountedVolumeRootPaths()) -> [ShowFolder] {
    let grouped = Dictionary(grouping: items.filter(\.url.isFileURL)) {
      $0.url.deletingLastPathComponent().standardizedFileURL.path
    }

    return grouped.values.compactMap { entries in
      guard let latest = entries.max(by: { $0.lastPlayedAt < $1.lastPlayedAt }) else { return nil }
      let folderURL = latest.url.deletingLastPathComponent().standardizedFileURL
      let isShowFolder = folderPaths?.contains(folderURL.path) ?? isEpisodeCollection(entries.map(\.url))
      guard isShowFolder,
            now.timeIntervalSince(latest.lastPlayedAt) <= inactivityInterval else { return nil }
      guard !volumeRootPaths.contains(folderURL.path), !isVolumeRootPath(folderURL.path) else { return nil }
      if let dismissedAt = dismissedAtByFolder[folderURL.path], latest.lastPlayedAt <= dismissedAt {
        return nil
      }
      return episodeCard(folderURL: folderURL, latest: latest)
    }.sorted { lhs, rhs in
      if lhs.lastPlayedAt != rhs.lastPlayedAt { return lhs.lastPlayedAt > rhs.lastPlayedAt }
      return lhs.primaryTitle.localizedStandardCompare(rhs.primaryTitle) == .orderedAscending
    }
  }

  private static func episodeCard(folderURL: URL, latest: ShowFolderHistoryItem) -> ShowFolder {
    // The filename is authoritative, even when container metadata disagrees.
    ShowFolder(folderURL: folderURL,
               primaryTitle: folderURL.lastPathComponent,
               resumeURL: latest.url,
               secondaryTitle: fileDisplayName(for: latest.url),
               lastPlayedAt: latest.lastPlayedAt,
               position: latest.position,
               duration: latest.duration,
               thumbnailCacheName: latest.thumbnailCacheName)
  }

  /// Reuse only the classification of known folders. History is newest first.
  /// Avoid bookmark resolution and path standardization on this first pass.
  static func restoredCards(_ cached: [ShowFolder], history: [ShowFolderHistoryItem],
                            dismissals: [String: Date]) -> [ShowFolder] {
    let folders = Set(cached.map(\.identityPath))
    var seen = Set<String>()
    return history.compactMap { item in
      let folder = item.url.deletingLastPathComponent()
      guard folders.contains(folder.path), seen.insert(folder.path).inserted,
            item.lastPlayedAt > (dismissals[folder.path] ?? .distantPast) else { return nil }
      return episodeCard(folderURL: folder, latest: item)
    }
  }

  static func mountedVolumeRootPaths() -> Set<String> {
    Set(FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                               options: [.skipHiddenVolumes])?
      .map { $0.standardizedFileURL.path } ?? [])
  }

  /// A disconnected share is no longer reported by the workspace as mounted,
  /// but history URLs still identify the mount root unambiguously.
  static func isVolumeRootPath(_ path: String) -> Bool {
    URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
      .deletingLastPathComponent().path == "/Volumes"
  }
}

enum ShowFolderSnapshotStore {
  private static let key = "YINAWelcomeShelfSnapshotV1"
  private static let cardsKey = "YINAWelcomeShelfCardsV1"

  private struct Card: Codable {
    let isFolder: Bool
    let folderURL: String
    let primaryTitle: String
    let resumeURL: String
    let secondaryTitle: String
    let lastPlayedAt: Date
    let position: Double
    let duration: Double
    let thumbnailCacheName: String

    init(_ show: ShowFolder) {
      isFolder = true
      folderURL = show.folderURL.absoluteString
      primaryTitle = show.primaryTitle
      resumeURL = show.resumeURL.absoluteString
      secondaryTitle = show.secondaryTitle
      lastPlayedAt = show.lastPlayedAt
      position = show.position
      duration = show.duration
      thumbnailCacheName = show.thumbnailCacheName
    }

    var show: ShowFolder? {
      // Older snapshots can contain a standalone recent file.
      guard isFolder, let folderURL = URL(string: folderURL),
            let resumeURL = URL(string: resumeURL) else { return nil }
      return ShowFolder(folderURL: folderURL,
                        primaryTitle: primaryTitle,
                        resumeURL: resumeURL,
                        secondaryTitle: secondaryTitle,
                        lastPlayedAt: lastPlayedAt,
                        position: position,
                        duration: duration,
                        thumbnailCacheName: thumbnailCacheName)
    }
  }

  static func load(defaults: UserDefaults = AppEnvironment.defaults) -> Set<String> {
    Set(defaults.stringArray(forKey: key) ?? [])
  }

  static func save(_ folderPaths: Set<String>, defaults: UserDefaults = AppEnvironment.defaults) {
    defaults.set(folderPaths.sorted(), forKey: key)
  }

  static func loadCards(now: Date = Date(), defaults: UserDefaults = AppEnvironment.defaults) -> [ShowFolder] {
    guard let data = defaults.data(forKey: cardsKey),
          let cards = try? PropertyListDecoder().decode([Card].self, from: data) else { return [] }
    return cards.compactMap(\.show).filter {
      now.timeIntervalSince($0.lastPlayedAt) <= ShowFolder.inactivityInterval
    }
  }

  static func save(_ shows: [ShowFolder], defaults: UserDefaults = AppEnvironment.defaults) {
    let shows = shows.filter { !$0.isMovie }
    let cards = shows.map(Card.init)
    if let data = try? PropertyListEncoder().encode(cards) {
      defaults.set(data, forKey: cardsKey)
    }
    save(Set(shows.map(\.identityPath)), defaults: defaults)
  }
}

enum ShowFolderDismissalStore {
  private static let key = "YINADismissedShowFolders"

  static func dismissedAtByFolder(defaults: UserDefaults = AppEnvironment.defaults) -> [String: Date] {
    guard let values = defaults.dictionary(forKey: key) as? [String: TimeInterval] else { return [:] }
    return values.mapValues(Date.init(timeIntervalSince1970:))
  }

  static func dismiss(_ show: ShowFolder, at date: Date = Date(), defaults: UserDefaults = AppEnvironment.defaults) {
    var values = defaults.dictionary(forKey: key) as? [String: TimeInterval] ?? [:]
    values[show.identityPath] = date.timeIntervalSince1970
    defaults.set(values, forKey: key)
  }
}

/// Front face in card points. The long side is bounded by the available
/// orbit and the other dimension follows the episode frame.
struct ShowFolderCardMetrics: Equatable {
  static let standard = Self(aspect: 16.0 / 9)
  let size: CGSize
  let radius: Float
  let inset: CGFloat

  init(aspect: CGFloat) {
    let ratio = min(2.8, max(0.42, aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9))
    let height = min(196, 240 / ratio, sqrt(240 * 135 / ratio))
    let width = (height * ratio * 2).rounded() / 2
    size = CGSize(width: width, height: (height * 2).rounded() / 2)
    radius = min(46, Float(min(size.width, size.height)) * 0.35)
    inset = min(20, max(11, width * 0.103))
  }

  init(image: CGImage) {
    self.init(aspect: CGFloat(image.width) / CGFloat(image.height))
  }

  var dimensions: SIMD4<Float> {
    SIMD4(Float(size.width), Float(size.height), radius, Float(inset))
  }

  var halfSize: SIMD2<Float> { SIMD2(Float(size.width), Float(size.height)) / 2 }

  /// Solve the lower cubic during a sweep, then reuse the final point.
  /// Use the same travel coordinate as edgeTravel in ShowCarousel.metal.
  func progressTip(for show: ShowFolder) -> SIMD4<Float> {
    guard show.duration >= 60, show.position >= 20, show.progress > 0 else { return [-1, 0, 0, 1] }
    return progressTip(at: Float(show.progress))
  }

  func progressTip(at value: Float) -> SIMD4<Float> {
    let r = radius - 1.5
    let flat = halfSize.x - radius
    let t = (value * 2 - 1) * (flat + 2 * r)
    let bottom = Float(size.height) - 1.5
    if abs(t) <= flat { return [halfSize.x + t, bottom, 0, 1] }
    let side: Float = t < 0 ? -1 : 1
    let difference = abs(t) - flat - r
    var low: Float = 0, high = r
    for _ in 0..<16 {
      let x = (low + high) * 0.5, y = x - difference
      if x * x * x + y * y * y < r * r * r { low = x } else { high = x }
    }
    let x = high, y = x - difference
    let norm = hypot(x * x, y * y)
    return [halfSize.x + side * (flat + x), bottom - r + y, side * x * x / norm, y * y / norm]
  }
}

struct ShowFolderCardArtwork {
  let image: CGImage

  static func make(from image: NSImage) -> ShowFolderCardArtwork? {
    var proposedRect = NSRect(origin: .zero, size: image.size)
    guard let source = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else { return nil }
    return ShowFolderCardArtwork(image: source)
  }

  // Timeline previews must cover the card at Retina resolution. Dedicated
  // 960-pixel artwork is already the best frame our decoder requests, even
  // when an unusually wide aspect ratio leaves it shorter than the card.
  var isSuitableCachedArtwork: Bool {
    let size = ShowFolderCardMetrics(image: image).size
    return image.width >= 960 || (image.width >= Int(size.width * 2) && image.height >= Int(size.height * 2))
  }
}
