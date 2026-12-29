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

/// The fullscreen toolbar lives in a separate AppKit window. Its solid
/// backing is outside the title view and can be created again on rollover.
@MainActor final class FullscreenTitlebar: NSObject {
  private weak var player: NSWindow?
  private weak var row: NSView?
  private weak var clippedHost: CALayer?
  private let clip = CALayer()
  var controlFrame: CGRect? {
    didSet {
      guard controlFrame != oldValue else { return }
      if controlFrame == nil { removeClip() }
      else if let player { refresh(player) }
    }
  }

  func follow(_ window: NSWindow?) {
    let center = NotificationCenter.default
    center.removeObserver(self)
    row = nil
    controlFrame = nil
    player = window
    guard let window else { return }
    // AppKit may not have moved the buttons when fullscreen entry finishes.
    // Resolve the host on the first update as well as later reveals.
    for name in [NSWindow.didUpdateNotification, NSWindow.didChangeOcclusionStateNotification,
                 NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
      center.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: nil)
    }
    refresh(window)
  }

  @objc private func windowChanged(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    refresh(window)
  }

  @objc private func rowMoved(_ notification: Notification) {
    if let host = row?.window { refresh(host) }
  }

  private func removeClip() {
    if clippedHost?.mask === clip { clippedHost?.mask = nil }
    clippedHost = nil
  }

  // AppKit parks the row just above the native tile. When video fills the
  // display that position is visible beside the camera. Clip the stationary
  // host so the row can still slide and receive events in its normal place.
  private func clipControls(in content: NSView, host: NSWindow) {
    guard let controlFrame, let layer = content.layer,
          layer.mask == nil || layer.mask === clip else { return }
    let local = content.convert(host.convertFromScreen(controlFrame), from: nil)
    let visible = local.intersection(content.bounds)
    let frame = visible.isNull ? CGRect.zero : visible
    guard layer.mask !== clip || clip.frame != frame else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if clippedHost !== layer {
      removeClip()
      clippedHost = layer
    }
    clip.backgroundColor = NSColor.white.cgColor
    clip.frame = frame
    layer.mask = clip
    CATransaction.commit()
  }

  private func refresh(_ changed: NSWindow) {
    guard let player, let button = player.standardWindowButton(.closeButton),
          let host = button.window, host !== player, changed === host || changed === player,
          let content = host.contentView,
          let controls = content.subviews.first(where: { button.isDescendant(of: $0) }) else { return }
    clipControls(in: content, host: host)
    if controls !== row {
      let center = NotificationCenter.default
      if let row { center.removeObserver(self, name: NSView.frameDidChangeNotification, object: row) }
      row = controls
      center.addObserver(self, selector: #selector(rowMoved(_:)), name: NSView.frameDidChangeNotification, object: controls)
    }
    guard let layers = content.layer?.sublayers, !controls.bounds.isEmpty else { return }
    // During the slide the background and the controls have different
    // origins. Never touch a view-backed layer, the controls or the film.
    // The fill can arrive before AppKit attaches the row's own backing.
    for layer in layers.prefix(while: { $0 !== controls.layer }) where type(of: layer) == CALayer.self &&
      layer.sublayers?.isEmpty != false &&
      abs(layer.bounds.width - controls.bounds.width) <= 1 &&
      abs(layer.bounds.height - controls.bounds.height) <= 1 &&
      (layer.backgroundColor?.alpha ?? 0) > 0 &&
      !content.subviews.contains(where: { $0.layer === layer }) {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.backgroundColor = nil
      layer.opacity = 0
      CATransaction.commit()
    }
  }
}

extension NSWindow {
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
