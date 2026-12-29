import AppKit

/// Drives the playback overlays and native window chrome through the same interruptible fade.
@MainActor final class FadeableViewController {
  enum State { case alwaysShown, alwaysHidden, auto }
  enum Phase { case shown, hidden, willShow, willHide }

  private final class Item {
    let resolve: () -> NSView?
    let criteria: () -> State
    weak var view: NSView?
    var state: State?

    init(resolve: @escaping () -> NSView?, criteria: @escaping () -> State) {
      self.resolve = resolve
      self.criteria = criteria
    }
  }

  private var items: [Item] = []
  private var generation = 0
  private(set) var phase: Phase = .shown

  func add(_ view: NSView, criteria: @escaping () -> State) {
    add(resolving: { [weak view] in view }, criteria: criteria)
  }

  func add(resolving view: @escaping () -> NSView?, criteria: @escaping () -> State) {
    items.append(Item(resolve: view, criteria: criteria))
  }

  func update() {
    for item in items {
      let view = item.resolve()
      let state = item.criteria()
      guard view !== item.view || state != item.state else { continue }
      if view !== item.view, let old = item.view { set(old, visible: true) }
      item.view = view
      item.state = state
      guard let view else { continue }
      switch state {
      case .alwaysShown: set(view, visible: true)
      case .alwaysHidden: set(view, visible: false)
      case .auto: set(view, visible: phase == .shown || phase == .willShow)
      }
    }
  }

  private var automaticViews: [NSView] {
    items.compactMap { $0.state == .auto ? $0.view : nil }
  }

  private func set(_ view: NSView, visible: Bool) {
    view.layer?.removeAnimation(forKey: "opacity")
    view.alphaValue = visible ? 1 : 0
    view.isHidden = !visible
  }

  func setVisible(_ visible: Bool, duration: TimeInterval, alongside: () -> Void,
                  completion: @escaping () -> Void = {}) {
    update()
    let showing = phase == .shown || phase == .willShow
    guard visible != showing else { return }
    generation += 1
    let transition = generation
    phase = visible ? .willShow : .willHide
    let views = automaticViews
    if visible { views.forEach { $0.isHidden = false } }

    let finish = { @MainActor [weak self] in
      guard let self, generation == transition else { return }
      phase = visible ? .shown : .hidden
      if !visible { automaticViews.forEach { $0.isHidden = true } }
      completion()
    }
    guard duration > 0 else {
      alongside()
      views.forEach { $0.alphaValue = visible ? 1 : 0 }
      finish()
      return
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = duration
      alongside()
      views.forEach { $0.animator().alphaValue = visible ? 1 : 0 }
    } completionHandler: { DispatchQueue.main.async { finish() } }
  }

  func hideImmediately() {
    generation += 1
    phase = .hidden
    update()
    automaticViews.forEach { set($0, visible: false) }
  }
}

extension NSWindow {
  /// AppKit puts a solid fill behind the entire native row in its separate
  /// fullscreen window. The fill can stay over the film after the row hides.
  func clearFullscreenTitlebarFill() {
    guard styleMask.contains(.fullScreen), let button = standardWindowButton(.closeButton),
          let host = button.window, host !== self, let content = host.contentView,
          let row = content.subviews.first(where: { button.isDescendant(of: $0) })?.layer else { return }
    Self.clearTitlebarFill(behind: row)
  }

  static func clearTitlebarFill(behind row: CALayer) {
    guard !row.bounds.isEmpty, let layers = row.superlayer?.sublayers,
          let index = layers.firstIndex(of: row) else { return }
    // Match only the plain, opaque backing that exactly covers the controls.
    // Leave every view, the filename and AppKit's reveal animation alone.
    for fill in layers[..<index] where type(of: fill) == CALayer.self &&
      fill.frame == row.frame && fill.backgroundColor?.alpha == 1 &&
      fill.contents == nil && fill.sublayers?.isEmpty != false {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      fill.isHidden = true
      CATransaction.commit()
    }
  }

  /// The frame branch containing native chrome (including its glass/shadow), separate from video.
  /// Resolve it again when AppKit rebuilds the toolbar or moves it for fullscreen.
  var playbackTitlebarContainer: NSView? {
    guard let contentView, let button = standardWindowButton(.closeButton),
          let shared = button.ancestorShared(with: contentView),
          shared !== contentView else { return nil }
    var chrome: NSView = button
    while let parent = chrome.superview {
      if parent === shared { return chrome }
      chrome = parent
    }
    return nil
  }
}
