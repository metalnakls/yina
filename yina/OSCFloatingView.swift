//
//  OSCFloatingView.swift
//  yina
//

//  Created by Hechen Li on 2026-06-09.
//  Copyright © 2026 lhc. All rights reserved.
//

import CoreImage
import SwiftUI

// The drag surface yields both to AppKit controls and to native events inside SwiftUI hosts.
private protocol HostedOSCContent {}
extension NSHostingView: HostedOSCContent {}

private final class OSCFloatingContentView: NSView {
  weak var dragSurface: NSView?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point) else { return nil }


    var candidate: NSView? = hit
    while let view = candidate, view !== self {
      if view is HostedOSCContent || view is NSControl {
        return hit
      }
      candidate = view.superview
    }
    if let dragSurface, dragSurface.bounds.contains(dragSurface.convert(point, from: superview)) {
      return dragSurface
    }
    return self
  }

  // Empty Quick Settings space consumes its own gestures.
  override var mouseDownCanMoveWindow: Bool { false }
  override func mouseDown(with event: NSEvent) {}
  override func mouseDragged(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {}

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    true
  }
}

private final class OSCFloatingDragSurface: NSView {
  weak var owner: OSCFloatingView?

  override var mouseDownCanMoveWindow: Bool { false }

  override func mouseDown(with event: NSEvent) {
    owner?.mouseDown(with: event)
  }

  override func mouseDragged(with event: NSEvent) {
    owner?.mouseDragged(with: event)
  }

  override func mouseUp(with event: NSEvent) {
    owner?.mouseUp(with: event)
  }
}


/// Positions a movable OSC relative to the displayed image rather than the
/// enclosing viewport. The same image rect yields the same screen anchor even
/// when fullscreen adds letterbox space around it.
enum OSCFloatingGeometry {
  static func bottomCenter(in videoRect: NSRect, barSize: NSSize) -> NSPoint {
    anchor(horizontal: 0.5, vertical: 0.085, in: videoRect, barSize: barSize)
  }

  static func snapped(_ coordinate: CGFloat, to target: CGFloat, held: Bool) -> CGFloat {
    abs(coordinate - target) <= (held ? 24 : 16) ? target : coordinate
  }

  static func preferredWidth(in viewport: CGSize, regular: CGFloat, inset: CGFloat) -> CGFloat {
    guard viewport.height > viewport.width, viewport.width > 0 else { return regular }
    return min(regular, max(1, viewport.width - 3 * inset))
  }

  static func displayedRect(in container: NSRect, videoSize: NSSize?) -> NSRect {
    guard let videoSize, container.width > 0, container.height > 0,
          videoSize.width.isFinite, videoSize.height.isFinite,
          videoSize.width > 0, videoSize.height > 0 else { return container }
    let scale = min(container.width / videoSize.width, container.height / videoSize.height)
    let width = videoSize.width * scale
    let height = videoSize.height * scale
    return NSRect(x: container.midX - width / 2, y: container.midY - height / 2,
                  width: width, height: height)
  }

  static func anchor(horizontal: CGFloat, vertical: CGFloat, in videoRect: NSRect,
                     barSize: NSSize) -> NSPoint {
    NSPoint(x: videoRect.minX + videoRect.width * horizontal - barSize.width / 2,
            y: videoRect.minY + videoRect.height * vertical)
  }

  static func fractions(for anchor: NSPoint, in videoRect: NSRect, barSize: NSSize) -> NSPoint {
    guard videoRect.width > 0, videoRect.height > 0 else { return .zero }
    return NSPoint(x: (anchor.x + barSize.width / 2 - videoRect.minX) / videoRect.width,
                   y: (anchor.y - videoRect.minY) / videoRect.height)
  }
}

class OSCFloatingView: TranslucentView {
  static let preferredWidth: CGFloat = 460
  static let horizontalInset: CGFloat = 16
  /// Distance kept between the bar and the bottom of the video.
  static let verticalMargin: CGFloat = 25
  private static let videoRectPositionKey = "controlBarPositionUsesVideoRect"
  /// Fallback height used for clamping before the bar has been laid out.
  private static let assumedHeight: CGFloat = 40

  private static let dissolveAnimationKey = "oscDissolveBlur"
  private static let dissolveFilterName = "oscDissolve"
  private static let dissolveRadiusKeyPath = "filters.\(dissolveFilterName).inputRadius"
  weak var mainWindow: MainWindowController!
  private let dissolveBlur = CIFilter(name: "CIGaussianBlur")!
  private var prefersUnfilteredVisibleAppearance = false
  private var dissolveAnimationInProgress = false

  let settingsStack = NSStackView()
  var oscBottomView: TimeLabelOverflowedStackView!

  private var yConstraint: NSLayoutConstraint!

  var isDragging: Bool = false
  private var didDrag = false
  private var snappedX = false
  private var snappedY = false
  private var settingsPosition = false
  private var dragStartPointerInVideo: NSPoint?
  private var dragStartOriginInVideo: NSPoint?
  private(set) var preferredWidthConstraint: NSLayoutConstraint!
  private var xConstraint: NSLayoutConstraint!

  @discardableResult
  func routeMouseDown(_ event: NSEvent) -> Bool {
    let pointInWindow = event.locationInWindow
    guard bounds.contains(convert(pointInWindow, from: nil)),
          let content,
          let contentSuperview = content.superview else { return false }
    let contentPoint = contentSuperview.convert(pointInWindow, from: nil)
    guard let targetView = content.hitTest(contentPoint) else { return false }
    targetView.mouseDown(with: event)
    return true
  }

  init(mainWindow: MainWindowController) {
    self.mainWindow = mainWindow

    let container = OSCFloatingContentView(frame: .zero)
    container.translatesAutoresizingMaskIntoConstraints = false

    super.init(liquidGlassCornerRadius: 24, vevCornerRadius: 20, padding: (0, 0),
               contentPlacement: .aboveMaterial)

    wantsLayer = true
    dissolveBlur.name = Self.dissolveFilterName
    dissolveBlur.setDefaults()
    dissolveBlur.setValue(0, forKey: kCIInputRadiusKey)
    contentFilters = [dissolveBlur]

    let dragSurface = OSCFloatingDragSurface()
    dragSurface.translatesAutoresizingMaskIntoConstraints = false
    dragSurface.owner = self
    container.addSubview(dragSurface, positioned: .below, relativeTo: nil)
    dragSurface.padding(.horizontal(0), .bottom(0))
    container.dragSurface = dragSurface

    self.oscBottomView = TimeLabelOverflowedStackView()
    oscBottomView.translatesAutoresizingMaskIntoConstraints = false
    settingsStack.translatesAutoresizingMaskIntoConstraints = false
    settingsStack.orientation = .vertical
    settingsStack.alignment = .centerX
    settingsStack.spacing = 0
    container.addSubview(settingsStack)
    settingsStack.addArrangedSubview(oscBottomView)
    dragSurface.heightAnchor.constraint(equalTo: oscBottomView.heightAnchor,
                                        constant: 2 * OSCDesignMetrics.floatingVerticalInset).isActive = true
    oscBottomView.widthAnchor.constraint(equalTo: settingsStack.widthAnchor).isActive = true
    settingsStack.padding(.vertical(OSCDesignMetrics.floatingVerticalInset))
    NSLayoutConstraint.activate([
      settingsStack.leadingAnchor.constraint(equalTo: container.layoutMarginsGuide.leadingAnchor),
      settingsStack.trailingAnchor.constraint(equalTo: container.layoutMarginsGuide.trailingAnchor),
    ])

    setContent(container)

    NotificationCenter.default
      .addObserver(forName: .yinaSidebarStatusChanged, object: nil, queue: .main) { [weak self] _ in
      self?.initPosition()
    }
  }

  override func constrainMaterial(_ material: NSView) {
    NSLayoutConstraint.activate([
      material.leadingAnchor.constraint(equalTo: leadingAnchor),
      material.trailingAnchor.constraint(equalTo: trailingAnchor),
      material.bottomAnchor.constraint(equalTo: bottomAnchor),
      material.heightAnchor.constraint(equalTo: oscBottomView.heightAnchor,
                                       constant: 2 * OSCDesignMetrics.floatingVerticalInset),
    ])
  }

  override func setStyle(_ newStyle: TranslucentView.Style, force: Bool = false) {
    super.setStyle(.liquidGlass, force: force)
    (container as? NSGlassEffectView)?.style = PlaybackControlStyle.clearGlass
    (container as? NSGlassEffectView)?.effectIsInteractive = settingsPosition
  }

  /// Sets the starting blur without animation. Used only while the OSC is fully transparent.
  func prepareDissolveBlur(_ radius: CGFloat) {
    ensureDissolveFilterAttached()
    layer?.removeAnimation(forKey: Self.dissolveAnimationKey)
    dissolveAnimationInProgress = false
    dissolveBlur.setValue(radius, forKey: kCIInputRadiusKey)
    layer?.setValue(radius, forKeyPath: Self.dissolveRadiusKeyPath)
  }

  /// Animates the attached Core Image filter directly on the backing layer instead of rebuilding
  /// the filter graph on every animation frame.
  func animateDissolveBlur(to radius: CGFloat, duration: TimeInterval,
                           startingAt preparedRadius: CGFloat? = nil) {
    ensureDissolveFilterAttached()
    guard duration > 0, let layer else {
      prepareDissolveBlur(radius)
      return
    }
    let keyPath = Self.dissolveRadiusKeyPath
    let currentRadius = preparedRadius.map(Double.init) ??
      (layer.presentation()?.value(forKeyPath: keyPath) as? NSNumber)?.doubleValue ??
      (dissolveBlur.value(forKey: kCIInputRadiusKey) as? NSNumber)?.doubleValue ?? 0
    layer.setValue(radius, forKeyPath: keyPath)

    let easing = DissolveEasing(rawValue: Preference.integer(for: .oscDissolveEasing)) ?? .easeInOut
    let overshoot = Double(Preference.float(for: .oscDissolveOvershoot))
    let animation = CAKeyframeAnimation(keyPath: keyPath)
    animation.values = (0...120).map { index in
      let progress = easing.value(at: Double(index) / 120, overshoot: overshoot)
      return max(0, currentRadius + (Double(radius) - currentRadius) * progress)
    }
    animation.duration = duration
    animation.calculationMode = .linear
    dissolveAnimationInProgress = true
    layer.add(animation, forKey: Self.dissolveAnimationKey)
  }

  func finishDissolveAppearance() {
    layer?.removeAnimation(forKey: Self.dissolveAnimationKey)
    dissolveAnimationInProgress = false
    dissolveBlur.setValue(0, forKey: kCIInputRadiusKey)
    layer?.setValue(0, forKeyPath: Self.dissolveRadiusKeyPath)
    if prefersUnfilteredVisibleAppearance {
      contentFilters = []
    }
  }

  /// EDR content should not remain behind a Core Image filter while the OSC is fully visible.
  /// The dissolve temporarily reattaches the Gaussian filter, then removes it after fading in.
  func setPrefersUnfilteredVisibleAppearance(_ enabled: Bool) {
    guard enabled != prefersUnfilteredVisibleAppearance else { return }
    prefersUnfilteredVisibleAppearance = enabled
    if enabled, !dissolveAnimationInProgress {
      finishDissolveAppearance()
    } else if !enabled {
      ensureDissolveFilterAttached()
    }
  }

  private func ensureDissolveFilterAttached() {
    guard !contentFilters.contains(where: { $0 === dissolveBlur }) else { return }
    contentFilters = [dissolveBlur]
  }

  func setupConstraints() {
    // The overlay and video viewport fill the same SwiftUI root. Keep the
    // constraints within the overlay's AppKit hierarchy as SwiftUI lays out
    // the two surfaces independently.
    guard let videoView = superview else { return }

    // OSC size and placement must yield to AppKit's window-size constraint.
    // defaultHigh would let this overlay widen portrait playback windows.
    let preferredWidth = widthAnchor.constraint(equalToConstant: Self.preferredWidth)
    preferredWidthConstraint = preferredWidth
    preferredWidth.priority = .dragThatCannotResizeWindow
    preferredWidth.isActive = true
    widthAnchor.constraint(lessThanOrEqualTo: videoView.widthAnchor,
                           constant: -2 * Self.horizontalInset).isActive = true
    leadingAnchor.constraint(greaterThanOrEqualTo: videoView.leadingAnchor,
                             constant: Self.horizontalInset).isActive = true
    trailingAnchor.constraint(lessThanOrEqualTo: videoView.trailingAnchor,
                              constant: -Self.horizontalInset).isActive = true

    xConstraint = leftAnchor.constraint(equalTo: videoView.leftAnchor,
                                        constant: Self.horizontalInset)
    xConstraint.priority = .dragThatCannotResizeWindow
    xConstraint.isActive = true

    yConstraint = videoView.bottomAnchor.constraint(equalTo: bottomAnchor)
    yConstraint.priority = .dragThatCannotResizeWindow
    yConstraint.isActive = true
  }

  func initPosition() {
    guard !isDragging else { return }
    let videoView = mainWindow.videoViewContainer!
    let preferred = OSCFloatingGeometry.preferredWidth(in: videoView.bounds.size, regular: Self.preferredWidth,
                                                      inset: Self.horizontalInset)
    if preferredWidthConstraint.constant != preferred { preferredWidthConstraint.constant = preferred }
    let videoRect = OSCFloatingGeometry.displayedRect(in: videoView.bounds,
      videoSize: mainWindow.player.info.state.loaded ? mainWindow.displayedVideoSize : nil)
    var horizontal = CGFloat(Preference.float(for: .controlBarPositionHorizontal))
    var vertical = CGFloat(Preference.float(for: .controlBarPositionVertical))
    if !AppEnvironment.defaults.bool(forKey: Self.videoRectPositionKey),
       mainWindow.player.info.state.loaded, mainWindow.displayedVideoSize != nil {
      // Preserve the user's current position when upgrading from viewport
      // fractions. Fractions outside the image remain valid for a bar the user
      // deliberately placed in a letterbox area.
      let oldAnchor = NSPoint(x: videoView.bounds.width * horizontal - barSize.width / 2,
                              y: videoView.bounds.height * vertical)
      let migrated = OSCFloatingGeometry.fractions(for: oldAnchor, in: videoRect, barSize: barSize)
      horizontal = migrated.x
      vertical = migrated.y
      Preference.set(horizontal, for: .controlBarPositionHorizontal)
      Preference.set(vertical, for: .controlBarPositionVertical)
      AppEnvironment.defaults.set(true, forKey: Self.videoRectPositionKey)
    }
    let anchor = settingsPosition ? OSCFloatingGeometry.bottomCenter(in: videoRect, barSize: barSize)
      : OSCFloatingGeometry.anchor(horizontal: horizontal, vertical: vertical,
                                            in: videoRect, barSize: barSize)
    xConstraint.constant = clampedX(anchor.x, inWidth: videoView.bounds.width)
    yConstraint.constant = clampedY(anchor.y, inHeight: videoView.bounds.height)
  }

  func setSettingsPosition(_ active: Bool, animated: Bool) {
    guard settingsPosition != active else { return }
    settingsPosition = active
    (container as? NSGlassEffectView)?.effectIsInteractive = active
    isDragging = false
    dragStartPointerInVideo = nil
    dragStartOriginInVideo = nil
    window?.contentView?.layoutSubtreeIfNeeded()
    NSAnimationContext.runAnimationGroup { context in
      context.duration = animated ? (active ? 0.46 : 0.3) : 0
      context.allowsImplicitAnimation = animated
      context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      initPosition()
      window?.contentView?.layoutSubtreeIfNeeded()
    }
  }

  private var dragTarget: NSPoint {
    let viewport = mainWindow.videoViewContainer!
    let image = OSCFloatingGeometry.displayedRect(in: viewport.bounds,
      videoSize: mainWindow.player.info.state.loaded ? mainWindow.displayedVideoSize : nil)
    return OSCFloatingGeometry.bottomCenter(in: image, barSize: barSize)
  }

  func updatePosition() {
    initPosition()
  }

  private var barSize: NSSize {
    let measured = bounds.size
    let fitting = fittingSize
    return NSSize(width: measured.width > 0 ? measured.width : fitting.width,
                  height: measured.height > 0 ? measured.height : fitting.height)
  }

  /// Keeps the bar fully inside the video area with its horizontal and bottom margins intact.
  private func clampedX(_ proposed: CGFloat, inWidth videoWidth: CGFloat) -> CGFloat {
    let maximum = max(videoWidth - barSize.width - Self.horizontalInset, Self.horizontalInset)
    return proposed.clamped(to: Self.horizontalInset...maximum)
  }

  private func clampedY(_ proposed: CGFloat, inHeight windowHeight: CGFloat) -> CGFloat {
    let height = barSize.height > 0 ? barSize.height : Self.assumedHeight
    let maximum = max(windowHeight - height - Self.verticalMargin, 0)
    return proposed.clamped(to: 0...maximum)
  }

  override func mouseDown(with event: NSEvent) {
    let videoView = mainWindow.videoViewContainer!
    dragStartPointerInVideo = videoView.convert(event.locationInWindow, from: nil)
    dragStartOriginInVideo = convert(.zero, to: videoView)
    snappedX = abs(xConstraint.constant - dragTarget.x) < 1
    snappedY = abs(yConstraint.constant - dragTarget.y) < 1
    didDrag = false
    isDragging = true
  }

  override func mouseDragged(with event: NSEvent) {
    guard let dragStartPointerInVideo, let dragStartOriginInVideo else { return }
    didDrag = true
    let videoView = mainWindow.videoViewContainer!
    let pointer = videoView.convert(event.locationInWindow, from: nil)
    let deltaX = pointer.x - dragStartPointerInVideo.x
    let deltaY = pointer.y - dragStartPointerInVideo.y
    if settingsPosition {
      // Give the anchored bar a little travel under the pointer. Its saved position stays intact.
      xConstraint.constant = clampedX(dragStartOriginInVideo.x + 18 * tanh(deltaX / 60), inWidth: videoView.bounds.width)
      yConstraint.constant = clampedY(dragStartOriginInVideo.y + 12 * tanh(deltaY / 60), inHeight: videoView.bounds.height)
      return
    }
    var proposedX = dragStartOriginInVideo.x + deltaX
    var proposedY = dragStartOriginInVideo.y + deltaY
    if Preference.bool(for: .controlBarStickToCenter) {
      let target = dragTarget
      proposedX = OSCFloatingGeometry.snapped(proposedX, to: target.x, held: snappedX)
      proposedY = OSCFloatingGeometry.snapped(proposedY, to: target.y, held: snappedY)
      let onX = proposedX == target.x, onY = proposedY == target.y
      if (onX && !snappedX) || (onY && !snappedY) {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
      }
      snappedX = onX
      snappedY = onY
    }
    xConstraint.constant = clampedX(proposedX, inWidth: videoView.bounds.width)
    yConstraint.constant = clampedY(proposedY, inHeight: videoView.bounds.height)
  }

  override func mouseUp(with event: NSEvent) {
    isDragging = false
    dragStartPointerInVideo = nil
    dragStartOriginInVideo = nil
    guard didDrag else { return }
    if settingsPosition {
      NSAnimationContext.runAnimationGroup { context in
        context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.24
        context.allowsImplicitAnimation = context.duration > 0
        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
        initPosition()
        window?.contentView?.layoutSubtreeIfNeeded()
      }
      return
    }
    let videoView = mainWindow.videoViewContainer!
    let hasVideoGeometry = mainWindow.player.info.state.loaded && mainWindow.displayedVideoSize != nil
    let videoRect = OSCFloatingGeometry.displayedRect(in: videoView.bounds,
      videoSize: hasVideoGeometry ? mainWindow.displayedVideoSize : nil)
    let anchor = NSPoint(x: xConstraint.constant, y: yConstraint.constant)
    let fractions = OSCFloatingGeometry.fractions(for: anchor, in: videoRect, barSize: barSize)
    Preference.set(fractions.x, for: .controlBarPositionHorizontal)
    Preference.set(fractions.y, for: .controlBarPositionVertical)
    AppEnvironment.defaults.set(hasVideoGeometry, forKey: Self.videoRectPositionKey)
  }

  @MainActor required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}
