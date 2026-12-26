#!/usr/bin/env python3
"""Exercise the production SwiftUI timeline actions without a window or media engine."""
from pathlib import Path
import os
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
  enum Key { case showRemainingTime, rightTimeDisplayMode, timeDisplayPrecision }
  static var remaining = false
  static var values: [Key: Int] = [:]
  static func bool(for key: Key) -> Bool { remaining }
  static func integer(for key: Key) -> Int { values[key] ?? 0 }
  static func set(_ value: Int, for key: Key) { values[key] = value }
}
enum Constants { enum Time { static let infinite = VideoTime.infinite } }
extension Double {
  func roundedHalfDown() -> Double { ceil(self - 0.5) }
}
struct PlayerCore {
  static let playerCores: [PlayerCore] = []
  func refreshSyncUITimer() {}
}
extension NSMenu {
  func addItem(withTitle: String, action: Selector? = nil, target: AnyObject? = nil,
               tag: Int? = nil, stateOn: Bool = false) {}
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
  func updateTimePreview(_ value: Double) { preview = value }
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
    typealias Mode = DurationDisplayTextField.DisplayMode
    precondition(Mode.preferred == .duration)
    Preference.remaining = true
    precondition(Mode.preferred == .remaining)
    let label = DurationDisplayTextField(frame: .zero)
    let now = Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 10, hour: 14))!
    func display(_ speed: Double, _ position: Double, at date: Date) -> String {
      label.mode = .preferred
      label.updateText(with: VideoTime(3600), given: VideoTime(position), and: VideoTime(2400),
                       speed: speed, now: date)
      return label.stringValue
    }
    actions.toggleTime()
    precondition(display(2, 1200, at: now) == "2:20 PM")
    precondition(display(1, 1200, at: now) == "2:40 PM")
    precondition(display(2, 1800, at: now) == "2:15 PM")
    precondition(display(2, 1200, at: now.addingTimeInterval(60)) == "2:21 PM")
    precondition(display(2, 1200, at: now.addingTimeInterval(10 * 3600)) == "12:20 AM")
    precondition(display(0, 1200, at: now) == "-:--")
    actions.toggleTime()
    precondition(display(1, 1200, at: now) == "1:00:00")
    actions.toggleTime()
    precondition(display(1, 1200, at: now) == "-40:00")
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
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path",
                    os.environ.get("SWIFT_MODULE_CACHE_PATH", str(Path(temp) / "modules")),
                    str(root / "yina/DurationDisplayTextField.swift"), str(root / "yina/VideoTime.swift"),
                    str(swift), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
