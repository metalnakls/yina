"""Drive the player scroll handler with synthetic Command-wheel events offscreen."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
controller = (root / "yina/PlayerWindowController.swift").read_text()
start = controller.index("  override func scrollWheel(")
handler = controller[start:controller.index("\n  }", start) + 4].replace("override func", "func")
fixture = r"""
import AppKit
enum Preference { enum ScrollAction { case seek, none, volume, playbackSpeed } }
enum AppData {
  static let volumeMap = [0.5]
  static let playbackSpeedMap = [0.01]
}
extension CGFloat { var unifiedDouble: Double { Double(copysign(1, self)) } }
extension Double {
  func clamped(to range: ClosedRange<Double>) -> Double {
    Swift.min(range.upperBound, Swift.max(range.lowerBound, self))
  }
}
final class Player {
  struct Info { var volume = 50.0, playSpeed = 1.0 }
  var info = Info()
  func setVolume(_ value: Double) { info.volume = value }
  func setSpeed(_ value: Double) { info.playSpeed = value }
}
final class Window {
  enum ScrollDirection { case horizontal, vertical }
  var scrollDirection: ScrollDirection?
  let player = Player()
  var volumeSlider = (doubleValue: 50.0, isEnabled: true)
  var horizontalScrollAction = Preference.ScrollAction.seek
  var verticalScrollAction = Preference.ScrollAction.seek
  var volumeOverride = false
  let volumeScrollAmount = 0, playbackSpeedScrollAmount = 0
// HANDLER
}
let window = Window()
func scroll(_ x: Int32, _ y: Int32, command: Bool = true) {
  let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                   wheel1: y, wheel2: x, wheel3: 0)!
  cg.flags = command ? .maskCommand : []
  window.scrollWheel(with: NSEvent(cgEvent: cg)!)
}
scroll(12, 0)
scroll(0, 12)
precondition(window.player.info.volume == 50 && window.player.info.playSpeed == 1)
window.volumeOverride = true
scroll(0, 12, command: false)
precondition(window.player.info.volume == 50)
scroll(0, 12)
precondition(window.player.info.volume != 50)
window.volumeOverride = false
window.horizontalScrollAction = .playbackSpeed
scroll(12, 0)
precondition(window.player.info.playSpeed != 1)
print("PASS: Command scroll cannot seek or pause, volume and speed still respond")
""".replace("// HANDLER", handler)
video = (root / "yina/VideoView.swift").read_text()
assert "commandTouchPosition" not in video, "A single Command touch still scrubs video"
assert "seekOverride" not in (root / "yina/MainWindowController.swift").read_text()
with tempfile.TemporaryDirectory(prefix="yina-command-scroll-") as directory:
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    path = Path(directory) / "main.swift"
    path.write_text(fixture)
    subprocess.run(["xcrun", "swift", "-module-cache-path", str(root / "build/ModuleCache.noindex"),
                    str(path)], check=True)
