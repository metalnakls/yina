//
//  WelcomeMovieDiscovery.swift
//  yina
//

import CryptoKit
import Foundation

private extension String {
  var movieKey: String {
    Data(SHA256.hash(data: Data(utf8))).base64EncodedString()
  }
}

/// Only the retained playback history can qualify a directory. A checkpoint
/// may disappear at EOF, so remember that observation separately from position.
private enum MovieWatches {
  private static let key = "YINAWelcomeMovieWatchesV1"
  private static let startKey = "YINAWelcomeMovieDiscoveryStart"
  private static let queue = DispatchQueue(label: "YINAWelcomeMovieWatches", qos: .utility)

  static var enabled: Bool {
    !AppEnvironment.isCleanStart && Preference.bool(for: .recordPlaybackHistory)
  }

  static func record(_ url: URL, at date: Date) {
    queue.async {
      guard enabled, WelcomeMovieCatalog.isMovie(url) else { return }
      var records = AppEnvironment.defaults.dictionary(forKey: key) as? [String: Date] ?? [:]
      let id = url.path.movieKey
      records = records.filter { date.timeIntervalSince($0.value) <= ShowFolder.inactivityInterval }
      records[id] = date
      AppEnvironment.defaults.set(records, forKey: key)
    }
  }

  static func forget(_ urls: [URL]?) {
    guard !AppEnvironment.isCleanStart else { return }
    queue.async {
      guard let urls else { AppEnvironment.defaults.removeObject(forKey: key); return }
      var records = AppEnvironment.defaults.dictionary(forKey: key) as? [String: Date] ?? [:]
      for url in urls { records.removeValue(forKey: url.path.movieKey) }
      AppEnvironment.defaults.set(records, forKey: key)
    }
  }

  static func snapshot() -> [String: Date] {
    queue.sync { AppEnvironment.defaults.dictionary(forKey: key) as? [String: Date] ?? [:] }
  }

  static func legacyCutoff(now: Date) -> Date {
    guard enabled else { return .distantPast }
    if let date = AppEnvironment.defaults.object(forKey: startKey) as? Date { return date }
    AppEnvironment.defaults.set(now, forKey: startKey)
    return now
  }
}

/// Dismissing one film is permanent for that film. The effect on its source
/// expires, and never overrides an explicit exclusion.
struct MovieFeedback: Codable, Equatable {
  static let key = "YINAWelcomeMovieFeedbackV1"
  static let exclusionKey = "YINAWelcomeMovieExcludedFolders"
  static let interval: TimeInterval = 30 * 86400
  private var dismissed = Set<String>()
  private var recent: [String: [String]] = [:]
  private var declines: [String: [Date]] = [:]
  private var pausedAt: [String: Date] = [:]

  static func load() -> Self {
    guard let data = AppEnvironment.defaults.data(forKey: key),
          let stored = try? PropertyListDecoder().decode(Self.self, from: data) else { return Self() }
    return stored
  }

  func save() {
    if let data = try? PropertyListEncoder().encode(self) {
      AppEnvironment.defaults.set(data, forKey: Self.key)
    }
  }

  static var exclusions: [String] {
    (AppEnvironment.defaults.stringArray(forKey: exclusionKey) ?? []).compactMap { path in
      guard path.hasPrefix("/") || path.hasPrefix("~/") else { return nil }
      return (path as NSString).expandingTildeInPath.precomposedStringWithCanonicalMapping
    }
  }

  static func excludes(_ folder: URL, paths: [String]) -> Bool {
    let path = folder.path.precomposedStringWithCanonicalMapping + "/"
    return paths.contains { root in
      path.lowercased().hasPrefix((root.hasSuffix("/") ? root : root + "/").lowercased())
    }
  }

  func hidden(id: String, url: URL) -> Bool {
    dismissed.contains(id) || dismissed.contains(url.path.movieKey)
  }

  mutating func offered(_ id: String, in folder: URL) -> Bool {
    let key = folder.path.movieKey
    var ids = recent[key] ?? []
    guard !ids.contains(id) else { return false }
    ids.append(id)
    recent[key] = Array(ids.suffix(3))
    return true
  }

  mutating func remove(_ movie: ShowFolder, now: Date) {
    guard let id = movie.movieIdentity, dismissed.insert(id).inserted else { return }
    let key = movie.folderURL.path.movieKey
    dismissed.insert(movie.resumeURL.path.movieKey)
    declines[key] = (declines[key] ?? []).filter { now.timeIntervalSince($0) < Self.interval } + [now]
    if (recent[key] ?? []).filter({ dismissed.contains($0) }).count >= 2 {
      pausedAt[key] = now
    }
  }

  mutating func resetAfterViewing(_ date: Date, folder: URL) {
    let key = folder.path.movieKey
    if let last = declines[key]?.last, date > last {
      recent.removeValue(forKey: key)
      declines.removeValue(forKey: key)
      pausedAt.removeValue(forKey: key)
    }
  }

  func paused(_ folder: URL, now: Date) -> Bool {
    guard let date = pausedAt[folder.path.movieKey] else { return false }
    return now.timeIntervalSince(date) < Self.interval
  }

  func penalty(_ folder: URL, now: Date) -> Double {
    let active = declines[folder.path.movieKey]?.filter { now.timeIntervalSince($0) < Self.interval } ?? []
    return 0.5 * Double(active.count)
  }
}

enum WelcomeMovieCatalog {
  struct Watch {
    let url: URL
    let date: Date
    let qualified: Bool
  }

  struct Source {
    let folder: URL
    let score: Double
    let lastWatch: Date
  }

  struct History {
    var opened = Set<String>()
    var openedIDs = Set<String>()
    var watches = [Watch]()
  }

  private static func identity(_ values: URLResourceValues, url: URL) -> String {
    guard let file = values.fileIdentifier, file != 0 else { return url.path.movieKey }
    let volume = values.volumeUUIDString ?? url.deletingLastPathComponent().path
    return "\(volume):\(file)".movieKey
  }

  static func isMovie(_ url: URL) -> Bool {
    guard url.isFileURL, url.pathExtension.lowercased() != "gif",
          Utility.playableFileExt.contains(url.pathExtension.lowercased()),
          !ShowFolder.isEpisodeFileURL(url) else { return false }
    let name = url.deletingPathExtension().lastPathComponent
    return name.range(of: #"(?i)(?:^|[\s_.\-\[\(])(?:trailers?|teaser|sample|extras?|featurette|bonus|behind[\s_.-]+the[\s_.-]+scenes)(?:$|[\s_.\-\]\)])"#,
                      options: .regularExpression) == nil
  }

  /// A named immediate child of Movies can be a library before it has any
  /// history. Do not infer that siblings of a learned folder are libraries.
  static func isMovieLibrary(_ folder: URL) -> Bool {
    let words = folder.lastPathComponent.lowercased().split { !$0.isLetter }
    let names: Set<Substring> = ["movies", "films", "cinema", "кино", "фильмы"]
    return words.contains { names.contains($0) }
  }

  static func history(now: Date, cancelled: () -> Bool) -> History {
    let records = MovieWatches.snapshot()
    let legacyCutoff = MovieWatches.legacyCutoff(now: now)
    let cutoff = now.addingTimeInterval(-ShowFolder.inactivityInterval)
    let history = HistoryController.shared.$history.withLock { $0.map { $0.detachedCopy() } }
    var result = History()
    for entry in history where entry.url.isFileURL {
      if cancelled() { break }
      result.opened.insert(entry.url.path)
      result.opened.insert(entry.originalURL.path)
      if let metadata = entry.bookmarkedIdentity {
        result.openedIDs.insert(identity(metadata, url: entry.url))
      }
      guard entry.addedDate >= cutoff, entry.duration.second >= 1200,
            result.watches.count < 240, isMovie(entry.url) else { continue }
      let signal = records[entry.url.path.movieKey] ?? records[entry.originalURL.path.movieKey]
      let qualified = signal.map { $0 >= entry.addedDate } == true || (entry.mpvProgress?.second ?? 0) >= 600
      guard qualified || entry.addedDate < legacyCutoff else { continue }
      result.watches.append(Watch(url: entry.url, date: entry.addedDate, qualified: qualified))
    }
    return result
  }

  static func sources(history: History, libraries: [URL], excluding: Set<String>,
                      privatePaths: [String], now: Date, feedback: inout MovieFeedback) -> [Source] {
    let groups = Dictionary(grouping: history.watches) { $0.url.deletingLastPathComponent() }
    let defaults = Set(libraries)
    return defaults.union(groups.keys).compactMap { folder -> Source? in
      guard !excluding.contains(folder.path), !MovieFeedback.excludes(folder, paths: privatePaths),
            !folder.pathComponents.contains(where: { $0.hasPrefix(".") }) else { return nil }
      var seen = Set<String>()
      let watched = (groups[folder] ?? []).filter { seen.insert($0.url.path).inserted }
      let confirmed = watched.filter(\.qualified)
      func days(_ entries: [Watch]) -> Int {
        Set(entries.map { Calendar.current.startOfDay(for: $0.date) }).count
      }
      // Older versions delete completed checkpoints without a completion
      // signal. Require more independent viewing days to bootstrap from them.
      guard defaults.contains(folder) || (confirmed.count >= 3 && days(confirmed) >= 2) ||
              (watched.count >= 5 && days(watched) >= 3) else { return nil }
      if let latest = confirmed.map(\.date).max() { feedback.resetAfterViewing(latest, folder: folder) }
      guard !feedback.paused(folder, now: now) else { return nil }
      let score = Double(confirmed.count) + 0.25 * Double(watched.count - confirmed.count)
        - feedback.penalty(folder, now: now)
      return Source(folder: folder, score: score, lastWatch: watched.map(\.date).max() ?? .distantPast)
    }.sorted { a, b in
      if a.score != b.score { return a.score > b.score }
      if a.lastWatch != b.lastWatch { return a.lastWatch > b.lastWatch }
      return a.folder.path < b.folder.path
    }
  }

  static func children(of folder: URL, limit: Int, keys: [URLResourceKey],
                       cancelled: () -> Bool, visit: (URL) -> Void) {
    let options: FileManager.DirectoryEnumerationOptions = [
      .skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants
    ]
    guard !cancelled(), let entries = FileManager.default.enumerator(
      at: folder, includingPropertiesForKeys: keys, options: options) else { return }
    for _ in 0..<limit {
      guard !cancelled(), let url = entries.nextObject() as? URL else { break }
      visit(url)
    }
  }

  static func canReadFolder(_ folder: URL) -> Bool {
    let path = folder.path
    let fm = FileManager.default
    guard path != "/", path != "/Volumes", path != fm.homeDirectoryForCurrentUser.path,
          !MovieFeedback.excludes(folder, paths: MovieFeedback.exclusions) else { return false }
    for location in [FileManager.SearchPathDirectory.desktopDirectory, .downloadsDirectory, .documentDirectory] {
      if fm.urls(for: location, in: .userDomainMask).first?.path == path { return false }
    }
    if path.hasPrefix("/Volumes/") {
      guard let root = folder.pathComponents.dropFirst(2).first,
            fm.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes])?
              .contains(where: { $0.path == "/Volumes/" + root }) == true else { return false }
    }
    guard let values = try? folder.resourceValues(forKeys: [
      .isDirectoryKey, .isAliasFileKey, .isSymbolicLinkKey, .isPackageKey,
      .isUbiquitousItemKey, .isVolumeKey, .volumeIsLocalKey, .isHiddenKey
    ]), values.isDirectory == true, values.isSymbolicLink != true, values.isAliasFile != true,
       values.isPackage != true, values.isUbiquitousItem != true, values.isHidden != true,
       values.isVolume != true || values.volumeIsLocal == false else { return false }
    return folder.resolvingSymlinksInPath().path == folder.standardizedFileURL.path
  }

  static func libraries(cancelled: () -> Bool) -> [URL] {
    guard let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first,
          canReadFolder(movies) else { return [] }
    var result = [movies]
    children(of: movies, limit: 128, keys: [.isDirectoryKey], cancelled: cancelled) { url in
      if result.count < 4, isMovieLibrary(url), canReadFolder(url) { result.append(url) }
    }
    return result
  }

  static func movies(in folder: URL, history: History, feedback: MovieFeedback,
                     cancelled: () -> Bool) -> [ShowFolder] {
    guard !cancelled(), canReadFolder(folder) else { return [] }
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isAliasFileKey, .isSymbolicLinkKey,
      .isUbiquitousItemKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey,
      .addedToDirectoryDateKey, .fileIdentifierKey, .volumeUUIDStringKey]
    var candidates = [(card: ShowFolder, bytes: Int)]()
    children(of: folder, limit: 1024, keys: Array(keys), cancelled: cancelled) { entry in
      // Directory enumeration can rewrite a source prefix, for example
      // /var to /private/var. Keep the URL used to rank the source and
      // read the prefetched metadata from the enumerator's original entry.
      let url = folder.appendingPathComponent(entry.lastPathComponent, isDirectory: false)
      guard !history.opened.contains(url.path), !history.opened.contains(entry.path), isMovie(url),
            let v = try? entry.resourceValues(forKeys: keys),
            v.isRegularFile == true, v.isAliasFile != true, v.isSymbolicLink != true,
            v.isUbiquitousItem != true, v.isPackage != true, let bytes = v.fileSize, bytes > 0 else { return }
      let id = identity(v, url: url)
      guard !history.openedIDs.contains(id), !feedback.hidden(id: id, url: url) else { return }
      let date = v.addedToDirectoryDate ?? v.contentModificationDate ?? .distantPast
      let card = ShowFolder(folderURL: folder, primaryTitle: url.deletingPathExtension().lastPathComponent,
                            resumeURL: url, secondaryTitle: "", lastPlayedAt: date, position: 0, duration: 0,
                            thumbnailCacheName: id, movieIdentity: id)
      candidates.append((card, bytes))
    }
    var seen = Set<String>()
    let sorted = candidates.sorted {
      if $0.card.lastPlayedAt != $1.card.lastPlayedAt { return $0.card.lastPlayedAt > $1.card.lastPlayedAt }
      return $0.card.resumeURL.path < $1.card.resumeURL.path
    }
    var result = [ShowFolder]()
    for (movie, bytes) in sorted.prefix(32) {
      if cancelled() || result.count == 3 { break }
      guard seen.insert(movie.identityPath).inserted else { continue }
      let saved = [false, true].contains { ignorePath in
        let key = Utility.mpvWatchLaterMd5(movie.resumeURL, ignorePath)
        return FileManager.default.fileExists(atPath: Utility.watchLaterURL.appendingPathComponent(key).path)
      }
      guard !saved else { continue }
      // Restrict Spotlight queries to the shortlist. On an unindexed share,
      // use file size rather than opening every video with a decoder.
      if let duration = NSMetadataItem(url: movie.resumeURL)?.value(forAttribute: NSMetadataItemDurationSecondsKey) as? NSNumber {
        guard duration.doubleValue >= 1200 else { continue }
      } else if bytes < 128 * 1024 * 1024 { continue }
      result.append(movie)
    }
    return result
  }
}

/// Keep one local and one mounted-volume operation in flight. A slow SMB
/// directory must not delay local cards, resume actions or window teardown.
@MainActor
final class WelcomeMovieDiscovery {
  private static func worker(_ name: String) -> OperationQueue {
    let queue = OperationQueue()
    queue.name = name
    queue.qualityOfService = .utility
    queue.maxConcurrentOperationCount = 1
    return queue
  }

  private let local = worker("YINAWelcomeMovieFiles")
  private let volumes = worker("YINAWelcomeMovieVolumes")
  private var generation = 0
  private var feedback = MovieFeedback.load()
  private var held: [String: Set<String>] = [:]
  private var ranked = [WelcomeMovieCatalog.Source]()
  private var found = [String: [ShowFolder]]()
  private(set) var suggestions = [ShowFolder]()

  nonisolated static func recordPlayback(url: URL, position: Double?, duration: Double?, completed: Bool) {
    guard MovieWatches.enabled, url.isFileURL, (duration ?? 0) >= 1200,
          completed || (position ?? 0) >= 600 else { return }
    MovieWatches.record(url, at: Date())
  }

  nonisolated static func forgetPlayback(_ urls: [URL]? = nil) {
    MovieWatches.forget(urls)
  }

  func cancel() {
    generation &+= 1
    local.cancelAllOperations()
    volumes.cancelAllOperations()
    found.removeAll()
    ranked.removeAll()
  }

  func reset() {
    cancel()
    suggestions.removeAll()
    held.removeAll()
  }

  func permits(_ movie: ShowFolder) -> Bool {
    guard let id = movie.movieIdentity, MovieWatches.enabled else { return false }
    let source = movie.folderURL
    return !MovieFeedback.excludes(source, paths: MovieFeedback.exclusions)
      && !feedback.paused(source, now: Date())
      && !feedback.hidden(id: id, url: movie.resumeURL)
      && (held[source.path]?.contains(id) ?? true)
  }

  func didDisplay(_ cards: [ShowFolder]) {
    var changed = false
    for card in cards {
      if let id = card.movieIdentity, feedback.offered(id, in: card.folderURL) { changed = true }
    }
    if changed { feedback.save() }
  }

  func remove(_ movie: ShowFolder, visible: [ShowFolder]) {
    guard movie.isMovie else { return }
    cancel()
    feedback.remove(movie, now: Date())
    feedback.save()
    let folder = movie.folderURL
    held[folder.path] = Set(visible.filter { $0.folderURL == folder }.compactMap(\.movieIdentity))
    suggestions = visible.filter { permits($0) }
  }

  func refresh(excluding folders: Set<String>, publish: @escaping @MainActor () -> Void) {
    cancel()
    guard MovieWatches.enabled else {
      suggestions = []
      publish()
      return
    }
    let revision = generation
    let snapshot = feedback
    let operation = BlockOperation()
    operation.addExecutionBlock { [weak operation, weak self] in
      let cancelled = { operation?.isCancelled != false }
      guard !cancelled() else { return }
      let now = Date()
      let history = WelcomeMovieCatalog.history(now: now, cancelled: cancelled)
      guard !cancelled() else { return }
      let libraries = WelcomeMovieCatalog.libraries(cancelled: cancelled)
      var resolved = snapshot
      let sources = WelcomeMovieCatalog.sources(history: history, libraries: libraries, excluding: folders,
        privatePaths: MovieFeedback.exclusions, now: now, feedback: &resolved)
      let top = Array(sources.prefix(3))
      guard !cancelled() else { return }
      DispatchQueue.main.async { [weak self, resolved] in
        guard let self, self.generation == revision, MovieWatches.enabled else { return }
        if self.feedback != resolved {
          self.feedback = resolved
          resolved.save()
        }
        self.ranked = top
        self.suggestions = self.suggestions.filter { movie in
          top.contains { $0.folder == movie.folderURL } &&
            !history.opened.contains(movie.resumeURL.path) && !history.openedIDs.contains(movie.movieIdentity ?? "") && self.permits(movie)
        }
        publish()
        for source in top {
          self.scan(source.folder, history: history, generation: revision, publish: publish)
        }
      }
    }
    local.addOperation(operation)
  }

  private func scan(_ folder: URL, history: WelcomeMovieCatalog.History, generation revision: Int,
                    publish: @escaping @MainActor () -> Void) {
    let snapshot = feedback
    let operation = BlockOperation()
    operation.addExecutionBlock { [weak operation, weak self] in
      let movies = WelcomeMovieCatalog.movies(in: folder, history: history, feedback: snapshot) {
        operation?.isCancelled != false || !MovieWatches.enabled
      }
      guard operation?.isCancelled == false else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.generation == revision, MovieWatches.enabled else { return }
        self.found[folder.path] = movies.filter { self.permits($0) }
        self.merge()
        publish()
      }
    }
    (folder.path.hasPrefix("/Volumes/") ? volumes : local).addOperation(operation)
  }

  private func merge() {
    // Reserve space for slower sources. A second movie from a fast directory
    // never displaces another source's first pick. Keep surviving cards in place.
    let groups = ranked.compactMap { found[$0.folder.path] }
    let limit = 3 - (ranked.count - groups.count)
    var cards = [ShowFolder]()
    var seen = Set<String>()
    for i in 0..<3 {
      for movies in groups where movies.indices.contains(i) {
        let movie = movies[i]
        if cards.count < limit, seen.insert(movie.identityPath).inserted { cards.append(movie) }
      }
    }
    let previous = suggestions
    suggestions = previous.compactMap { old in
      if found[old.folderURL.path] == nil { return old }
      return cards.first { $0.identityPath == old.identityPath }
    }
    for movie in cards where suggestions.count < 3 && !suggestions.contains(where: { $0.identityPath == movie.identityPath }) {
      suggestions.append(movie)
    }
  }
}
