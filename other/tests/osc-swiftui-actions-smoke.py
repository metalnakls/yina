#!/usr/bin/env python3
"""Exercise the production SwiftUI timeline actions without a window or media engine."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
controller = (root / "yina/MainWindowController.swift").read_text()
source = (root / "yina/FloatingOSCTransport.swift").read_text()
start = controller.index("  private func makeOSCTimelineActions()")
opening = controller.index("{", start)
depth = 0
for end in range(opening, len(controller)):
    if controller[end] == "{":
        depth += 1
    elif controller[end] == "}":
        depth -= 1
        if depth == 0:
            break
factory = controller[start:end + 1]
state = source[source.index("enum OSCTimelineGeometry"):source.index("/// Shared SwiftUI timeline")]
state = state.replace("@Observable final class", "final class")
code = r'''import AppKit
@@STATE@@
enum Preference {
  enum Key { case showRemainingTime }
  static var remaining = false
  static func bool(for key: Key) -> Bool { remaining }
  static func set(_ value: Bool, for key: Key) { remaining = value }
}
final class DurationDisplayTextField {
  static var precision: UInt = 0
  static func setDisplayPrecision(_ value: UInt) { precision = value }
}
struct VideoTime {
  let value: Double
  init(_ value: Double) { self.value = value }
  var stringRepresentation: String { String(value) }
}
final class Info {
  enum State { case loading, ready; var active: Bool { self == .ready } }
  var state: State = .ready
}
final class Player {
  enum Hold { case slider }
  let info = Info()
  var seeks: [(Double, Bool)] = []
  var holds: [Bool] = []
  var abLoopA = 0.0
  var abLoopB = 0.0
  func seek(percent: Double, forceExact: Bool) { seeks.append((percent, forceExact)) }
  func setScrubbing(_ hold: Hold, active: Bool) { holds.append(active) }
}
final class LiveText { var cleared = 0; func clearAnalysis() { cleared += 1 } }
final class Harness {
  let player = Player()
  let oscTimeline = OSCTimelineState()
  let liveText = LiveText()
  let thumbnailPeekView = NSView()
  var followGlobalSeekTypeWhenAdjustSlider = false
  var swiftUITimelineFrameInWindow: NSRect? = NSRect(x: 0, y: 0, width: 200, height: 20)
  var preview: Double?
  var hoverCalls = 0
  var timeUpdates = 0
  func updateTimePreview(_ value: Double) { preview = value }
  func updatePlayTime(withDuration: Bool, andProgressBar: Bool) { timeUpdates += 1 }
  func percentToSeconds(_ value: Double) -> Double { value * 2 }
  func swiftUITimelineHover(_ point: CGPoint?, frame: CGRect) { hoverCalls += 1 }
@@FACTORY@@
  func actions() -> OSCTimelineActions { makeOSCTimelineActions() }
}
@main struct Test {
  @MainActor static func main() {
    let h = Harness(), actions = h.actions()
    actions.editingChanged(true)
    precondition(h.oscTimeline.editing && h.player.holds == [true] && h.liveText.cleared == 1 && h.thumbnailPeekView.isHidden)
    actions.seek(25)
    precondition(h.player.seeks.count == 1 && h.player.seeks[0].0 == 25 && h.player.seeks[0].1 && h.preview == 0.25)
    actions.editingChanged(false)
    precondition(!h.oscTimeline.editing && h.player.holds == [true, false])
    h.player.info.state = .loading
    actions.seek(50)
    precondition(h.player.seeks.count == 1, "Loading must reject a seek")
    actions.moveLoop(true, 20)
    actions.moveLoop(false, 60)
    precondition(h.player.abLoopA == 40 && h.player.abLoopB == 120)
    precondition(h.oscTimeline.loopA == 20 && h.oscTimeline.loopB == 60)
    actions.toggleTime()
    precondition(Preference.remaining && h.timeUpdates == 1)
    actions.setPrecision(3)
    precondition(DurationDisplayTextField.precision == 3)
    actions.hover(nil, .zero)
    precondition(h.hoverCalls == 1)
    print("PASS: SwiftUI seek, scrub hold, loading guard, A–B points, time mode, precision and hover actions")
  }
}
'''.replace("@@STATE@@", state).replace("@@FACTORY@@", factory)
with tempfile.TemporaryDirectory(prefix="yina-osc-actions-") as temp:
    swift = Path(temp) / "actions.swift"
    binary = Path(temp) / "actions"
    swift.write_text(code)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(Path(temp) / "modules"), str(swift), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
