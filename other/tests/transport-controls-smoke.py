#!/usr/bin/env python3
"""Exercise production transport reparenting and floating hit routing in isolated AppKit."""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
controller_source = (ROOT / "yina/MainWindowController.swift").read_text()
osc_source = (ROOT / "yina/OSCFloatingView.swift").read_text()
stack_source = (ROOT / "yina/TimeLabelOverflowedStackView.swift").read_text()
metrics_source = (ROOT / "yina/OSCBottomView.swift").read_text()
floating_source = (ROOT / "yina/FloatingOSCTransport.swift").read_text()
style_source = (ROOT / "yina/PlaybackControlStyle.swift").read_text()
floating_swiftui = floating_source[floating_source.index("enum OSCTimelineGeometry"):].replace("@Observable final class", "final class")


def extract_method(text: str, signature: str) -> str:
    start = text.index(signature)
    opening = text.index("{", start)
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    raise AssertionError(f"Unclosed production method: {signature}")


transport_method = extract_method(controller_source, "private func configureTransportHierarchy")
reset_method = extract_method(controller_source, "private func resetTransportHierarchyForLayoutChange")
attach_method = extract_method(controller_source, "private func attachTransportToFloatingView")
docked_method = extract_method(controller_source, "private func attachDockedOSC")
content_start = osc_source.index("private final class OSCFloatingContentView")
content_end = osc_source.index("private final class OSCFloatingDragSurface", content_start)
content_source = osc_source[content_start:content_end]
hit_test_method = extract_method(content_source, "override func hitTest(_ point: NSPoint)")
owner_start = osc_source.index("class OSCFloatingView: TranslucentView")
owner_source = osc_source[owner_start:]
route_method = extract_method(owner_source, "func routeMouseDown(_ event: NSEvent)")
stack_class = stack_source[stack_source.index("class TimeLabelOverflowedStackView"):]
inset_match = re.search(r"static let floatingHorizontalInset: CGFloat = ([0-9.]+)", metrics_source)
assert inset_match, "Floating OSC inset constant not found in production source"
floating_inset = inset_match.group(1)
swift = r'''import Cocoa
import SwiftUI

@@HOSTED_CONTENT@@

struct PlaybackButton: View {
  var body: some View { Button("Play", action: {}).frame(width: 24, height: 24) }
}
enum PlaybackControlStyle {
  static let oscButtonSide: CGFloat = 24
  @@TIMELINE_STYLE@@
  static func foreground(headroom: CGFloat) -> NSColor { .white }
}
extension NSColor { static var mainSliderLoopKnob: NSColor { .systemGray } }
@@FLOATING_SWIFTUI@@

final class ProbeHost: NSHostingView<PlaybackButton> {
  var mouseDownCount = 0
  override func mouseDown(with event: NSEvent) { mouseDownCount += 1 }
}


final class ProbeButton: NSButton {
  var mouseDownCount = 0
  override func mouseDown(with event: NSEvent) { mouseDownCount += 1 }
}
final class ProbeSlider: NSSlider {
  var mouseDownCount = 0
  override func mouseDown(with event: NSEvent) { mouseDownCount += 1 }
}
final class ProbeTimeLabel: NSTextField {
  var mouseDownCount = 0
  override func mouseDown(with event: NSEvent) { mouseDownCount += 1 }
}

enum OSCDesignMetrics { static let floatingVerticalInset: CGFloat = 8; static let floatingHorizontalInset: CGFloat = @@FLOATING_INSET@@; static let dockedTransportSpacing: CGFloat = 16 }
@@STACK_CLASS@@

final class TransportHarness {
  let leftArrowButton = ProbeButton(frame: .zero)
  let playButton = ProbeHost(rootView: PlaybackButton())
  let rightArrowButton = ProbeButton(frame: .zero)
  let leftLabel = ProbeTimeLabel(frame: .zero)
  let playSlider = ProbeSlider(frame: .zero)
  let rightLabel = ProbeTimeLabel(frame: .zero)
  let oscPlayControlMiddleView: NSStackView
  let oscTransportView: NSStackView! = NSStackView()
  var floatingOSCTransport: NSHostingView<FloatingOSCTransport>?
  let oscTimeline = OSCTimelineState()
  var swiftUITimelineFrameInWindow: NSRect?
  var dockedVolumeFrameInWindow: NSRect?
  var dockedOSCTransport: NSHostingView<DockedOSCTransport>?
  final class Player {
    enum Hold { case slider }
    var releases = 0
    func setScrubbing(_ hold: Hold, active: Bool) { if !active { releases += 1 } }
  }
  let player = Player()
  let dockedOSCState = OSCDockedState(volumeRange: 100...400)
  func makeDockedOSCTransport() -> NSHostingView<DockedOSCTransport> {
    NSHostingView(rootView: DockedOSCTransport(playback: PlaybackButton(), timeline: oscTimeline,
      timelineActions: OSCTimelineActions(seek: { _ in }, editingChanged: { _ in }, toggleTime: {}, moveLoop: { _, _ in }, hover: { _, _ in }, setPrecision: { _ in }),
      state: dockedOSCState, leftPressureButton: leftArrowButton, rightPressureButton: rightArrowButton,
      arrow: { _ in }, toolbarAction: { _ in }, toggleMute: {}, setVolume: { _ in }, volumeHover: { _ in }))
  }
  func makeFloatingOSCTransport() -> NSHostingView<FloatingOSCTransport> {
    oscTimeline.knobSize = NSSize(width: 16, height: 16)
    return NSHostingView(rootView: FloatingOSCTransport(playback: PlaybackButton(), timeline: oscTimeline, actions: OSCTimelineActions(
      seek: { _ in }, editingChanged: { _ in }, toggleTime: {}, moveLoop: { _, _ in }, hover: { _, _ in }, setPrecision: { _ in })))
  }
  let oscSliderView: NSView! = NSView()
  let oscPlayControlView: NSView! = NSView()
  let floatingHost = TimeLabelOverflowedStackView()
  let dockHost = NSStackView()

  init() {
    leftArrowButton.title = ""
    rightArrowButton.title = ""
    [leftArrowButton, playButton, rightArrowButton].forEach {
      $0.translatesAutoresizingMaskIntoConstraints = false
      $0.widthAnchor.constraint(equalToConstant: 24).isActive = true
      $0.heightAnchor.constraint(equalToConstant: 24).isActive = true
    }
    oscPlayControlMiddleView = NSStackView(views: [leftArrowButton, playButton, rightArrowButton])
    oscPlayControlMiddleView.spacing = 16
    oscPlayControlView.addSubview(oscPlayControlMiddleView)
    oscTransportView.orientation = .horizontal
    oscTransportView.alignment = .centerY
    oscTransportView.detachesHiddenViews = false

    oscSliderView.translatesAutoresizingMaskIntoConstraints = false
    leftLabel.translatesAutoresizingMaskIntoConstraints = false
    playSlider.translatesAutoresizingMaskIntoConstraints = false
    rightLabel.translatesAutoresizingMaskIntoConstraints = false
    oscSliderView.addSubview(leftLabel)
    oscSliderView.addSubview(playSlider)
    oscSliderView.addSubview(rightLabel)
    playSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
    playSlider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    leftLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    rightLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    NSLayoutConstraint.activate([
      leftLabel.widthAnchor.constraint(equalTo: rightLabel.widthAnchor),
      leftLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 46),
      rightLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 46),
      playSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 20),
      leftLabel.leadingAnchor.constraint(equalTo: oscSliderView.leadingAnchor, constant: 2),
      playSlider.leadingAnchor.constraint(equalTo: leftLabel.trailingAnchor, constant: 2),
      playSlider.centerYAnchor.constraint(equalTo: oscSliderView.centerYAnchor),
      rightLabel.leadingAnchor.constraint(equalTo: playSlider.trailingAnchor, constant: 2),
      rightLabel.trailingAnchor.constraint(equalTo: oscSliderView.trailingAnchor, constant: -2),
      leftLabel.centerYAnchor.constraint(equalTo: playSlider.centerYAnchor),
      rightLabel.centerYAnchor.constraint(equalTo: oscSliderView.centerYAnchor),
      playSlider.topAnchor.constraint(equalTo: oscSliderView.topAnchor, constant: 6),
      oscSliderView.bottomAnchor.constraint(equalTo: playSlider.bottomAnchor, constant: 6),
    ])
  }

@@TRANSPORT_METHOD@@
@@RESET_METHOD@@
@@ATTACH_METHOD@@
@@DOCKED_METHOD@@
  func attachDockedTransport() { attachDockedOSC(to: dockHost) }
  func switchTransport(_ isFloating: Bool) {
    configureTransportHierarchy(isFloating)
  }
  func resetForLayoutChange() {
    resetTransportHierarchyForLayoutChange()
  }
  func attachFloatingTransport() {
    attachTransportToFloatingView(floatingHost)
  }
}

final class OSCFloatingViewHarness: NSView {
  var content: NSView?
  var dragDownCount = 0
  override func mouseDown(with event: NSEvent) { dragDownCount += 1 }
@@ROUTE_METHOD@@
}

final class DragSurfaceHarness: NSView {
  weak var owner: OSCFloatingViewHarness?
  var mouseDownCount = 0
  override func mouseDown(with event: NSEvent) {
    mouseDownCount += 1
    owner?.mouseDown(with: event)
  }
}

final class FloatingContentHarness: NSView {
  weak var dragSurface: NSView?
@@HIT_TEST_METHOD@@
}

final class MaterialHarness: NSView {
  let oscBottomView = NSView()
@@MATERIAL_METHOD@@
}

@main
struct TransportSmoke {
static func main() {
NSApplication.shared.setActivationPolicy(.prohibited)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 260),
  styleMask: [.borderless], backing: .buffered, defer: false)
precondition(!window.isVisible, "Fixture must remain unshown")
let root = window.contentView!
let bar = MaterialHarness(frame: NSRect(x: 0, y: 0, width: 460, height: 40))
root.addSubview(bar)
let glass = NSGlassEffectView()
glass.translatesAutoresizingMaskIntoConstraints = false
bar.addSubview(glass)
bar.addSubview(bar.oscBottomView)
bar.oscBottomView.translatesAutoresizingMaskIntoConstraints = false
bar.oscBottomView.heightAnchor.constraint(equalToConstant: 24).isActive = true
bar.constrainMaterial(glass)
for height in [40.0, 320, 40] {
  bar.setFrameSize(NSSize(width: 460, height: height))
  bar.layoutSubtreeIfNeeded()
  precondition(glass.frame == NSRect(x: 0, y: 0, width: 460, height: 40))
}
bar.removeFromSuperview()
let owner = OSCFloatingViewHarness(frame: NSRect(x: 37, y: 29, width: 960, height: 100))
root.addSubview(owner)
let wrapper = NSView(frame: NSRect(x: 23, y: 17, width: 390, height: 72))
owner.addSubview(wrapper)
let content = FloatingContentHarness(frame: NSRect(x: 13, y: 9, width: 360, height: 48))
wrapper.addSubview(content)
owner.content = content
let dragSurface = DragSurfaceHarness(frame: .zero)
dragSurface.translatesAutoresizingMaskIntoConstraints = false
dragSurface.owner = owner
content.dragSurface = dragSurface
content.addSubview(dragSurface)
NSLayoutConstraint.activate([
  dragSurface.leadingAnchor.constraint(equalTo: content.leadingAnchor),
  dragSurface.trailingAnchor.constraint(equalTo: content.trailingAnchor),
  dragSurface.heightAnchor.constraint(equalToConstant: 40),
  dragSurface.bottomAnchor.constraint(equalTo: content.bottomAnchor),
])

let transport = TransportHarness()
transport.dockHost.frame = NSRect(x: 0, y: 170, width: 850, height: 48)
root.addSubview(transport.dockHost)
transport.oscPlayControlMiddleView.spacing = 4
transport.resetForLayoutChange()
transport.switchTransport(true)
transport.attachFloatingTransport()
precondition(transport.oscPlayControlMiddleView.arrangedSubviews.count == 2)
precondition(transport.oscPlayControlMiddleView.arrangedSubviews[0] === transport.leftArrowButton)
precondition(transport.oscPlayControlMiddleView.arrangedSubviews[1] === transport.rightArrowButton)
precondition(transport.oscTransportView.arrangedSubviews.count == 1)
precondition(transport.oscTransportView.arrangedSubviews[0] === transport.floatingOSCTransport)

let floating = transport.floatingHost
floating.translatesAutoresizingMaskIntoConstraints = false
content.addSubview(floating)
NSLayoutConstraint.activate([
  floating.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
  floating.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
  floating.centerYAnchor.constraint(equalTo: content.centerYAnchor),
])
transport.floatingOSCTransport!.layoutSubtreeIfNeeded()
precondition(transport.oscSliderView.superview == nil,
  "The floating timeline must be SwiftUI, not the AppKit timeline")
for width in [285.0, 640.0, 900.0] {
  content.setFrameSize(NSSize(width: width, height: 48))
  wrapper.setFrameSize(NSSize(width: width + 30, height: 72))
  root.layoutSubtreeIfNeeded()
  content.layoutSubtreeIfNeeded()
  precondition(floating.bounds.height >= PlaybackControlStyle.oscButtonSide, "Transport row lost its control height")
  let host = transport.floatingOSCTransport!
  precondition(host.bounds.width >= floating.bounds.width - 1 && host.bounds.height > 0,
    "The SwiftUI playback row must fill the floating bar at width \(width): host=\(host.bounds.width), bar=\(floating.bounds.width)")
  let hit = content.hitTest(host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: content))
  precondition(hit != nil && hit !== dragSurface, "The SwiftUI row must receive hits")
}

let settingsPoint = NSPoint(x: content.bounds.maxX - 2, y: content.bounds.maxY - 2)
precondition(content.hitTest(content.convert(settingsPoint, to: wrapper)) === content,
  "Empty settings space must consume the hit without dragging")
let blankPoint = NSPoint(x: content.bounds.maxX - 2, y: content.bounds.midY)
let blankEvent = NSEvent.mouseEvent(with: .leftMouseDown,
  location: content.convert(blankPoint, to: nil), modifierFlags: [], timestamp: 99,
  windowNumber: window.windowNumber, context: nil, eventNumber: 99, clickCount: 1, pressure: 1)!
precondition(owner.routeMouseDown(blankEvent), "Blank floating surface must route to drag")
precondition(owner.dragDownCount == 1, "Blank surface must start dragging")
precondition(dragSurface.mouseDownCount == 1,
  "Blank surface should use the existing drag surface")

for index in 0..<10 {
  transport.oscTimeline.editing = true
  let releases = transport.player.releases
  transport.resetForLayoutChange()
  precondition(!transport.oscTimeline.editing && transport.player.releases == releases + 1,
    "Changing placement must release an active SwiftUI scrub hold")
  precondition(transport.floatingHost.arrangedSubviews.isEmpty,
    "Layout teardown must detach the old floating host arrangement")
  precondition(transport.oscTransportView.arrangedSubviews.isEmpty,
    "Layout teardown must clear the old floating transport row")

  if index % 3 != 0 {
    transport.dockedOSCState.usesPressure = index % 2 == 0
    transport.attachDockedTransport()
    transport.dockHost.layoutSubtreeIfNeeded()
    precondition(transport.dockHost.arrangedSubviews.count == 1 && transport.dockedOSCTransport != nil,
      "Docked placement must mount exactly one SwiftUI host")
    if transport.dockedOSCState.usesPressure {
      precondition(transport.leftArrowButton.isDescendant(of: transport.dockedOSCTransport!) &&
                   transport.rightArrowButton.isDescendant(of: transport.dockedOSCTransport!),
                   "Pressure-sensitive AppKit controls must be mounted in the SwiftUI host")
    }
    precondition(transport.oscPlayControlMiddleView.arrangedSubviews.isEmpty,
      "Docked playback controls must belong to the SwiftUI host")
    transport.resetForLayoutChange()
    precondition(transport.dockHost.arrangedSubviews.isEmpty && transport.dockedOSCTransport == nil,
      "Layout teardown must release the docked SwiftUI host")
  }
  transport.oscPlayControlMiddleView.spacing = 16
  precondition(transport.oscPlayControlMiddleView.arrangedSubviews.count == 3,
    "Placement changes must restore back/play/forward ownership")
  precondition(transport.oscPlayControlMiddleView.arrangedSubviews[0] === transport.leftArrowButton)
  precondition(transport.oscPlayControlMiddleView.arrangedSubviews[1] === transport.playButton)
  precondition(transport.oscPlayControlMiddleView.arrangedSubviews[2] === transport.rightArrowButton)
  transport.oscPlayControlMiddleView.spacing = 4
  transport.switchTransport(true)
  transport.attachFloatingTransport()
  precondition(transport.oscPlayControlMiddleView.arrangedSubviews.count == 2)
  precondition(transport.oscTransportView.arrangedSubviews.count == 1,
    "Repeated mode changes must not duplicate arranged views")
}
print("PASS: SwiftUI floating and docked hosts, pressure controls, hit routing, and repeated placement changes")
}
}
'''

swift = (swift.replace("@@FLOATING_SWIFTUI@@", floating_swiftui)
         .replace("@@TIMELINE_STYLE@@", extract_method(style_source, "enum Timeline"))
         .replace("@@TRANSPORT_METHOD@@", transport_method)
         .replace("@@MATERIAL_METHOD@@", extract_method(owner_source, "override func constrainMaterial").replace("override func", "func"))
         .replace("@@RESET_METHOD@@", reset_method)
         .replace("@@ATTACH_METHOD@@", attach_method)
         .replace("@@DOCKED_METHOD@@", docked_method)
         .replace("@@STACK_CLASS@@", stack_class)
         .replace("@@FLOATING_INSET@@", floating_inset)
         .replace("@@ROUTE_METHOD@@", route_method)
         .replace("@@HOSTED_CONTENT@@", osc_source[osc_source.index("private protocol HostedOSCContent"):content_start])
         .replace("@@HIT_TEST_METHOD@@", hit_test_method))

with tempfile.TemporaryDirectory(prefix="yina-transport-controls-") as temp_dir:
    temp = Path(temp_dir)
    source_path = temp / "transport-controls-smoke.swift"
    binary_path = temp / "transport-controls-smoke"
    source_path.write_text(swift)
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library",
        "-module-cache-path", str(temp / "module-cache"),
        str(ROOT / "yina/PlaybackSliderThumb.swift"), str(ROOT / "yina/OSCExtendedDynamicRange.swift"),
        str(source_path), "-o", str(binary_path),
    ], check=True, cwd=ROOT)
    subprocess.run([str(binary_path)], check=True, cwd=ROOT)
