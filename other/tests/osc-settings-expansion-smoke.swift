// Compile with OSCSettingsExpansion.swift, PlaybackSettingsView.swift and PlaybackSliderThumb.swift.
import SwiftUI

@main struct SettingsExpansionTest {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    let root = window.contentView!
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 0
    stack.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(stack)
    let row = NSView()
    stack.addArrangedSubview(row)
    let width = stack.widthAnchor.constraint(equalToConstant: 460)
    NSLayoutConstraint.activate([width, stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
      stack.bottomAnchor.constraint(equalTo: root.bottomAnchor), row.widthAnchor.constraint(equalTo: stack.widthAnchor),
      row.heightAnchor.constraint(equalToConstant: 40)])
    for size in [CGSize(width: 1600, height: 900), CGSize(width: 900, height: 1600), CGSize(width: 900, height: 900)] {
      let floor = OSCSettingsExpansion.minimumFrame(for: size, available: CGSize(width: 2000, height: 2000))
      precondition(abs(min(floor.width, floor.height) - 620) < 0.01)
      precondition(abs(floor.width / floor.height - size.width / size.height) < 0.001)
    }
    let expansion = OSCSettingsExpansion()
    func set(_ host: OSCSettingsHost?, duration: Double) {
      expansion.setHost(host, in: root, animated: duration > 0) { root.layoutSubtreeIfNeeded() }
    }
    func settle() {
      CATransaction.flush()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
    }
    let model = PlaybackSettingsModel(styles: [], overrides: [])
    let cards = OSCSettingsHost { expanded in
      PlaybackSettingsCards(model: model, expanded: expanded, isPlaying: { false })
    }
    func trackScrolls(in view: NSView) -> [NSScrollView] {
      var result: [NSScrollView] = []
      if let scroll = view as? NSScrollView, scroll.horizontalScrollElasticity == .none,
         !scroll.usesPredominantAxisScrolling { result.append(scroll) }
      for child in view.subviews { result.append(contentsOf: trackScrolls(in: child)) }
      return result
    }
    set(cards, duration: 1)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    root.layoutSubtreeIfNeeded()
    guard let audio = trackScrolls(in: cards.view).min(by: {
      $0.convert($0.bounds, to: root).midX < $1.convert($1.bounds, to: root).midX
    }) else { fatalError("Cold mount omitted the audio card") }
    func position() -> CGFloat { audio.convert(audio.bounds, to: root).midX }
    let initial = position()
    var samples = [(TimeInterval, CGFloat)]()
    let started = Date()
    while Date().timeIntervalSince(started) < 0.65 {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.016))
      root.layoutSubtreeIfNeeded()
      samples.append((Date().timeIntervalSince(started), position()))
    }
    let travel = position() - initial
    let moving = samples.filter { $0.1 > initial + travel * 0.05 && $0.1 < initial + travel * 0.95 }
    let interval = (moving.last?.0 ?? 0) - (moving.first?.0 ?? 0)
    print("Cold audio card: travel \(travel) pt, intermediate movement \(interval) s")
    precondition(initial < 0 && travel > 150 && interval > 0.20, "Cold appearance skipped the slide")
    set(nil, duration: 0)
    let a = OSCSettingsHost { expanded in if expanded { Text("Settings").transition(.move(edge: .leading)) } }, b = OSCSettingsHost { expanded in if expanded { Text("Settings").transition(.move(edge: .leading)) } }
    set(a, duration: 0)
    precondition(expansion.host === a && a.view.frame == root.bounds)
    let resting = row.convert(.zero, to: root).y
    set(nil, duration: 0.14)
    precondition(expansion.host == nil && row.frame.width == 460)
    set(a, duration: 0.15)
    settle()
    precondition(expansion.host === a && a.view.frame == root.bounds && stack.arrangedSubviews == [row])
    set(nil, duration: 0.14)
    set(b, duration: 0.15)
    settle()
    precondition(expansion.host === b && a.view.superview == nil && b.view.superview != nil && stack.arrangedSubviews == [row])
    precondition(row.convert(.zero, to: root).y == resting && row.frame.width == 460)
    window.setContentSize(NSSize(width: 800, height: 360))
    root.layoutSubtreeIfNeeded()
    precondition(b.view.frame == root.bounds)
    set(nil, duration: 0.14)
    settle()
    precondition(expansion.host == nil && b.view.superview == nil && stack.arrangedSubviews == [row])
    precondition(row.frame.width == 460 && row.convert(.zero, to: root).y == resting)
    set(a, duration: 0)
    set(nil, duration: 0)
    precondition(a.view.superview == nil && !window.isVisible)
    print("PASS: stable playback row, adaptive expansion, animated close, interrupted reopen and reduced-motion collapse")
  }
}
