// xcrun swiftc -parse-as-library yina/{AppEnvironment,PlaybackHistory,ShowFolder,WelcomeMovieDiscovery}.swift other/tests/welcome-movie-discovery-smoke.swift -o "$TMPDIR/yina-discovery"
// "$TMPDIR/yina-discovery" --clean-start
import Cocoa

struct VideoTime {
  let second: Double
  init(_ seconds: Double) { second = seconds }
  var stringRepresentation: String { String(second) }
}

enum Utility {
  static let playableFileExt = ["mkv", "mp4"]
  static var watchLaterURL: URL { AppEnvironment.temporaryRoot!.appendingPathComponent("checkpoints") }
  static func mpvWatchLaterMd5(_ url: URL, _ ignore: Bool) -> String { url.lastPathComponent }
  static func playbackProgressFromWatchLater(_ key: String) -> VideoTime? { nil }
}

enum ThumbnailCache {
  static func uniquelyRenamedVideo(forName: String, originalURL: URL) -> URL? { nil }
}

enum Preference {
  enum Key { case recordPlaybackHistory }
  static func bool(for key: Key) -> Bool { true }
}

@propertyWrapper struct FixtureHistory {
  var wrappedValue = [PlaybackHistory]()
  var projectedValue: Self { self }
  func withLock<T>(_ body: ([PlaybackHistory]) -> T) -> T { body(wrappedValue) }
}

final class HistoryController {
  static let shared = HistoryController()
  @FixtureHistory var history
}

@main enum MovieDiscoveryTest {
  @MainActor static func main() throws {
    precondition(AppEnvironment.isCleanStart)
    defer { AppEnvironment.finishCleanStart() }
    let folder = AppEnvironment.temporaryRoot!.appendingPathComponent("Test Movies", isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let now = Date()
    typealias Catalog = WelcomeMovieCatalog
    var feedback = MovieFeedback()
    var history = Catalog.History()
    func sources(_ exclusions: [String] = []) -> [Catalog.Source] {
      Catalog.sources(history: history, libraries: [], excluding: [], privatePaths: exclusions,
                      now: now, feedback: &feedback)
    }
    precondition(Catalog.isMovieLibrary(folder))
    precondition(!Catalog.isMovie(folder.appendingPathComponent("Show S01E02.mkv")))
    precondition(!Catalog.isMovie(folder.appendingPathComponent("Movie - trailer.mp4")))
    for i in 1...3 {
      history.watches.append(.init(url: folder.appendingPathComponent("Movie-\(i).mkv"),
                                   date: now.addingTimeInterval(-86400 * Double(i)), qualified: true))
      if i < 3 { precondition(sources().isEmpty) }
    }
    precondition(sources().first?.score == 3)
    precondition(sources([folder.deletingLastPathComponent().path]).isEmpty)
    for i in 1...3 {
      let url = folder.appendingPathComponent("Suggestion-\(i).mkv")
      try Data().write(to: url)
      let file = try FileHandle(forWritingTo: url)
      try file.truncate(atOffset: 128 * 1024 * 1024)  // sparse, no video bytes
      try file.close()
      if i == 1 {
        HistoryController.shared.history = [PlaybackHistory(url: url, duration: 7200, title: nil, mpvMd5: "watched")]
        try fm.moveItem(at: url, to: folder.appendingPathComponent("Renamed.mkv"))
      }
    }
    let opened = Catalog.history(now: now, cancelled: { false })
    let movies = Catalog.movies(in: folder, history: opened, feedback: feedback, cancelled: { false })
    precondition(movies.count == 2 && !movies.contains { $0.primaryTitle == "Renamed" })
    precondition(movies[0].identityPath != movies[1].identityPath)
    ShowFolderSnapshotStore.save(movies)
    precondition(ShowFolderSnapshotStore.loadCards().isEmpty && ShowFolderSnapshotStore.load().isEmpty)
    for card in movies {
      precondition(card.isMovie && card.secondaryTitle.isEmpty)
      precondition(card.resumeURL.deletingLastPathComponent().path == card.folderURL.path)
      precondition(ShowFolderCardMetrics.standard.progressTip(for: card).x < 0)
      precondition(feedback.offered(card.movieIdentity!, in: folder))
    }
    feedback.remove(movies[0], now: now)
    precondition(sources().first?.score == 2.5)
    feedback.remove(movies[1], now: now)
    precondition(sources().isEmpty)
    precondition(!feedback.paused(folder, now: now.addingTimeInterval(MovieFeedback.interval)))
    feedback.resetAfterViewing(now.addingTimeInterval(1), folder: folder)
    precondition(sources().first?.score == 3)
    precondition(feedback.hidden(id: movies[0].movieIdentity!, url: folder.appendingPathComponent("New name.mkv")))
    precondition(Catalog.movies(in: folder, history: opened, feedback: feedback, cancelled: { true }).isEmpty)
    let discovery = WelcomeMovieDiscovery()
    discovery.refresh(excluding: []) { precondition(discovery.suggestions.isEmpty) }
    print("PASS: movie qualification, privacy, renamed files, feedback, cancellation and unlit progress")
  }
}
