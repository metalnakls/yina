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
  let backdrop = NSView()
  private let material = NSGlassEffectView()
  private let silhouette = CAShapeLayer()
  private var mask: ShowCarouselRenderer.LabelMask?
  private var still: CALayer?
  private var stillPicture: CGImage?
  fileprivate var hasStill: Bool { still != nil }

  // Match cardDistance in ShowCarousel.metal all the way to the rim.
  // The mask clips the blur. The glass itself supplies the translucency.
  private func updateSilhouette() {
    let half = metrics.halfSize, flat = half - metrics.radius
    let corners = [flat, SIMD2(-flat.x, flat.y), -flat, SIMD2(flat.x, -flat.y)]
    let path = CGMutablePath()
    for (index, corner) in corners.enumerated() {
      // Sample x³ + y³ = radius³ once per size, then project the same path.
      for step in 0...32 {
        let angle = (Float(index) + Float(step) / 32) * (.pi / 2)
        let ray = SIMD2(cos(angle), sin(angle))
        let distance = metrics.radius / cbrt(simd_dot(ray * ray, simd_abs(ray)))
        let p = half + corner + ray * distance
        let point = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
        if path.isEmpty { path.move(to: point) } else { path.addLine(to: point) }
      }
    }
    path.closeSubpath()
    silhouette.bounds = CGRect(origin: .zero, size: metrics.size)
    silhouette.path = path
  }

  // Keep the system glass's own curved edge outside the mask. The shelf
  // is flipped, the backing view is not.
  fileprivate func placeBackdrop(_ pose: ShowCardPose, in bounds: CGRect) {
    let frame = bounds.insetBy(dx: -material.cornerRadius, dy: -material.cornerRadius)
    if backdrop.frame != frame { backdrop.frame = frame }
    let (a, b, c) = pose.projection.columns
    let x = a - c * a.z, y = b - c * b.z
    silhouette.position = CGPoint(x: CGFloat(c.x) - frame.minX, y: frame.maxY - CGFloat(c.y))
    silhouette.transform = CATransform3D(
      m11: CGFloat(x.x), m12: -CGFloat(x.y), m13: 0, m14: CGFloat(a.z),
      m21: -CGFloat(y.x), m22: CGFloat(y.y), m23: 0, m24: -CGFloat(b.z),
      m31: 0, m32: 0, m33: 1, m34: 0,
      m41: 0, m42: 0, m43: 0, m44: 1)
    if let still {
      still.position = silhouette.position
      still.transform = silhouette.transform
      for overlay in still.sublayers ?? [] { overlay.opacity = pose.labelOpacity }
    }
  }

  // A cached face uses the same button, projection, silhouette and text mask
  // as the moving card. Only its backing changes at the first presentation.
  fileprivate func placeStill() {
    guard still == nil, let stillPicture, let layer = backdrop.layer else { return }
    let face = CALayer()
    face.actions = ["position": NSNull(), "transform": NSNull(), "zPosition": NSNull(), "opacity": NSNull()]
    face.bounds = silhouette.bounds
    face.contents = stillPicture
    face.contentsGravity = .resizeAspectFill
    face.preferredDynamicRange = .high
    face.masksToBounds = true
    let shade = CAGradientLayer()
    shade.frame = face.bounds
    shade.actions = ["opacity": NSNull()]
    shade.colors = [NSColor.black.withAlphaComponent(0.48).cgColor, NSColor.clear.cgColor]
    shade.startPoint = CGPoint(x: 0.5, y: 0)
    shade.endPoint = CGPoint(x: 0.5, y: 0.5)
    face.addSublayer(shade)
    if mask == nil { mask = ShowCarouselRenderer.labelMask(for: show, metrics: metrics) }
    let title = CALayer()
    title.actions = ["opacity": NSNull()]
    title.frame = face.bounds
    title.contents = mask?.overlay(inset: metrics.inset)
    title.shadowOpacity = 0.65
    title.shadowRadius = 1
    title.shadowOffset = CGSize(width: 0, height: -0.5)
    face.addSublayer(title)
    let rim = CAShapeLayer()
    rim.frame = face.bounds
    rim.path = silhouette.path
    rim.fillColor = nil
    rim.strokeColor = NSColor.white.withAlphaComponent(0.23).cgColor
    rim.lineWidth = 1.65
    rim.contentsScale = silhouette.contentsScale
    face.addSublayer(rim)
    layer.addSublayer(face)
    still = face
  }

  fileprivate func retireStill() {
    still?.removeFromSuperlayer()
    still = nil
    stillPicture = nil
    mask = nil
  }

  fileprivate func retireStill(whenPresented drawable: CAMetalDrawable, image: ShowCarouselRenderer.Artwork?) {
    guard let still, let image, image.texture === frameImage?.texture else { return }
    drawable.addPresentedHandler { [weak self, weak still] frame in
      guard frame.presentedTime > 0 else { return }
      DispatchQueue.main.async {
        guard let self, let still, still === self.still else { return }
        self.retireStill()
      }
    }
  }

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
  private var picture = ShowCardPicture()
  fileprivate func playbackPicture(_ white: ShowCarouselRenderer.VideoWhite) -> CGImage? {
    // Neutral cards can pass the original 960px image straight to the
    // player. Otherwise carry the corrections already applied to the face.
    if let stillPicture { return stillPicture }
    if picture == ShowCardPicture() { return source.map { white.cover($0) } }
    return (frameImage?.picture() ?? source).map { white.cover($0) }
  }
  private var uploading = false
  private var revealStart: Double?
  // Only a confirmed miss enters the material sequence. Keep this flag
  // through renderer installation and the asynchronous texture upload.
  fileprivate var restoringArtwork = false
  private var refreshStart = 0.0
  fileprivate var exposure: ShowCarouselRenderer.Exposure
  private let phase = Float.random(in: 0..<(2 * .pi))
  fileprivate let rearOffset = SIMD3<Float>.random(in: -1...1)
  private var exposureAge = 0.0
  private var exposureTime = 0.0
  fileprivate var exposureStopped = false
  fileprivate private(set) var play: Float = 0
  private var playVelocity: Float = 0
  private var playCenter: SIMD2<Float>?
  private var playSpring = ShowCardSpring()
  private var press: Float = 0
  fileprivate var playMoving: Bool {
    !isHidden && (playVelocity != 0 || playSpring.moving || (press > 0 && press < 1))
  }
  private var shelf: ShowFolderShelfView? { superview as? ShowFolderShelfView }

  init(show: ShowFolder, exposure: ShowCarouselRenderer.Exposure, target: AnyObject,
       openAction: Selector, dismissAction: Selector) {
    self.show = show
    self.exposure = exposure
    light = ShowCardLight(identity: show.identityPath)
    let initial = ShowCardFraming.saved[show.framingID].map { ShowFolderCardMetrics(aspect: $0.aspect) } ?? .standard
    metrics = initial
    progress = initial.progressTip(for: show)
    super.init(frame: NSRect(origin: .zero, size: initial.size))
    isHidden = true
    backdrop.wantsLayer = true
    material.style = .clear
    material.cornerRadius = 26
    material.frame = backdrop.bounds
    material.autoresizingMask = [.width, .height]
    backdrop.addSubview(material)
    silhouette.contentsScale = 3
    silhouette.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "transform": NSNull()]
    backdrop.layer?.mask = silhouette
    updateSilhouette()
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
    isBordered = false
    title = ""
    update(show)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func update(_ next: ShowFolder) {
    if next.resumeURL != show.resumeURL || next.thumbnailCacheName != show.thumbnailCacheName ||
        !next.matchesArtwork(show.artworkTime) {
      // Episodes from the same show often share an aspect. Keep it until
      // the new frame is available, without showing the previous episode.
      light = ShowCardLight(identity: next.identityPath)
      exposureTime = 0
      exposureAge = 0
      exposureStopped = false
      source = nil
      retireStill()
      frameImage = nil
      uploading = false
      previous = nil
      revealStart = nil
      restoringArtwork = false
    }
    if next.primaryTitle != show.primaryTitle || next.secondaryTitle != show.secondaryTitle {
      labels = nil
      mask = nil
      still?.removeFromSuperlayer()
      still = nil
    }
    show = next
    progress = metrics.progressTip(for: next)
    setAccessibilityLabel(show.resumeActionLabel)
    setAccessibilityHelp(show.resumeActionHelp)
  }

  fileprivate func prepareLabels(_ renderer: ShowCarouselRenderer) {
    guard labels == nil else { return }
    if let mask {
      labels = renderer.labels(from: mask)
      self.mask = nil
    } else {
      labels = renderer.labels(for: show, metrics: metrics)
    }
  }

  func load(_ image: CGImage, with renderer: ShowCarouselRenderer?, on worker: DispatchQueue) {
    let settings = ShowCardPicture.saved[show.thumbnailCacheName] ?? .configured
    guard source !== image || picture != settings || (renderer != nil && frameImage == nil && !uploading) else { return }
    let fresh = source !== image || picture != settings
    source = image
    picture = settings
    exposureStopped = false
    let next = ShowFolderCardMetrics(image: image)
    if metrics != next {
      if let presentedPose, presentedPose.alpha > 0.02 { move = ShowCardMove(from: presentedPose) }
      metrics = next
      updateSilhouette()
      labels = nil
      mask = nil
      update(show)
      frameImage = nil
      previous = nil
      revealStart = nil
    }
    if fresh, renderer == nil, let shelf {
      let white = shelf.videoWhite
      worker.async { [weak self] in
        let adjusted = settings.applying(to: image)
        let photo = white.cover(adjusted, midtones: settings.midtones ?? 0)
        DispatchQueue.main.async {
          guard let self, self.source === image, self.picture == settings, self.frameImage == nil,
                let shelf = self.shelf else { return }
          self.retireStill()
          self.stillPicture = photo
          shelf.requestFrame()
        }
      }
    }
    guard let renderer else { return }
    uploading = true
    worker.async { [weak self] in
      let prepared = renderer.artwork(settings.applying(to: image), midtones: settings.midtones ?? 0)
      DispatchQueue.main.async {
        guard let self, self.source === image, self.picture == settings, let shelf = self.shelf else { return }
        self.uploading = false
        guard let prepared else {
          self.restoringArtwork = false
          self.exposureStopped = true
          shelf.requestFrame()
          return
        }
        // A fresh decode can replace a cached frame before or during
        // its reveal. Keep the reveal on its original display clock.
        self.previous = self.revealStart == nil ? nil : self.frameImage
        self.refreshStart = CACurrentMediaTime()
        self.frameImage = prepared
        if self.restoringArtwork {
          self.restoringArtwork = false
          self.revealStart = self.refreshStart - self.exposure.revealDuration
          self.previous = nil
        }
        shelf.requestFrame()
      }
    }
  }

  // Uploads may finish before the first drawable or while the shelf is covered.
  fileprivate func beginReveal(at time: Double) -> Bool {
    guard frameImage != nil, revealStart == nil else { return false }
    revealStart = time
    return true
  }

  // A card can return from outside the ten visible slots mid-reveal.
  // Preserve its progress even when the free material runs at another pace.
  fileprivate func reserveExposure(in taken: inout Set<ShowCarouselRenderer.Exposure>, at time: Double) {
    guard !taken.insert(exposure).inserted,
          let next = ShowCarouselRenderer.Exposure.allCases.filter({ !taken.contains($0) }).randomElement() else {
      return
    }
    if let start = revealStart {
      let progress = (time - start) / exposure.revealDuration
      revealStart = time - progress * next.revealDuration
    }
    exposure = next
    taken.insert(next)
  }

  /// Integrate the speed, preserving the phase even when a swipe reverses.
  /// The far side moves at 5% of the foreground rate.
  private func advanceExposure(by elapsed: Double, depth: Float) {
    let d = min(1, max(0, (Double(depth) - 0.05) / 0.43))
    let near = 1 - d * d * (3 - 2 * d)
    let step = elapsed * (0.05 + 0.95 * near * near)
    exposureAge += step
    exposureTime += step * exposure.pace(at: exposureAge, phase: Double(phase))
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
    if reduced, frameImage != nil { revealStart = time - exposure.revealDuration }
    let age = max(0, time - (revealStart ?? time))
    let reveal = Float(min(1, age / exposure.revealDuration))
    let t = reduced || previous == nil ? 1 : Float(min(1, max(0, (time - refreshStart) / ShowCardPose.focusDuration)))
    if t == 1 { previous = nil }
    let saved = progress.x < 0 ? 0 : Float(show.progress)
    let sample = light.sample(saved, at: time, ambientTime: ambientTime, reduced: reduced)
    let sweeping = sample.position != saved
    let tip = sweeping ? metrics.progressTip(at: sample.position) : progress
    if reveal < 1, !reduced, !exposureStopped {
      advanceExposure(by: elapsed, depth: pose.depth)
    }
    return ShowCarouselRenderer.Draw(pose: pose, labels: labels, image: frameImage,
      previous: previous, blend: t * t * (3 - 2 * t), progress: tip, play: play,
      light: sample.light, sweeping: sweeping, compression: press,
      developing: SIMD4(Float(exposureTime), phase, reveal, exposureStopped ? 0 : 1),
      exposure: exposure, playBend: playBend(for: pose, elapsed: elapsed, reduced: reduced))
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

  // This pane has no movie, artwork request or display link. The entire
  // glass is a native button, including when the shelf has just emptied.
  static func installEmptyCard(_ glass: NSGlassEffectView, in parent: NSView, target: AnyObject?, action: Selector) {
    let metrics = ShowFolderCardMetrics.standard
    let button = NSButton(title: "", target: target, action: action)
    button.isBordered = false
    button.keyEquivalent = "\r"
    button.setAccessibilityLabel(NSLocalizedString("alert.choose_media_file.title", value: "Choose Media File",
                                                  comment: "Choose Media File"))
    glass.contentView = button
    glass.style = .clear
    glass.cornerRadius = CGFloat(metrics.radius) * 0.69
    glass.translatesAutoresizingMaskIntoConstraints = false
    glass.isHidden = true
    parent.addSubview(glass)
    NSLayoutConstraint.activate([
      glass.widthAnchor.constraint(equalToConstant: metrics.size.width),
      glass.heightAnchor.constraint(equalToConstant: metrics.size.height),
      glass.centerXAnchor.constraint(equalTo: parent.centerXAnchor),
      glass.centerYAnchor.constraint(equalTo: parent.centerYAnchor)
    ])
  }

  private let metalHost = NSView()
  private var surface = CAMetalLayer()
  private let worker = DispatchQueue(label: "YINAWelcomeMetal", qos: .userInitiated)
  private var renderer: ShowCarouselRenderer?
  private var link: CAMetalDisplayLink?
  private var focusLink: CADisplayLink?
  private var preparing = false
  private var useNativeFallback = false
  private var presented = false
  private var coveredAt: Double?
  private var reduced = false
  private var backdropEnabled = true
  private var hdrEnabled = true
  private var toneMapping = false
  fileprivate var videoWhite: ShowCarouselRenderer.VideoWhite {
    let edr = surface.wantsExtendedDynamicRangeContent
    return ShowCarouselRenderer.VideoWhite(hdr: edr, sdr: edr && toneMapping && !lowPower)
  }
  private var lowPower = false
  private var tracking: NSTrackingArea?
  private var cards: [ShowFolderCardView] = []
  private var arrivalTime = 0.0
  private var revealTime = 0.0
  private var introStart: Double?
  private var quitStart: Double?
  static let quitDuration = 0.21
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
  private(set) var commandClick = false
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

  func blurForQuit() -> Bool {
    guard presented, !reduced, link != nil, hasContent, !openingVideo, quitStart == nil else { return false }
    quitStart = CACurrentMediaTime()
    requestFrame()
    return true
  }

  func focusForPlayback(_ url: URL) -> (frame: CGRect, radius: CGFloat, picture: CGImage?)? {
    guard let window, window.isVisible, !reduced, !isHidden,
          let from = poses.first(where: { cards[$0.index].show.resumeURL == url }) else { return nil }
    let to = from.playbackTarget(in: bounds)
    fitWindow?(poses.reduce(to.frame.integral) { $0.union($1.frame.integral) })
    playback = (from, to, CACurrentMediaTime())
    if renderer == nil {
      // Hand off an immediate click on the native still on the same 160 ms
      // clock. This short link exists only until Metal takes over or we land.
      focusLink?.invalidate()
      let focus = displayLink(target: self, selector: #selector(advanceNativeFocus(_:)))
      focusLink = focus
      focus.add(to: .main, forMode: .common)
    }
    inside = false
    settledWork = nil
    requestFrame()
    let frame = window.convertToScreen(convert(to.frame, to: nil))
    // Leave the original Metal bevel visible around the live image.
    let radius = CGFloat(to.metrics.radius * to.scale) * 0.69
    let card = cards[from.index]
    return (frame.insetBy(dx: 1.5, dy: 1.5).integral, max(0, radius - 1.5),
            card.playbackPicture(videoWhite))
  }

  @objc private func advanceNativeFocus(_ link: CADisplayLink) {
    if presented, renderer == nil, let playback {
      _ = scene(at: link.targetTimestamp)
      if link.targetTimestamp < playback.start + ShowCardPose.focusDuration { return }
    }
    link.invalidate()
    focusLink = nil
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
    attachSurface()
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

  private func attachSurface() {
    surface.isOpaque = false
    surface.pixelFormat = ShowCarouselRenderer.surfaceFormat
    surface.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    surface.framebufferOnly = true
    surface.maximumDrawableCount = 3
    surface.isHidden = true
    metalHost.layer?.addSublayer(surface)
  }

  @objc nonisolated private func preferencesChanged() {
    DispatchQueue.main.async { [weak self] in self?.updatePreferences() }
  }

  private func updatePreferences() {
    let defaults = AppEnvironment.defaults
    reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || defaults.bool(forKey: "disableAnimations")
    backdropEnabled = !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    hdrEnabled = defaults.object(forKey: "enableHdrSupport") as? Bool ?? true
    toneMapping = defaults.object(forKey: "enableToneMapping") as? Bool ?? true
    lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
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
    let high = (presented || link != nil) && hasContent && hdrEnabled && available
    guard surface.wantsExtendedDynamicRangeContent != high else { return }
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

  func prepareRenderer() {
    guard renderer == nil, !preparing, !useNativeFallback else { return }
    preparing = true
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let renderer = ShowCarouselRenderer.welcome
      DispatchQueue.main.async { self?.install(renderer) }
    }
  }

  func setPresented(_ visible: Bool) {
    presented = visible
    if !visible || !hasContent || renderer != nil {
      focusLink?.invalidate()
      focusLink = nil
    }
    // Switching apps or Spaces can cover the window for just one tick.
    // Leave the last drawable and its EDR mode in place until we resume.
    if !visible, !cards.isEmpty, let link {
      link.isPaused = true
      lastTick = 0
      if coveredAt == nil { coveredAt = CACurrentMediaTime() }
      return
    }
    if let coveredAt, CACurrentMediaTime() - coveredAt > 0.12 {
      // A longer app switch can swallow the end of a gesture.
      touch = nil
      windowDrag = nil
      grabbed = nil
      if let window { mousePoint = convert(window.mouseLocationOutsideOfEventStream, from: nil) }
      inside = bounds.contains(mousePoint)
      feltHover = nil
      motion.end(at: CACurrentMediaTime())
    }
    coveredAt = nil
    guard visible, hasContent else {
      link?.invalidate()
      link = nil
      if !surface.isHidden {
        // Real close or final removal. Never expose this episode's last
        // drawable while the next shelf is waiting for its first frame.
        surface.removeFromSuperlayer()
        surface = CAMetalLayer()
        attachSurface()
        metalHost.layer?.preferredDynamicRange = .standard
      }
      renderer?.releaseBlurSurfaces()
      lastTick = 0
      if cards.isEmpty { introStart = nil }
      quitStart = nil
      if cards.isEmpty { arrivalTime = 0 }
      revealTime = 0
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
    updateDynamicRange()
    prepareRenderer()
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
    guard presented, hasContent else { return }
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
                                         backdrop: backdropEnabled, headroom: headroom, videoWhite: videoWhite) else { return }
      for draw in draws where cards.indices.contains(draw.pose.index) {
        let card = cards[draw.pose.index]
        if card.hasStill { card.retireStill(whenPresented: drawable, image: draw.image) }
      }
      buffer.present(drawable)
      buffer.commit()
      let active = interacting || introStart != nil || quitStart != nil || abs(attention - (inside ? 1 : 0)) > 0.001 ||
        simd_distance_squared(pointer, aim) > 0.000001 ||
        cards.contains { $0.playMoving } || draws.contains {
          $0.sweeping || $0.blend < 1 ||
            (!reduced && $0.developing.z < 1 && $0.developing.w > 0)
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
                                    time: drift.time, reduced: reduced || useNativeFallback,
                                    displacement: { cards[$0].spring.offset }, play: { cards[$0].play },
                                    rearOffset: { cards[$0].rearOffset },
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
    // A whole shelf shares one focus pull. Start at the first drawable,
    // even when the renderer took longer to prepare than the card data.
    var unfocused: Float = 0
    if !instantaneous {
      if let start = introStart, start != 0 || poses.contains(where: { !cards[$0.index].restoringArtwork }) {
        if start == 0 { introStart = time }
        // Quitting during arrival should turn around at the current focus.
        let t = Float(min(1, max(0, ((quitStart ?? time) - (introStart ?? time)) / 0.34)))
        unfocused = (1 - t) * (1 - t)
        if t == 1 { introStart = nil }
      }
      if let quitStart {
        let t = Float(min(1, max(0, (time - quitStart) / Self.quitDuration)))
        unfocused += (1 - unfocused) * t * (2 - t)
      }
    } else { introStart = nil }
    if unfocused > 0 {
      for i in poses.indices { poses[i].defocus(unfocused) }
    }

    // In long libraries only the entering card can need a new material.
    // Keep every visible card's pattern and clock intact on a reversal.
    if poses.contains(where: { cards[$0.index].presentedPose == nil }) {
      var taken = Set<ShowCarouselRenderer.Exposure>(poses.compactMap { pose in
        let card = cards[pose.index]
        return card.presentedPose == nil ? nil : card.exposure
      })
      for pose in poses where cards[pose.index].presentedPose == nil {
        cards[pose.index].reserveExposure(in: &taken, at: time)
      }
    }
    // Only newly decoded pictures need a reveal. Cache hits are already visible.
    if !instantaneous, quitStart == nil, time >= revealTime {
      for pose in poses.reversed() where pose.alpha > 0.05 {
        let card = cards[pose.index]
        if card.beginReveal(at: time) {
          revealTime = time + 0.55
          break
        }
      }
    }
    if let playback {
      let t = Float(min(1, max(0, (time - playback.start) / ShowCardPose.focusDuration)))
      poses.removeAll { t == 1 || $0.index == playback.from.index }
      for i in poses.indices { poses[i].defocus(t) }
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
      if renderer == nil || card.restoringArtwork {
        card.placeStill()
        card.backdrop.isHidden = !card.hasStill
        if card.hasStill {
          card.placeBackdrop(pose, in: frame)
          card.backdrop.alphaValue = CGFloat(pose.alpha)
        }
        card.title = useNativeFallback && !card.hasStill ? card.show.primaryTitle : ""
        card.isBordered = !card.title.isEmpty
        return nil
      }
      if let renderer { card.prepareLabels(renderer) }
      let draw = card.draw(pose: pose, time: time, ambientTime: drift.time, elapsed: dt,
                           hovered: card === hover && pose.playVisibility > 0, reduced: instantaneous)
      // Keep native glass behind the moving material until the picture
      // itself can cover the rear pane.
      let covered = min(1, max(0, ((draw?.developing.z ?? 1) - 0.94) / 0.06))
      let distant = min(1, max(0, (pose.blur - 1.2) / 1.5))
      let materialAlpha = pose.alpha * (1 - covered * distant)
      let blur = card.hasStill || (backdropEnabled && materialAlpha > 0.01)
      if card.backdrop.isHidden == blur { card.backdrop.isHidden = !blur }
      if blur {
        card.placeBackdrop(pose, in: frame)
        let opacity = CGFloat(card.hasStill ? pose.alpha : materialAlpha)
        if card.backdrop.alphaValue != opacity { card.backdrop.alphaValue = opacity }
      }
      return draw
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
            var exiting = from.recessed(leaving: true).moving(from: from, fraction: t)
            if unfocused > 0 { exiting.defocus(unfocused) }
            if let item = draw(card, exiting) {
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
    let firstBatch = !hasContent && !shows.isEmpty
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
      // Reserve its material again if the place was filled in the meantime.
      if let pose = card.presentedPose { card.move = ShowCardMove(from: pose) }
      card.presentedPose = nil
      existing[card.show.identityPath] = card
    }
    let now = CACurrentMediaTime()
    // Deal without replacement, including across staggered callbacks.
    // Reordering or refreshing a card never changes its exposure.
    var uses = [ShowCarouselRenderer.Exposure: Int]()
    for path in paths {
      if let appearance = existing[path]?.exposure { uses[appearance, default: 0] += 1 }
    }
    func nextExposure() -> ShowCarouselRenderer.Exposure {
      let options = ShowCarouselRenderer.Exposure.allCases
      let fewest = options.map { uses[$0, default: 0] }.min() ?? 0
      let next = options.filter { uses[$0, default: 0] == fewest }.randomElement() ?? .fire
      uses[next, default: 0] += 1
      return next
    }
    cards = shows.map { show in
      let reused = existing.removeValue(forKey: show.identityPath)
      let card = reused ?? ShowFolderCardView(show: show, exposure: nextExposure(), target: target,
                                             openAction: openAction, dismissAction: dismissAction)
      if card.superview == nil {
        addSubview(card.backdrop, positioned: .below, relativeTo: metalHost)
        addSubview(card)
      }
      if reused == nil && !firstBatch {
        // Keep a short gap across discovery callbacks as well as within
        // one batch. A long shelf should never wait more than a third second.
        arrivalTime = min(now + 0.32, max(now, arrivalTime + 0.076))
        card.move = ShowCardMove(from: nil, delay: arrivalTime - now)
      } else if changed, let pose = card.presentedPose, pose.alpha > 0.02 {
        card.move = ShowCardMove(from: pose)
      }
      card.update(show)
      return card
    }
    if firstBatch { introStart = 0 }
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

  func checkArtworkCache(for show: ShowFolder) {
    guard let card = cards.first(where: { $0.show == show }), card.source == nil else { return }
    card.restoringArtwork = true
  }

  func loadMissingArtwork(for show: ShowFolder) {
    guard let card = cards.first(where: { $0.show == show }), card.source == nil else { return }
    card.restoringArtwork = false
    requestFrame()
  }

  func setThumbnail(_ artwork: ShowFolderCardArtwork, for show: ShowFolder) {
    guard let card = cards.first(where: { $0.show == show }) else { return }
    if card.restoringArtwork, introStart == 0 { introStart = nil }
    let key = show.framingID
    if !artwork.isDark || ShowCardFraming.saved[key] == nil {
      ShowCardFraming.saved[key] = artwork.framing
    }
    card.load(artwork.image, with: renderer, on: worker)
  }

  func artworkUnavailable(for show: ShowFolder) {
    guard let card = cards.first(where: { $0.show == show }), card.source == nil else { return }
    card.restoringArtwork = false
    card.exposureStopped = true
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
      commandClick = touch.down.modifierFlags.contains(.command) || event.modifierFlags.contains(.command)
      defer { commandClick = false }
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
