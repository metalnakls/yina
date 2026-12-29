//
//  WelcomeCardPlayback.swift
//  yina
//

import Cocoa
import QuartzCore

/// The regular player window sits inside the selected Metal rim. Its one
/// VideoView stays attached to the same render context through native fullscreen.
@MainActor final class WelcomeCardPlayback {
  private weak var welcome: InitialWindowController?
  private let frame: CGRect
  private let radius: CGFloat
  private let picture: CGImage?
  private var cover: CALayer?
  private var releaseFrameHold: (() -> Void)?
  private var focused = false
  private var outputReady = false
  private var ready = false
  private var entered = false
  private var minimum = NSSize.zero
  private var background: NSColor?
  private var opaque = true
  private var shadow = true
  private var animationBehavior = NSWindow.AnimationBehavior.default
  var restoreFrame = NSRect.zero

  init(welcome: InitialWindowController, frame: CGRect, radius: CGFloat, picture: CGImage?) {
    self.welcome = welcome
    self.frame = frame
    self.radius = radius
    self.picture = picture
  }

  func prepare(_ window: NSWindow, video: NSView) {
    restoreFrame = window.frame
    minimum = window.minSize
    background = window.backgroundColor
    opaque = window.isOpaque
    shadow = window.hasShadow
    animationBehavior = window.animationBehavior
    window.animationBehavior = .none
    window.minSize = .zero
    window.backgroundColor = .clear
    window.isOpaque = false
    window.hasShadow = false
    // The original glass is still moving into position underneath.
    video.alphaValue = 0.01
    window.setFrame(frame, display: false)
    video.layer?.cornerCurve = .continuous
    video.layer?.cornerRadius = radius
    video.layer?.masksToBounds = true
    if let picture, let parent = video.layer {
      let layer = CALayer()
      layer.frame = parent.bounds
      layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
      layer.zPosition = 1
      layer.backgroundColor = NSColor.black.cgColor
      layer.contentsGravity = .resizeAspect
      layer.contents = picture
      layer.preferredDynamicRange = Preference.bool(for: .enableHdrSupport) ? .high : .standard
      parent.addSublayer(layer)
      cover = layer
    }
  }

  // The glass and the decoder run independently. A network seek or a
  // drawable the compositor skipped must never cancel fullscreen entry.
  func observeVideo(in controller: MainWindowController) {
#if IINA_ENABLE_METAL_RENDERER
    controller.videoView.videoLayer.observeWelcomeFrame { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self else { return }
      self.ready = true
      self.reveal(in: controller)
    }
#else
    ready = true
#endif
    DispatchQueue.main.asyncAfter(deadline: .now() + ShowCardPose.focusDuration) { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self else { return }
      self.focused = true
      self.beginExpansion(in: controller)
    }
  }

  func awaitVideo(in controller: MainWindowController, releaseHold: @escaping () -> Void) {
    releaseFrameHold = releaseHold
    outputReady = true
    if controller.player.info.isAudio == .isAudio { ready = true }
    reveal(in: controller)
    guard !ready else { return }
    // A still may never submit a second picture. Ask once for a redraw.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self, !self.ready else { return }
      controller.videoView.videoLayer.update(force: true)
    }
    // A broken surface must still yield playback and fullscreen controls.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self, !self.ready else { return }
      self.ready = true
      self.reveal(in: controller)
    }
  }

  private func releaseHold() {
    let action = releaseFrameHold
    releaseFrameHold = nil
    action?()
  }

  private func reveal(in controller: MainWindowController) {
    guard ready, outputReady else { return }
#if IINA_ENABLE_METAL_RENDERER
    controller.videoView.videoLayer.observeWelcomeFrame(nil)
#endif
    if let cover {
      self.cover = nil
      CATransaction.begin()
      CATransaction.setAnimationDuration(0.1)
      CATransaction.setCompletionBlock { cover.removeFromSuperlayer() }
      cover.opacity = 0
      CATransaction.commit()
    }
    controller.videoViewContainer.alphaValue = 1
    if controller.player.effectivePaused { controller.videoView.videoLayer.update(force: true) }
    releaseHold()
    if entered {
      controller.finishWelcomePlayback()
    } else {
      beginExpansion(in: controller)
    }
  }

  private func beginExpansion(in controller: MainWindowController) {
    guard focused, case .windowed = controller.fsState,
          cover != nil || (outputReady && ready) else { return }
    guard let window = controller.window, window.isVisible, !window.isMiniaturized,
          controller.pipStatus == .notInPIP, !NSApp.isHidden else {
      controller.finishWelcomePlayback()
      return
    }
    focused = false
    controller.videoViewContainer.alphaValue = 1
    window.animationBehavior = animationBehavior
    controller.toggleWindowFullScreen()
  }

  func didEnter(in controller: MainWindowController) {
    entered = true
    welcome?.close()
    welcome = nil
    if cover == nil { controller.finishWelcomePlayback() }
  }

  func expand(_ window: NSWindow, to destination: CGRect, video: NSView, duration: TimeInterval) {
    // Size the drawable once. AppKit moves the window to its Space while
    // Core Animation reveals the same playing layer at the system's pace.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    window.setFrame(destination, display: false, animate: false)
    window.contentView?.layoutSubtreeIfNeeded()
    video.alphaValue = 1
    video.layer?.cornerRadius = 0
    guard let layer = video.layer, let parent = video.superview,
          duration > 0, !layer.bounds.isEmpty, !frame.isEmpty else { return }

    // Use the host's coordinate system, including flipped clip views and
    // screens with a nonzero origin. Expand a centered crop to reveal the
    // letterbox area without stretching the picture to the display aspect.
    let start = parent.convert(window.convertFromScreen(frame), from: nil)
    let end = layer.bounds
    let scale = max(start.width / end.width, start.height / end.height)
    let width = start.width / scale, height = start.height / scale
    let crop = CGRect(x: end.midX - width / 2, y: end.midY - height / 2, width: width, height: height)
    let position = CGPoint(x: start.minX + start.width * layer.anchorPoint.x,
                           y: start.minY + start.height * layer.anchorPoint.y)
    func motion(_ key: String, from: Any, to: Any) -> CABasicAnimation {
      let animation = CABasicAnimation(keyPath: key)
      animation.fromValue = from
      animation.toValue = to
      animation.duration = duration
      return animation
    }
    let group = CAAnimationGroup()
    group.duration = duration
    group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    group.animations = [
      motion("position", from: position, to: layer.position),
      motion("bounds", from: crop, to: end),
      motion("transform.scale", from: scale, to: 1),
      motion("cornerRadius", from: radius / scale, to: 0)
    ]
    layer.add(group, forKey: "welcomeExpansion")
  }

  func finish(_ window: NSWindow, video: NSView, restore: Bool) {
    releaseHold()
    cover?.removeFromSuperlayer()
    cover = nil
    video.layer?.removeAnimation(forKey: "welcomeExpansion")
    video.layer?.cornerRadius = 0
    video.layer?.masksToBounds = false
    window.minSize = minimum
    window.backgroundColor = background
    window.isOpaque = opaque
    window.hasShadow = shadow
    window.animationBehavior = animationBehavior
    if restore { window.setFrame(restoreFrame, display: false) }
    video.alphaValue = 1
    welcome?.close()
    welcome = nil
  }
}
