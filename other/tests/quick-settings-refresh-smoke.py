"""Exercise the controller's cue-only refresh with the production Quick Settings model."""
from pathlib import Path
import os
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
source = (repo / "yina/PlaybackSettingsWindowController.swift").read_text()
start = source.index("  private func refreshCue(")
method = source[start:source.index("\n  }", start)+4]
assert "if name == .yinaSubtitleTextChanged {\n              self?.refreshCue()\n              return" in source
assert "self?.refreshCue()" in source[source.index("NSWindow.didResizeNotification"):source.index("  private func refresh()")]
fixture = r'''
import AppKit
@MainActor final class Harness {
  final class Player {
    enum Track { case secondSub }
    var isSecondSubVisible = true
    var isImageSub = false
    var subtitleText = "", secondarySubtitleText = ""
    var displayedVideoSize: CGSize?
    var info: Player { self }
    var mainWindow: Player { self }
    func currentTrack(_ type: Track) -> Player? { self }
  }
  let player: Player? = Player()
  let model = PlaybackSettingsModel(styles: [], overrides: [])
  let embeddedHost: NSViewController? = nil
  var samples = 0
  static func sampleCommand(for cue: SubtitleCueLayout, viewport: CGSize) -> [String] { ["sample"] }
  func setSampleOverlay(_ command: [String]?, for player: Player) { samples += 1 }
  // PRODUCTION
  func run() {
    var initial = PlaybackSettingsSnapshot()
    initial.hasMedia = true
    initial.secondarySubtitleID = 2
    initial.audioGains[4] = 7
    initial.subtitleTracks = (1...20).map { PlaybackSettingsChoice(id: $0, title: "Track \($0)") }
    refreshCue(updating: initial)
    let player = player!
    for index in 1...100 {
      player.subtitleText = "Cue \(index)"
      player.secondarySubtitleText = index.isMultiple(of: 2) ? "Other" : ""
      player.displayedVideoSize = CGSize(width: 500 + index, height: 360)
      refreshCue()
      let value = model.snapshot
      precondition(value.cue.text == player.subtitleText && value.cue.videoSize == player.displayedVideoSize)
      precondition(value.hasSecondaryCaption == index.isMultiple(of: 2))
      precondition(value.audioGains == initial.audioGains && value.subtitleTracks == initial.subtitleTracks)
    }
    precondition(samples == 101)
    print("PASS: 100 cue/resize updates, no track formatting or EQ parsing, overlay refreshed")
  }
}
@main struct Test { @MainActor static func main() { Harness().run() } }
'''.replace("// PRODUCTION", method)
with tempfile.TemporaryDirectory() as directory:
    tmp = Path(directory)
    (tmp / "refresh.swift").write_text(fixture)
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", str(tmp / "modules")),
                    "-parse-as-library", repo / "yina/PlaybackSliderThumb.swift", repo / "yina/PlaybackSettingsView.swift",
                    tmp / "refresh.swift", "-o", tmp / "refresh"], check=True)
    subprocess.run([tmp / "refresh"], check=True)
