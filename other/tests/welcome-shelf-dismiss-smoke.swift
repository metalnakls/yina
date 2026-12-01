// Compile with AppEnvironment.swift and ShowFolder.swift; run with --clean-start.
import Cocoa

@main struct ShelfDismissSmoke {
  @MainActor static func main() {
    precondition(AppEnvironment.isCleanStart)
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    defer { AppEnvironment.finishCleanStart() }
    let target = Target()
    let shows = (0..<3).map { index in
      ShowFolder(kind: .file, folderURL: URL(fileURLWithPath: "/tmp"),
                 primaryTitle: "Sample \(index)",
                 resumeURL: URL(fileURLWithPath: "/tmp/sample-\(index).mp4"),
                 secondaryTitle: "Sample", lastPlayedAt: Date(), position: 30,
                 duration: 100, thumbnailCacheName: "sample-\(index)")
    }
    let bounds = NSRect(x: 0, y: 0, width: 600, height: ShowFolderShelfView.height)
    let parent = DragSpyWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    let window = ShowFolderShelfWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    let shelf = ShowFolderShelfView(frame: bounds)
    window.contentView = shelf
    // Set just the parent pointer; adding a child window could order it onscreen.
    window.parent = parent
    func reload(_ cards: [ShowFolder]) {
      shelf.reload(shows: cards, target: target, openAction: #selector(Target.action(_:)),
                   dismissAction: #selector(Target.action(_:)))
      shelf.layoutSubtreeIfNeeded()
    }
    func cardViews(_ root: NSView) -> [ShowFolderCardView] {
      (root as? ShowFolderCardView).map { [$0] } ?? root.subviews.flatMap(cardViews)
    }
    reload([shows[0]])
    let card = cardViews(shelf).first!
    func descendants(_ view: NSView) -> [NSView] {
      [view] + view.subviews.flatMap(descendants)
    }
    let scroll = descendants(shelf).compactMap { $0 as? NSScrollView }.first!
    let title = descendants(card).compactMap { $0 as? NSTextField }.first { $0.stringValue == shows[0].primaryTitle }!
    let titleBounds = shelf.convert(title.bounds, from: title)
    let blurBands = shelf.subviews.filter { !$0.backgroundFilters.isEmpty }
    precondition(scroll.contentFilters.isEmpty && blurBands.count == 2)
    precondition(!titleBounds.isEmpty && blurBands.allSatisfy { !$0.frame.intersects(titleBounds) })
    let center = shelf.convert(NSPoint(x: card.bounds.midX, y: card.bounds.midY), from: card)
    precondition(!shelf.isDragBackground(center))
    for point in [NSPoint(x: 10, y: center.y), NSPoint(x: bounds.maxX - 10, y: center.y)] {
      precondition(shelf.isDragBackground(point))
      let mouseDown = NSEvent.mouseEvent(with: .leftMouseDown,
        location: shelf.convert(point, to: nil), modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
      window.sendEvent(mouseDown)
      precondition(parent.received === mouseDown)
    }
    precondition(!window.isVisible && !parent.isVisible)
    reload(shows)
    precondition(cardViews(shelf).count == 3)
    let survivor = cardViews(shelf).first { $0.show == shows[2] }!
    for index in 0..<2 {
      var completed = false
      shelf.dismissCard(for: shows[index]) { completed = true }
      reload(Array(shows.dropFirst(index + 1))) // Exercise a history refresh during dismissal.
      let deadline = Date().addingTimeInterval(3)
      while !completed && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
      }
      precondition(completed)
      reload(Array(shows.dropFirst(index + 1)))
      let cards = cardViews(shelf)
      precondition(cards.count == 2 - index)
      precondition(cards.contains { $0 === survivor }, "Surviving views must remain stable")
      precondition(cards.allSatisfy { abs($0.frame.width - ShowFolderCardView.size.width) < 1 })
    }
    print("PASS: side margins drag the parent, cards retain input, dismissal preserves surviving views")
  }
  final class DragSpyWindow: NSWindow {
    private(set) var received: NSEvent?
    override func performDrag(with event: NSEvent) { received = event }
  }
  final class Target: NSObject {
    @objc func action(_ sender: Any) { }
  }
}
