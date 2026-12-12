"""Probe recursive opens, playlist discovery and welcome classification with fake files."""
from pathlib import Path
import tempfile, os, subprocess

def method(path, start):
    text = Path("yina", path + ".swift").read_text()
    i = text.index("  " + start)
    return text[i:text.index("\n  }", i) + 4]

welcome = Path("yina/InitialWindowController.swift").read_text()
source = r'''import Foundation
enum Utility {
  enum Kind { case audio, video, sub }
  static let supportedFileExt: [Kind:[String]] = [.audio:["mp3"]]
  static let playableFileExt = ["mkv"], blacklistExt = ["srt"]
  static func mediaType(forExtension ext: String) -> Kind? { ext == "mkv" ? .video : ext == "srt" ? .sub : nil }
}
enum ShowFolder { static func isEpisodeCollection(_ urls: [URL]) -> Bool { urls.count >= 2 } }
extension URL {
''' + method("Extensions","var isExistingDirectory:") + "\n}\n" + method("DraggingDetect","func getPlayableFiles(") + "\n"
source += welcome[welcome.index("private enum WelcomeFolderClassification"):welcome.index("/// Bridges the established asynchronous FFmpeg")]
source += r'''
struct FileInfo { let url: URL; init(_ url: URL) { self.url = url } }
class Scan {
  let fm = FileManager.default
  let searchOptions: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles]
  var filesGroupedByMediaType: [Utility.Kind:[FileInfo]] = [.video:[],.audio:[],.sub:[]]
  let currentFolder = root
  func checkTicket() throws {}
  func log(_ text: String) {}
  func run() throws { _ = try getAllMediaFiles() }
''' + method("AutoFileMatcher","private func getAllMediaFiles(").replace("$0.filename", "$0.url.lastPathComponent").replace("$1.filename", "$1.url.lastPathComponent") + r'''
}
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let scan = Scan()
try scan.run()
precondition(scan.filesGroupedByMediaType[.video]?.count == 1 && scan.filesGroupedByMediaType[.sub]?.isEmpty == true)
precondition(getPlayableFiles(in: [root]).map(\.lastPathComponent) == ["S01E02.mkv","S01E10.mkv"])
precondition(WelcomeFolderClassificationCache().classification(of: root, playableExtensions: ["mkv"]) == .notShow)
print("PASS: real videos only, hidden subtree skipped, natural order, no false show or subtitle")
'''
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp)
    media = path / "media"
    for folder in ("S01E01.mkv", "invalid.srt", "nested/.hidden"):
        (media / folder).mkdir(parents=True)
    for name in ("S01E02.mkv", "nested/.hidden/hidden.mkv", "nested/S01E10.mkv"):
        (media / name).touch()
    (path / "main.swift").write_text(source)
    subprocess.run(["xcrun","swiftc","-module-cache-path",os.environ.get("SWIFT_MODULE_CACHE_PATH",str(path/"modules")),
                    path/"main.swift","-o",path/"test"],check=True)
    subprocess.run([path/"test",media],check=True)
