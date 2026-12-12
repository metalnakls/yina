"""Resolve a renamed episode through the Command-launch path, without opening a player."""
from pathlib import Path
import os
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
app = (repo / "yina/AppDelegate.swift").read_text()
utility = (repo / "yina/Utility.swift").read_text()
launch = app[app.index("    if resumingLatest,"):app.index("    let actionRawValue", app.index("    if resumingLatest,"))]
aliases = utility[utility.index("  static func resolveURLs("):]
aliases = aliases[:aliases.index("\n  }")+4]
fixture = r'''
import Cocoa
struct VideoTime { let second: Double; init(_ seconds: Double) { second = seconds }; var stringRepresentation: String { "" } }
enum Utility {
  static let playlistFileExt = ["m3u"]
  static func playbackProgressFromWatchLater(_ key: String, in directory: URL) -> VideoTime? { nil }
  static func playbackProgressFromWatchLater(_ key: String) -> VideoTime? {
    precondition(!Thread.isMainThread && key == "old-key")
    return VideoTime(19.375)
  }
  // ALIASES
}
enum ThumbnailCache { static func uniquelyRenamedVideo(forName: String, originalURL: URL) -> URL? { nil } }
enum Preference {
  enum Key { case iinaLastPlayedFilePath, iinaLastPlayedFilePosition }
  static func url(for key: Key) -> URL? { nil }
  static func double(for key: Key) -> Double { 0 }
}
final class HistoryController {
  static let shared = HistoryController()
  var entries: [PlaybackHistory] = []
  func withLock<T>(_ body: ([PlaybackHistory]) -> T) -> T { body(entries) }
}
final class PlayerCore {
  static let activeOrNew = PlayerCore()
  var result: (URL, Double?)?
  func openURLsAsync(_ original: [URL], history: [PlaybackHistory]) {
    DispatchQueue.global().async {
      let entry = history[0]
      func prepare(_ urls: [URL], _ snapshot: PlaybackHistory) -> PlaybackOpening {
        PlaybackOpening.prepare(urls, history: [snapshot], isBluRay: { _ in false }, playable: { $0 })!
      }
      let launch = prepare(original, entry)
      // Both the refreshed shelf and History have already resolved the URL.
      let refreshed = prepare([entry.url], entry.detachedCopy())
      precondition(launch.url == refreshed.url && refreshed.renamedPosition == 19.375)
      let other = entry.url.deletingLastPathComponent().appendingPathComponent("another.mkv")
      precondition(prepare([other, entry.url], entry.detachedCopy()).renamedPosition == nil)
      let urls = [launch.url], renamedPosition = launch.renamedPosition
      DispatchQueue.main.async { self.result = (urls[0], renamedPosition) }
    }
  }
}
enum AppEnvironment { static let isCleanStart = false }
@main enum Test {
  static func launch(_ resumingLatest: Bool) {
    // LAUNCH
  }
  static func main() throws {
    let old = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("old.mkv")
    let new = old.deletingLastPathComponent().appendingPathComponent("renamed.mkv")
    try Data([1]).write(to: old)
    let entry = PlaybackHistory(url: old, duration: 50, title: nil, mpvMd5: "old-key")
    HistoryController.shared.entries = [entry]
    try FileManager.default.moveItem(at: old, to: new)
    launch(true)
    let deadline = Date(timeIntervalSinceNow: 10)
    while PlayerCore.activeOrNew.result == nil && Date() < deadline {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    let result = PlayerCore.activeOrNew.result!
    precondition(entry.url == old && result.0.resolvingSymlinksInPath() == new.resolvingSymlinksInPath())
    precondition(result.1 == 19.375)
    print("PASS: Command launch followed the rename and retained the original checkpoint")
  }
}
'''.replace("// ALIASES", aliases).replace("// LAUNCH", launch.replace(".$history", ""))
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp)
    (path / "launch.swift").write_text(fixture)
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", str(path / "modules")),
                    "-parse-as-library", str(repo / "yina/PlaybackHistory.swift"),
                    str(repo / "yina/PlaybackResume.swift"), str(repo / "yina/PlaybackOpening.swift"), str(path / "launch.swift"),
                    "-o", str(path / "launch")], check=True)
    subprocess.run([path / "launch", path], check=True)
