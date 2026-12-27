//
//  ShowFolderShelfView.swift
//  yina
//

import Cocoa
import Metal
import QuartzCore
import simd

/// One native control and menu per show. Metal composites their moving faces
/// together. The buttons keep AppKit's target/action and accessibility path.
final class ShowFolderCardView: NSButton {
  // The window server samples the actual desktop only underneath the card.
  // A soft inset keeps the mask inside the slightly tilted Metal silhouette.
  private static func backdropMask(_ metrics: ShowFolderCardMetrics) -> NSImage {
    NSImage(size: metrics.size, flipped: false) { rect in
      for inset in 1...6 {
        let d = CGFloat(inset), radius = CGFloat(metrics.radius) * 0.69 - d
        NSColor.black.withAlphaComponent(1 / (7 - d)).setFill()
        NSBezierPath(roundedRect: rect.insetBy(dx: d, dy: d), xRadius: radius, yRadius: radius).fill()
      }
      return true
    }
  }
  let backdrop = NSVisualEffectView()
  private(set) var metrics = ShowFolderCardMetrics.standard
  private(set) var show: ShowFolder
  private(set) var progress: SIMD4<Float>
  private var light: ShowCardLight
  private(set) var labels: ShowCarouselRenderer.Labels?
  private(set) var source: CGImage?
  fileprivate var spring = ShowCardSpring()
  fileprivate var presentedPose: ShowCardPose?
  fileprivate var move: ShowCardMove?
  private var frameImage: ShowCarouselRenderer.Artwork?
  private var previous: ShowCarouselRenderer.Artwork?
  private var uploading = false
  private var fadeStart = 0.0
  private var fadeDuration = 0.0
  private var developingSince = CACurrentMediaTime()
  private let phase: Float
  fileprivate var stoppedDeveloping: Double?
  fileprivate private(set) var play: Float = 0
  private var playPeak: Float = 0
  private var playVelocity: Float = 0
  private var playCenter: SIMD2<Float>?
  private var playSpring = ShowCardSpring()
  private var press: Float = 0
  fileprivate var playMoving: Bool {
    !isHidden && (playVelocity != 0 || playSpring.moving || (press > 0 && press < 1))
  }
  private var shelf: ShowFolderShelfView? { superview as? ShowFolderShelfView }

  init(show: ShowFolder, target: AnyObject, openAction: Selector, dismissAction: Selector) {
    self.show = show
    phase = Float(UInt(bitPattern: show.identityPath.hashValue) & 0xffff) / 65535 * 2 * .pi
    light = ShowCardLight(identity: show.identityPath)
    progress = ShowFolderCardMetrics.standard.progressTip(for: show)
    super.init(frame: NSRect(origin: .zero, size: ShowFolderCardMetrics.standard.size))
    isHidden = true
    backdrop.material = .sidebar
    backdrop.blendingMode = .behindWindow
    backdrop.state = .active
    backdrop.maskImage = Self.backdropMask(metrics)
    backdrop.isHidden = true
    backdrop.setAccessibilityElement(false)
    focusRingType = .none
    self.target = target
    action = openAction
    identifier = NSUserInterfaceItemIdentifier(show.identityPath)
    let context = NSMenu()
    let dismiss = NSMenuItem(title: "remove", action: dismissAction, keyEquivalent: "")
    dismiss.target = target
    dismiss.representedObject = show.identityPath
    context.addItem(dismiss)
    menu = context
    update(show, renderer: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func update(_ next: ShowFolder, renderer: ShowCarouselRenderer?) {
    if next.resumeURL != show.resumeURL {
      // Episodes from the same show often share an aspect. Keep it until
      // the new frame is available, without showing the previous episode.
      light = ShowCardLight(identity: next.identityPath)
      developingSince = CACurrentMediaTime()
      stoppedDeveloping = nil
      source = nil
      frameImage = nil
      uploading = false
      previous = nil
      fadeDuration = 0
    }
    if labels == nil || next.primaryTitle != show.primaryTitle || next.secondaryTitle != show.secondaryTitle {
      labels = renderer?.labels(for: next, metrics: metrics)
    }
    show = next
    progress = metrics.progressTip(for: next)
    setAccessibilityLabel(show.resumeActionLabel)
    setAccessibilityHelp(show.resumeActionHelp)
    // A working native button also covers machines without a Metal device.
    isBordered = labels == nil
    title = labels == nil ? show.primaryTitle : ""
  }

  func load(_ image: CGImage, with renderer: ShowCarouselRenderer?, on worker: DispatchQueue) {
    guard source !== image || (renderer != nil && frameImage == nil && !uploading) else { return }
    source = image
    stoppedDeveloping = nil
    let next = ShowFolderCardMetrics(image: image)
    if metrics != next {
      if let presentedPose { move = ShowCardMove(from: presentedPose) }
      metrics = next
      backdrop.maskImage = Self.backdropMask(metrics)
      labels = nil
      update(show, renderer: renderer)
      frameImage = nil
      previous = nil
      fadeDuration = 0
    }
    guard let renderer else { return }
    uploading = true
    worker.async { [weak self] in
      let prepared = renderer.artwork(image)
      DispatchQueue.main.async {
        guard let self, self.source === image, let shelf = self.shelf else { return }
        self.uploading = false
        guard var prepared else {
          self.stoppedDeveloping = CACurrentMediaTime()
          shelf.requestFrame()
          return
        }
        self.previous = self.frameImage
        if !prepared.glass.hasColor, let last = self.previous?.glass, last.hasColor {
          prepared.glass = last
          prepared.glass.left.w = 1
          prepared.glass.right.w = 1
        }
        self.frameImage = prepared
        self.fadeDuration = self.previous == nil ? 0.54 : 2
        self.fadeStart = CACurrentMediaTime()
        shelf.requestFrame()
      }
    }
  }

  /// The play piece follows the sphere's actual path, including reversals.
  /// Ignore the slow ambient orbit so the triangle can settle completely.
  private func playBend(for pose: ShowCardPose, elapsed: Double, reduced: Bool) -> SIMD2<Float> {
    guard play > 0, !reduced else {
      playCenter = nil
      playSpring = ShowCardSpring()
      return .zero
    }
    let lens = pose.playLens(play)
    let point = pose.project(SIMD2(lens.x, lens.y) - pose.metrics.halfSize)
    let center = SIMD2(Float(point.x), Float(point.y))
    defer { playCenter = center }
    guard let previous = playCenter, elapsed > 0 else { return .zero }
    let velocity = (center - previous) / (Float(elapsed) * max(0.3, pose.scale))
    let movement = velocity * max(0, 1 - 8 / max(1, simd_length(velocity)))
    playSpring.advance(by: elapsed, dragVelocity: movement, index: pose.index, role: .playPiece)
    return playSpring.offset * 0.006
  }

  func draw(pose: ShowCardPose, time: Double, ambientTime: Double, elapsed: Double, hovered: Bool,
            reduced: Bool) -> ShowCarouselRenderer.Draw? {
    guard let labels else { return nil }
    let pressed = shelf?.pressedButton === self
    let target: Float = hovered ? 1 : 0
    let compression: Float = pressed ? 1 : 0
    press += (compression - press) * (reduced ? 1 : Float(1 - exp(-elapsed * 32)))
    if abs(compression - press) < 0.001 { press = compression }
    if reduced {
      play = target
      playVelocity = 0
    } else if play != target || playVelocity != 0 {
      // Integrate the spring analytically to preserve velocity if the pointer reverses.
      let duration = (hovered ? shelf?.appearDuration : shelf?.disappearDuration) ?? 0.25
      let dt = Float(elapsed), damping = Float((hovered ? 2.65 : 5.9) / duration)
      let omega = damping * (hovered ? 0.88 : 0.68)
      let x = play - target, falloff = exp(-damping * dt)
      let c = cos(omega * dt), s = sin(omega * dt) / omega
      play = target + falloff * (x * c + (playVelocity + damping * x) * s)
      playVelocity = falloff * (playVelocity * c - (damping * playVelocity + (damping * damping + omega * omega) * x) * s)
      if play <= 0 && target == 0 || (abs(play - target) < 0.002 && abs(playVelocity) < 0.05) {
        play = target
        playVelocity = 0
      }
    }
    // Once the ball has come forward, keep it on that side of the glass
    // until it fades away. A quick re-entry resumes at the same depth.
    playPeak = play > 0 ? max(playPeak, min(1, play)) : 0
    let t = reduced || fadeDuration == 0 ? 1 : Float(min(1, max(0, (time - fadeStart) / fadeDuration)))
    if t == 1 { previous = nil; fadeDuration = 0 }
    let saved = progress.x < 0 ? 0 : Float(show.progress)
    let sample = light.sample(saved, at: time, ambientTime: ambientTime, reduced: reduced)
    let sweeping = sample.position != saved
    let tip = sweeping ? metrics.progressTip(at: sample.position) : progress
    let reveal: Float = frameImage == nil ? 0 : previous == nil ? t : 1
    let flow: Float = reduced || reveal == 1 ? 0 : Float(max(0, (stoppedDeveloping ?? time) - developingSince))
    return ShowCarouselRenderer.Draw(pose: pose, labels: labels, image: frameImage,
      previous: previous, blend: t * t * (3 - 2 * t), progress: tip, play: play,
      light: sample.light, sweeping: sweeping, compression: press,
      developing: SIMD4(flow, phase, reveal, stoppedDeveloping == nil ? 1 : 0),
      playBend: playBend(for: pose, elapsed: elapsed, reduced: reduced), playPeak: playPeak)
  }

  override var mouseDownCanMoveWindow: Bool { false }
  override func mouseDown(with event: NSEvent) { shelf?.mouseDown(with: event) }
  override func mouseDragged(with event: NSEvent) { shelf?.mouseDragged(with: event) }
  override func mouseUp(with event: NSEvent) { shelf?.mouseUp(with: event) }
  override func scrollWheel(with event: NSEvent) { shelf?.scrollWheel(with: event) }
}

final class ShowFolderShelfView: NSView, CAMetalDisplayLinkDelegate {
  // Match the visible card area of the borderless preview.
  static let preferredSize = CGSize(width: 800, height: 450)
  private let metalHost = NSView()
  private let surface = CAMetalLayer()
  private let worker = DispatchQueue(label: "YINAWelcomeMetal", qos: .userInitiated)
  private var renderer: ShowCarouselRenderer?
  private var link: CAMetalDisplayLink?
  private var preparing = false
  private var useNativeFallback = false
  private var presented = false
  private var reduced = false
  private var backdropEnabled = true
  private var hdrEnabled = true
  private var expandSDR = false
  private var lowPower = false
  private var tracking: NSTrackingArea?
  private var cards: [ShowFolderCardView] = []
  private var poses: [ShowCardPose] = []
  private var leaving: [ShowFolderCardView] = []
  var hasDepartures: Bool { !leaving.isEmpty }
  var didFinishLastRemoval: (() -> Void)?
  private var hasContent: Bool { !cards.isEmpty || hasDepartures }
  private var motion = ShowCarouselMotion()
  private var scrollExtent = CGRect.null
  private var pointer = SIMD2<Float>(repeating: 0.5)
  private var aim = SIMD2<Float>(repeating: 0.5)
  private var filteredAim = SIMD2<Float>(repeating: 0.5)
  private var attention: Float = 0
  private var inside = false
  private var lastTick = 0.0
  private var drift = ShowCardDrift()
  private var hapticTime = -Double.infinity
  private weak var feltHover: ShowFolderCardView?
  private var touch: (button: ShowFolderCardView, down: NSEvent)?
  fileprivate var pressedButton: ShowFolderCardView? { touch?.button }
  private var windowDrag: ShowCardDrag?
  private weak var grabbed: ShowFolderCardView?
  private var settledWork: (() -> Void)?
  private var playback: (from: ShowCardPose, to: ShowCardPose, start: Double)?
  var fitWindow: ((CGRect) -> Void)?
  private weak var selected: ShowFolderCardView?
  private weak var hover: ShowFolderCardView?
  fileprivate private(set) var appearDuration = 0.25
  fileprivate private(set) var disappearDuration = 0.3

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override var acceptsFirstResponder: Bool { true }
  var selectedIdentity: String? {
    motion.selectedIndex(count: cards.count).map { cards[$0].show.identityPath }
  }

  private var interacting: Bool {
    motion.moving || touch != nil || windowDrag != nil ||
      playback != nil || hasDepartures || cards.contains { $0.spring.moving || $0.move != nil }
  }

  var openingVideo: Bool { playback != nil }

  func focusForPlayback(_ url: URL) -> (frame: CGRect, radius: CGFloat)? {
    guard let window, window.isVisible, !reduced, renderer != nil, !isHidden,
          let from = poses.first(where: { cards[$0.index].show.resumeURL == url }) else { return nil }
    let to = from.playbackTarget(in: bounds)
    fitWindow?(poses.reduce(to.frame.integral) { $0.union($1.frame.integral) })
    playback = (from, to, CACurrentMediaTime())
    inside = false
    settledWork = nil
    requestFrame()
    let frame = window.convertToScreen(convert(to.frame, to: nil))
    // Leave the original Metal bevel visible around the live image.
    let radius = CGFloat(to.metrics.radius * to.scale) * 0.69
    return (frame.insetBy(dx: 1.5, dy: 1.5).integral, max(0, radius - 1.5))
  }

  /// Merge only the latest discovery batch, after the gesture finishes.
  func whenSettled(_ work: @escaping () -> Void) {
    settledWork = nil
    if interacting {
      settledWork = work
      requestFrame()
    } else {
      work()
    }
  }

  private func finishInteraction() {
    guard settledWork != nil, !interacting else { return }
    // A reload can replace the card array. Never do that inside a draw.
    DispatchQueue.main.async { [weak self] in
      guard let self, let work = self.settledWork, !self.interacting else { return }
      self.settledWork = nil
      work()
    }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    metalHost.frame = bounds
    metalHost.autoresizingMask = [.width, .height]
    metalHost.wantsLayer = true
    metalHost.setAccessibilityElement(false)
    addSubview(metalHost)
    surface.isOpaque = false
    surface.pixelFormat = ShowCarouselRenderer.surfaceFormat
    surface.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    surface.framebufferOnly = true
    surface.maximumDrawableCount = 3
    surface.isHidden = true
    metalHost.layer?.addSublayer(surface)
    NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged),
      name: UserDefaults.didChangeNotification, object: AppEnvironment.defaults)
    for name in [NSWindow.didChangeScreenNotification, NSApplication.didChangeScreenParametersNotification,
                 .NSProcessInfoPowerStateDidChange] {
      NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged), name: name, object: nil)
    }
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(preferencesChanged),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    updatePreferences()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  @objc nonisolated private func preferencesChanged() {
    DispatchQueue.main.async { [weak self] in self?.updatePreferences() }
  }

  private func updatePreferences() {
    let defaults = AppEnvironment.defaults
    reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || defaults.bool(forKey: "disableAnimations")
    backdropEnabled = !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    hdrEnabled = defaults.object(forKey: "enableHdrSupport") as? Bool ?? true
    lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    expandSDR = (defaults.object(forKey: "enableToneMapping") as? Bool ?? true) && !lowPower
    updateDynamicRange()
    appearDuration = min(0.75, max(0.05, defaults.object(forKey: "oscDissolveAppearDuration") as? Double ?? 0.25))
    disappearDuration = min(1, max(0.05, defaults.object(forKey: "oscDissolveDisappearDuration") as? Double ?? 0.3))
    requestFrame()
  }

  override func layout() {
    super.layout()
    updateSurface()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateDynamicRange()
    updateSurface()
  }

  private func updateDynamicRange() {
    // Opt in using potential headroom. Current headroom can start at one
    // until an EDR surface is visible, and changes with display brightness.
    let available = (window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
    let high = presented && hasContent && hdrEnabled && available
    surface.wantsExtendedDynamicRangeContent = high
    surface.preferredDynamicRange = high ? .high : .standard
    metalHost.layer?.preferredDynamicRange = high ? .high : .standard
  }

  private func updateSurface() {
    guard !bounds.isEmpty else { return }
    let scale = window?.backingScaleFactor ?? 2
    guard surface.frame != bounds || surface.contentsScale != scale else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    surface.frame = bounds
    surface.contentsScale = scale
    surface.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
    CATransaction.commit()
    requestFrame()
  }

  func setPresented(_ visible: Bool) {
    presented = visible
    updateDynamicRange()
    guard visible, hasContent else {
      link?.invalidate()
      link = nil
      surface.isHidden = true
      renderer?.releaseBlurSurfaces()
      lastTick = 0
      scrollExtent = .null
      touch = nil
      windowDrag = nil
      grabbed = nil
      for card in cards { card.spring = ShowCardSpring() }
      if hasDepartures {
        for card in leaving { detach(card) }
        leaving.removeAll()
        if cards.isEmpty { notifyIfEmpty() }
      }
      inside = false
      attention = 0
      hover = nil
      motion.reset(to: motion.selectedIndex(count: cards.count) ?? 0)
      feltHover = nil
      return
    }
    if renderer == nil && !preparing && !useNativeFallback {
      preparing = true
      let url = Bundle.main.url(forResource: "ShowCarousel", withExtension: "metal")
      worker.async { [weak self] in
        do {
          let renderer = try url.flatMap { try ShowCarouselRenderer(source: $0) }
          DispatchQueue.main.async { self?.install(renderer) }
        } catch {
          NSLog("Welcome Metal pipeline: %@", error.localizedDescription)
          DispatchQueue.main.async { self?.install(nil) }
        }
      }
    }
    if let renderer, link == nil {
      surface.device = renderer.device
      updateSurface()
      surface.isHidden = false
      let display = CAMetalDisplayLink(metalLayer: surface)
      display.delegate = self
      display.preferredFrameLatency = 1
      link = display
      display.add(to: .main, forMode: .common)
    }
    requestFrame()
  }

  func install(_ renderer: ShowCarouselRenderer?) {
    preparing = false
    useNativeFallback = renderer == nil
    self.renderer = renderer
    for card in cards {
      card.update(card.show, renderer: renderer)
      if let image = card.source { card.load(image, with: renderer, on: worker) }
    }
    setPresented(presented)
  }

  private func refreshRate(active: Bool) {
    guard let link else { return }
    // The glass, light and orbit keep moving between gestures. Use the same
    // cadence through hover, scroll and release without a 30 Hz first tick.
    let maximum = Float(window?.screen?.maximumFramesPerSecond ?? 60)
    let limit: Float = lowPower ? (active ? 60 : 15) : 120
    let fps = min(maximum > 0 ? maximum : 60, limit)
    if link.preferredFrameRateRange.preferred != fps {
      link.preferredFrameRateRange = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
    }
  }

  fileprivate func requestFrame() {
    guard presented, hasContent, !preparing else { return }
    if renderer == nil {
      _ = scene(at: CACurrentMediaTime())
      return
    }
    refreshRate(active: true)
    link?.isPaused = false
  }

  nonisolated func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
    // The link is scheduled only on the main run loop in common modes.
    MainActor.assumeIsolated {
      guard self.link === link, presented, let renderer else { return }
      let drawable = update.drawable
      let draws = scene(at: update.targetPresentationTimestamp)
      let screen = window?.screen
      let range = OSCExtendedDynamicRange.headroom(
        hdrEnabled: surface.wantsExtendedDynamicRangeContent,
        currentDisplayHeadroom: screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1,
        potentialDisplayHeadroom: screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1,
        renderedContentHeadroom: 1)
      let headroom = Float(range)
      guard let buffer = renderer.encode(draws, size: bounds.size, into: drawable.texture,
                                         backdrop: backdropEnabled, headroom: headroom, expandSDR: expandSDR) else { return }
      buffer.present(drawable)
      buffer.commit()
      let active = interacting || abs(attention - (inside ? 1 : 0)) > 0.001 ||
        simd_distance_squared(pointer, aim) > 0.000001 ||
        cards.contains { $0.playMoving } || draws.contains {
          $0.sweeping || $0.blend < 1 || (!reduced && $0.developing.z < 1 && $0.developing.w > 0 && $0.developing.x < 2)
        }
      refreshRate(active: active)
      link.isPaused = reduced && !active
    }
  }

  func scene(at time: Double) -> [ShowCarouselRenderer.Draw] {
    let dt = lastTick > 0 ? min(0.064, max(0, time - lastTick)) : 1 / 60
    lastTick = time
    let instantaneous = reduced || renderer == nil
    // Display-link timestamps can be several frames ahead of scroll input.
    // Age the finger velocity on the input clock, not the presentation clock.
    motion.advance(by: dt, count: cards.count, reduced: instantaneous, at: CACurrentMediaTime())
    if !instantaneous { drift.advance(by: dt, dragging: windowDrag != nil) }
    var dragVelocity = SIMD2<Float>.zero
    if var drag = windowDrag {
      // AppKit can deliver mouse-up between display ticks, or the window
      // server can own it. Consume the final movement in either case.
      if !instantaneous {
        drag.sample(drag.releasePoint ?? NSEvent.mouseLocation, elapsed: dt)
        dragVelocity = drag.velocity
      }
      windowDrag = drag.releasePoint != nil || NSEvent.pressedMouseButtons & 1 == 0 ? nil : drag
    }
    for (index, card) in cards.enumerated() {
      if instantaneous {
        card.spring = ShowCardSpring()
      } else {
        card.spring.advance(by: dt, dragVelocity: dragVelocity, index: index,
                            role: card === grabbed ? .held : .trailing)
      }
    }
    let settling = windowDrag != nil || cards.contains { $0.spring.moving }
    if !settling { grabbed = nil }
    // Give the light some inertia independently of direct finger travel.
    // Two exponential filters avoid sudden changes of direction on entry.
    let response = instantaneous ? 1 : Float(1 - exp(-11 * dt))
    filteredAim += (aim - filteredAim) * (instantaneous ? 1 : Float(1 - exp(-23 * dt)))
    pointer += (filteredAim - pointer) * response
    attention += ((inside ? 1 : 0) - attention) * response
    poses = ShowCarouselLayout.poses(count: cards.count, size: bounds.size, motion: motion,
                                    pointer: pointer, attention: attention,
                                    time: drift.time, reduced: instantaneous,
                                    displacement: { cards[$0].spring.offset }, play: { cards[$0].play },
                                    metrics: { cards[$0].metrics })
    var extent = CGRect.null
    var repositioning = false
    for i in poses.indices {
      let target = poses[i]
      let card = cards[target.index]
      guard !instantaneous, var move = card.move else { card.move = nil; continue }
      let t = move.sample(at: time, leaving: false)
      let from = move.from ?? target.recessed(leaving: false)
      extent = extent.union(target.frame.integral).union(from.frame.integral)
      card.move = t == 1 ? nil : move
      poses[i] = target.moving(from: from, fraction: t)
      repositioning = true
    }
    if repositioning { poses.sort { $0.scale < $1.scale } }
    if let playback {
      let t = Float(min(1, max(0, (time - playback.start) / 0.16)))
      poses.removeAll { $0.index == playback.from.index }
      poses.append(playback.from.approaching(playback.to, fraction: 1 - pow(1 - t, 3)))
    }
    // Keep hover through the card's own bobbing at the pointer boundary.
    if !inside || windowDrag != nil || motion.moving || playback != nil {
      hover = nil
    } else if let touch {
      hover = touch.button
    } else if !poses.contains(where: { pose in
      let card = cards[pose.index]
      return card === hover && (pose.contains(mousePoint, margin: 5) || pose.containsPlay(mousePoint, amount: card.play))
    }) {
      hover = card(at: mousePoint)
    }
    let next = motion.selectedIndex(count: cards.count).map { cards[$0] }
    if next !== selected {
      selected?.setAccessibilityValue(0)
      next?.setAccessibilityValue(1)
      selected = next
    }
    func draw(_ card: ShowFolderCardView, _ pose: ShowCardPose) -> ShowCarouselRenderer.Draw? {
      card.presentedPose = pose
      let frame = pose.frame.integral
      if pose.alpha > 0.01 { extent = extent.union(frame) }
      if card.frame != frame { card.frame = frame }
      // Once the Metal face is opaque, retire the desktop material. Its
      // native mask would otherwise cut a hard shape through the defocus.
      let materialAlpha = pose.alpha * max(0, min(1, (2.7 - pose.blur) / 1.5))
      let blur = backdropEnabled && renderer != nil && materialAlpha > 0.01
      if card.backdrop.isHidden == blur { card.backdrop.isHidden = !blur }
      if blur {
        if card.backdrop.frame != frame { card.backdrop.frame = frame }
        let opacity = CGFloat(materialAlpha)
        if card.backdrop.alphaValue != opacity { card.backdrop.alphaValue = opacity }
      }
      return card.draw(pose: pose, time: time, ambientTime: drift.time, elapsed: dt,
                       hovered: card === hover, reduced: instantaneous)
    }
    var visible: UInt32 = 0
    var draws = poses.compactMap { pose -> ShowCarouselRenderer.Draw? in
      let card = cards[pose.index]
      visible |= 1 << pose.index
      if card.isHidden { card.isHidden = false }
      return draw(card, pose)
    }
    for (i, card) in cards.enumerated() where visible & (1 << i) == 0 {
      card.move = nil
      card.presentedPose = nil
      if !card.isHidden { card.isHidden = true; card.backdrop.isHidden = true }
    }
    if hasDepartures {
      for i in leaving.indices.reversed() {
        let card = leaving[i]
        if !instantaneous, var move = card.move, let from = move.from {
          let t = move.sample(at: time, leaving: true)
          if t < 1 {
            card.move = move
            extent = extent.union(from.frame.integral)
            if let item = draw(card, from.recessed(leaving: true).moving(from: from, fraction: t)) {
              draws.append(item)
            }
            continue
          }
        }
        detach(card)
        leaving.remove(at: i)
      }
      draws.sort { $0.pose.scale < $1.pose.scale }
      if !hasContent { notifyIfEmpty() }
    }
    // Expand only as needed during a swipe. Shrinking and re-expanding on
    // each turn forces synchronous window resizes in the middle of a flick.
    scrollExtent = motion.moving ? scrollExtent.union(extent) : .null
    if !extent.isNull, !settling, touch == nil, playback == nil {
      fitWindow?(scrollExtent.isNull ? extent : scrollExtent)
    }
    finishInteraction()
    return draws
  }

  private func detach(_ card: ShowFolderCardView) {
    card.backdrop.removeFromSuperview()
    card.removeFromSuperview()
  }

  private func notifyIfEmpty() {
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.hasContent else { return }
      self.setPresented(false)
      self.didFinishLastRemoval?()
    }
  }

  func reload(shows: [ShowFolder], target: AnyObject, openAction: Selector, dismissAction: Selector) {
    if shows.isEmpty { settledWork = nil; playback = nil }
    let paths = shows.map(\.identityPath)
    let changed = paths != cards.map { $0.show.identityPath }
    let selectedPath = selectedIdentity
    let index = motion.selectedIndex(count: cards.count) ?? 0
    var existing = Dictionary(uniqueKeysWithValues: cards.map { ($0.show.identityPath, $0) })
    // A fast remove/restore reverses from the last visible pose, reusing
    // the texture and the existing native button. Retirees cannot be clicked.
    for i in leaving.indices.reversed() where paths.contains(leaving[i].show.identityPath) {
      let card = leaving.remove(at: i)
      existing[card.show.identityPath] = card
    }
    var arrivals = 0
    cards = shows.map { show in
      let card = existing.removeValue(forKey: show.identityPath) ??
        ShowFolderCardView(show: show, target: target, openAction: openAction, dismissAction: dismissAction)
      if card.superview == nil {
        addSubview(card.backdrop, positioned: .below, relativeTo: metalHost)
        addSubview(card)
      }
      if changed {
        let from = card.presentedPose
        card.move = ShowCardMove(from: from, delay: from == nil ? 0.028 * Double(min(arrivals, 4)) : 0)
        if from == nil { arrivals += 1 }
      }
      card.update(show, renderer: renderer)
      return card
    }
    for card in existing.values {
      if presented, renderer != nil, !reduced, let pose = card.presentedPose, pose.alpha > 0.01 {
        card.isHidden = true
        card.move = ShowCardMove(from: pose)
        leaving.append(card)
      } else {
        detach(card)
      }
    }
    if changed {
      poses = []
      touch = nil
      motion.reset(to: selectedPath.flatMap { paths.firstIndex(of: $0) } ?? min(index, max(0, cards.count - 1)))
    }
    setPresented(presented)
  }

  func setThumbnail(_ artwork: ShowFolderCardArtwork, for show: ShowFolder) {
    cards.first { $0.show == show }?.load(artwork.image, with: renderer, on: worker)
  }

  func artworkUnavailable(for show: ShowFolder) {
    guard let card = cards.first(where: { $0.show == show }), card.source == nil else { return }
    card.stoppedDeveloping = CACurrentMediaTime()
    requestFrame()
  }

  func step(_ delta: Int) {
    guard cards.count > 1 else { return }
    motion.step(delta)
    requestFrame()
  }

  private func card(at point: CGPoint) -> ShowFolderCardView? {
    poses.last { pose in
      pose.contains(point) || pose.containsPlay(point, amount: cards[pose.index].play)
    }.map { cards[$0.index] }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard !isHidden, bounds.contains(local), !cards.isEmpty else { return nil }
    return card(at: local) ?? self
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                              owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  private var mousePoint = CGPoint.zero
  override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
  override func mouseExited(with event: NSEvent) {
    inside = false
    feltHover = nil
    requestFrame()
  }
  override func mouseMoved(with event: NSEvent) {
    guard !bounds.isEmpty, windowDrag == nil else { return }
    mousePoint = convert(event.locationInWindow, from: nil)
    inside = bounds.contains(mousePoint)
    // Move the anchor only once the pointer takes up the slack. Hit testing
    // still uses the raw pointer, with no latency on a click or drag.
    let view = SIMD2(Float(bounds.width), Float(bounds.height))
    let next = SIMD2(Float(mousePoint.x), Float(mousePoint.y)) / view
    let distance = simd_length((next - aim) * view)
    let slack = max(3, view.y * 0.011)
    if distance > slack { aim += (next - aim) * (1 - slack / distance) }
    requestFrame()
    // Only actual pointer movement can trigger this. Drifting artwork, the
    // spring, and crossing a stationary cursor never pulse the trackpad.
    guard event.type == .mouseMoved, !reduced, touch == nil, !motion.moving else { return }
    guard let pose = poses.last(where: { $0.depth < 0.2 && $0.contains(mousePoint) }) else {
      feltHover = nil
      return
    }
    let card = cards[pose.index]
    if feltHover !== card, simd_length_squared(pose.parallax) > 0.04 {
      feltHover = card
      haptic(.alignment, time: event.timestamp, interval: 0.32)
    }
  }

  private var stride: CGFloat { max(1, bounds.width * 0.347) }

  private func haptic(_ pattern: NSHapticFeedbackManager.FeedbackPattern, time: Double, interval: Double) {
    guard window?.isKeyWindow == true, time - hapticTime >= interval else { return }
    hapticTime = time
    NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
  }

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    guard let button = card(at: point) else { beginWindowDrag(event, card: nil); return }
    touch = (button, event)
    requestFrame()
  }

  private func beginWindowDrag(_ event: NSEvent, card: ShowFolderCardView?) {
    guard let window else { return }
    touch = nil
    grabbed = card
    inside = false
    windowDrag = ShowCardDrag(at: window.convertPoint(toScreen: event.locationInWindow))
    requestFrame()
    // The window server owns the drag and need not deliver a mouse-up.
    window.performDrag(with: event)
  }

  override func mouseDragged(with event: NSEvent) {
    guard let touch else { return }
    let start = touch.down.locationInWindow, now = event.locationInWindow
    guard hypot(now.x - start.x, now.y - start.y) > 3 else { return }
    beginWindowDrag(touch.down, card: touch.button)
  }

  override func mouseUp(with event: NSEvent) {
    if windowDrag != nil {
      windowDrag?.releasePoint = NSEvent.mouseLocation
      requestFrame()
      return
    }
    guard let touch else { return }
    self.touch = nil
    requestFrame()
    // The card can turn under a stationary pointer after mouse-down. A
    // window drag has already cleared touch, so keep that original hit.
    let down = touch.down.locationInWindow, up = event.locationInWindow
    if hypot(up.x - down.x, up.y - down.y) <= 3 || card(at: convert(up, from: nil)) === touch.button {
      touch.button.sendAction(touch.button.action, to: touch.button.target)
    }
    finishInteraction()
  }

  override func scrollWheel(with event: NSEvent) {
    // Predict the end of finger travel ourselves. Applying AppKit's inertial
    // deltas as well would advance a second time after the spring had landed.
    guard cards.count > 1, event.momentumPhase.isEmpty else { return }
    let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
    if !event.hasPreciseScrollingDeltas {
      let delta = abs(dx) >= abs(dy) ? dx : dy
      if delta != 0 { step(delta < 0 ? 1 : -1) }
      return
    }
    if dx != 0 || dy != 0,
       let crossing = motion.scroll(by: SIMD2(dx, dy), stride: stride, at: event.timestamp,
                                    began: event.phase.contains(.began), phased: !event.phase.isEmpty) {
      haptic(crossing == .nudge ? .alignment : .levelChange, time: event.timestamp, interval: 0.065)
    }
    if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
      motion.end(at: event.timestamp, cancelled: event.phase.contains(.cancelled))
    }
    requestFrame()
  }
}
