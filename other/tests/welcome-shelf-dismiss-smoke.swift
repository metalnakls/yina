// Compile with the same Swift sources as welcome-carousel-smoke.swift.
// Run with --clean-start. No application window is ordered onscreen.
import Cocoa

@main struct ShelfDismissSmoke {
  @MainActor static func main() {
    precondition(AppEnvironment.isCleanStart)
    NSApplication.shared.setActivationPolicy(.prohibited)
    defer { AppEnvironment.finishCleanStart() }
    let target = Target()
    let shows = (0..<4).map { index in
      let folder = URL(fileURLWithPath: "/fixture/\(index)", isDirectory: true)
      return ShowFolder(folderURL: folder, primaryTitle: "Sample \(index)",
                        resumeURL: folder.appendingPathComponent("S01E01.mkv"),
                        secondaryTitle: "S01E01", lastPlayedAt: Date(), position: 30,
                        duration: 100, thumbnailCacheName: "sample-\(index)")
    }
    let bounds = NSRect(origin: .zero, size: ShowFolderShelfView.preferredSize)
    let window = DragSpyWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let shelf = ShowFolderShelfView(frame: bounds)
    window.contentView = shelf
    // Use native fallback geometry to exercise input without a live display.
    shelf.install(nil)
    func reload(_ cards: [ShowFolder]) {
      shelf.reload(shows: cards, target: target, openAction: #selector(Target.open(_:)),
                   dismissAction: #selector(Target.dismiss(_:)))
      _ = shelf.scene(at: CACurrentMediaTime())
    }
    func buttons() -> [ShowFolderCardView] {
      shelf.subviews.compactMap { $0 as? ShowFolderCardView }
    }
    reload(shows)
    let survivor = buttons().last!
    let point = NSPoint(x: 6, y: 6)
    let mouseDown = NSEvent.mouseEvent(with: .leftMouseDown, location: shelf.convert(point, to: nil),
      modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
      context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    shelf.mouseDown(with: mouseDown)
    precondition(window.received === mouseDown && !window.isVisible)

    shelf.step(-1)
    precondition(shelf.selectedIdentity == survivor.show.identityPath)
    for index in 0..<3 {
      let button = buttons().first { $0.show == shows[index] }!
      let center = CGPoint(x: button.frame.midX, y: button.frame.midY)
      precondition(shelf.hitTest(shelf.convert(center, to: shelf.superview)) === button)
      precondition(button.toolTip == nil && button.accessibilityLabel() == button.show.resumeActionLabel)
      button.sendAction(button.action, to: button.target)
      precondition(target.opened == button.show.identityPath)
      let menuItem = button.menu!.items.first!
      precondition(menuItem.title == "remove")
      precondition(menuItem.target === target && menuItem.action == #selector(Target.dismiss(_:)))
      target.dismiss(menuItem)
      precondition(target.removed == button.show.identityPath)
      reload(Array(shows.dropFirst(index + 1)))
      precondition(buttons().count == 3 - index)
      precondition(buttons().contains { $0 === survivor })
      precondition(shelf.selectedIdentity == survivor.show.identityPath)
      precondition(button.superview == nil && button.backdrop.superview == nil)
    }
    reload([])
    precondition(shelf.selectedIdentity == nil && buttons().isEmpty)
    print("PASS: card input, native removal, selection and empty shelf")
  }

  final class DragSpyWindow: NSWindow {
    private(set) var received: NSEvent?
    override func performDrag(with event: NSEvent) { received = event }
  }

  final class Target: NSObject {
    var removed: String?
    var opened: String?
    @objc func open(_ sender: NSButton) { opened = sender.identifier?.rawValue }
    @objc func dismiss(_ sender: NSMenuItem) { removed = sender.representedObject as? String }
  }
}
