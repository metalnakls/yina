"""Test production file matching, tie handling and cancellation with weak references."""
from pathlib import Path
import tempfile, os, subprocess

matcher = Path("yina/AutoFileMatcher.swift").read_text()
assert "player.info" not in matcher
core = Path("yina/PlayerCore.swift").read_text()
publish = core[core.index("  private func loadPlaybackExtras("):core.index("  private func applyAutoLoadedSubtitles(")]
assert publish.index("self.transport.media == identity, self.backgroundQueueTicket == currentTicket") < publish.index("self.info.folderSubtitles = result")
fixture = r'''
enum Logger {
  typealias Subsystem = String
  enum Level { case debug, verbose, warning, error }
  static func makeSubsystem(_ s: String, _ icons: [String]) -> String {s}
  static func log(_ text: @autoclosure () -> String, level: Level = .debug, subsystem: String) {}
  static func log(_ text: () -> String, level: Level, subsystem: String) {}
}
enum MPVTrack { enum TrackType {case video, audio, sub} }
enum Utility {
  static let supportedFileExt: [MPVTrack.TrackType:[String]] = [.sub:["srt"]]
  static func mediaType(forExtension ext: String) -> MPVTrack.TrackType? {
    ext == "mkv" ? .video : ext == "srt" ? .sub : nil
  }
}
enum Preference {
  enum Key {case subAutoLoadYINA, subAutoLoadPriorityString, subAutoLoadSearchPath}
  enum YINAAutoLoadAction {
    case disabled, enabled
    func shouldLoadSubsMatchedByYINA() -> Bool {true}
    func shouldLoadSubsContainingVideoName() -> Bool {true}
  }
  static func `enum`(for key: Key) -> YINAAutoLoadAction {.enabled}
  static func string(for key: Key) -> String? {key == .subAutoLoadPriorityString ? "preferred" : nil}
}
extension String {
  mutating func deleteLast(_ n:Int) {removeLast(n)}
  func countOccurrences(of s:String, in range:Range<Index>?) -> Int {components(separatedBy:s).count - 1}
}
extension URL {var isExistingDirectory:Bool {hasDirectoryPath}}
enum ObjcUtils {
  static var distance: (String,String) -> UInt = {_,_ in 1}
  static func levDistance(_ a:String, and b:String) -> UInt {distance(a,b)}
}
final class PlayerCore {
  let playerNumber = 1
  var remaining = Int.max
  func checkTicket(_ ticket:Int) throws {
    if remaining == 0 {throw CancellationError()}
    remaining -= 1
  }
  func addFolderFilesToPlaylist(_ paths:[String],currentPath:String,ticket:Int) {}
}
class Ref {
  weak var item: FileInfo?
  init(_ value:FileInfo) {item=value}
}
extension AutoFileMatcher {
  func scan(count:Int, cancel:Bool) -> [Ref] {
    unmatchedVideos = (0..<count).map {FileInfo(URL(fileURLWithPath:"/test/show-\($0).mkv"))}
    filesGroupedByMediaType[.video] = unmatchedVideos
    subtitles = (0..<count).map {FileInfo(URL(fileURLWithPath:"/test/subs-\($0).srt"))}
    let refs = (unmatchedVideos + subtitles).map(Ref.init)
    do {
      try forceMatchUnmatchedVideos()
      precondition(!cancel)
      if count == 90 {precondition(matches.values.allSatisfy{$0.count == 90} && matches.count == 90)}
      if count == 100 {precondition(matches.isEmpty)}
      if count == 2 {
        precondition(matches[unmatchedVideos[0].path] == [subtitles[0].url])
        precondition(matches[unmatchedVideos[1].path] == nil)
      }
    } catch {precondition(cancel)}
    return refs
  }
}
@main struct Test {
  static func main() throws {
    let player = PlayerCore()
    for cancel in [false,true] {
      player.remaining = cancel ? 100 : Int.max
      let refs = AutoFileMatcher(player:player,ticket:0).scan(count:90,cancel:cancel)
      let count = refs.filter{$0.item != nil}.count
      precondition(count == 0)
      print("cancelled=\(cancel), retained \(count) of \(refs.count)")
    }
    player.remaining = Int.max
    _ = AutoFileMatcher(player:player,ticket:0).scan(count:100,cancel:false)
    ObjcUtils.distance = { a,b in
      if a.isEmpty {return 0}
      return a.hasSuffix("0") ? (b.hasSuffix("0") ? 1 : 2) : (b.hasSuffix("0") ? 3 : 4)
    }
    _ = AutoFileMatcher(player:player,ticket:0).scan(count:2,cancel:false)
    let url = URL(fileURLWithPath:CommandLine.arguments[1])
    let result = try AutoFileMatcher(player:player,ticket:0).startMatching(for:url)
    precondition(result.videos.count == 1 && result.subtitles.count == 2)
    precondition(result.matches[url.path]?.first?.lastPathComponent == "episode.preferred.srt")
    print("PASS: ties, mutual nearest matches, size cutoff, folder scan and priority")
  }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp)
    media = path/"media"
    media.mkdir()
    for name in ("episode.mkv", "episode.en.srt", "episode.preferred.srt"):
        (media/name).touch()
    (path/"fixture.swift").write_text(matcher + fixture)
    subprocess.run(["xcrun","swiftc","-parse-as-library","-module-cache-path",os.environ.get("SWIFT_MODULE_CACHE_PATH",str(path/"modules")),
                    "yina/FileGroup.swift",path/"fixture.swift","-o",path/"probe"],check=True)
    subprocess.run([path/"probe",media/"episode.mkv"],check=True)
