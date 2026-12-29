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
  private let focusedAt = CACurrentMediaTime()
  private var releaseFrameHold: (() -> Void)?
  private enum Phase {
    case waiting, focusing, playing(first: UInt64), expanding
  }
  private var phase = Phase.waiting
  private var outputReady = false
  private var latestFrame: UInt64 = 0
  private var minimum = NSSize.zero
  private var background: NSColor?
  private var opaque = true
  private var shadow = true
  private var animationBehavior = NSWindow.AnimationBehavior.default
  var restoreFrame = NSRect.zero

  init(welcome: InitialWindowController, frame: CGRect, radius: CGFloat) {
    self.welcome = welcome
    self.frame = frame
    self.radius = radius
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
    // Keep a real presentation target for the video renderer. A window with
    // near-zero alpha can itself become occluded before the first drawable.
    video.alphaValue = 0.01
    window.setFrame(frame, display: false)
    video.layer?.cornerCurve = .continuous
    video.layer?.cornerRadius = radius
    video.layer?.masksToBounds = true
  }

  // Subscribe before showing the window. A paused movie can present its
  // only frame before the main thread receives the size notification.
  func observeVideo(in controller: MainWindowController) {
#if IINA_ENABLE_METAL_RENDERER
    controller.videoView.videoLayer.observeWelcomeFrame { [weak self, weak controller] sequence in
      guard let self, let controller, controller.welcomePlayback === self,
            sequence > self.latestFrame else { return }
      self.latestFrame = sequence
      if case .playing(let first) = self.phase, sequence > first {
        self.beginExpansion(in: controller)
      } else {
        self.reveal(in: controller)
      }
    }
#else
    latestFrame = 1
#endif
  }

  func awaitVideo(in controller: MainWindowController, releaseHold: @escaping () -> Void) {
    releaseFrameHold = releaseHold
    outputReady = true
    if controller.player.info.isAudio == .isAudio { latestFrame = 1 }
    reveal(in: controller)
    guard case .waiting = phase else { return }
    // A slow initial render can still be in flight. Request a redraw on
    // the same queue, keeping the card visible until it reaches the screen.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self, weak controller] in
      guard let self, case .waiting = self.phase, let controller, controller.welcomePlayback === self else { return }
      controller.videoView.videoLayer.update(force: true)
    }
    // A failed video surface must not strand the user with hidden controls
    // or start a fullscreen animation with an unconfirmed black frame.
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak controller] in
      guard let self, case .waiting = self.phase, let controller, controller.welcomePlayback === self else { return }
      controller.finishWelcomePlayback()
    }
  }

  private func reveal(in controller: MainWindowController) {
    guard case .waiting = phase, latestFrame > 0, outputReady else { return }
    phase = .focusing
    let delay = max(0, focusedAt + ShowCardPose.focusDuration - CACurrentMediaTime())
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self else { return }
      self.playInCard(in: controller)
    }
  }

  private func playInCard(in controller: MainWindowController) {
    // First make the live surface visible at the card's actual size. Another
    // decoded picture, rather than a forced redraw, starts the expansion.
    phase = .playing(first: latestFrame)
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      controller.videoViewContainer.alphaValue = 1
    }
    releaseFrameHold?()
    releaseFrameHold = nil
    if controller.player.effectivePaused || controller.player.info.isAudio == .isAudio {
      beginExpansion(in: controller)
      return
    }
    // Stills, very low frame rates and a pause during the handoff have no
    // prompt second frame. Don't leave the player waiting with hidden controls.
    DispatchQueue.main.asyncAfter(deadline: .now() + ShowCardPose.focusDuration) { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self else { return }
      self.beginExpansion(in: controller)
    }
  }

  private func beginExpansion(in controller: MainWindowController) {
    guard case .playing = phase, case .windowed = controller.fsState else { return }
    phase = .expanding
#if IINA_ENABLE_METAL_RENDERER
    controller.videoView.videoLayer.observeWelcomeFrame(nil)
#endif
    // The WindowServer may still consider Welcome key during the handoff.
    // The active open owns this transition until close, replacement or PiP.
    guard let window = controller.window, window.isVisible, !window.isMiniaturized,
          controller.pipStatus == .notInPIP, !NSApp.isHidden else {
      controller.finishWelcomePlayback()
      return
    }
    window.animationBehavior = animationBehavior
    controller.toggleWindowFullScreen()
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
    releaseFrameHold?()
    releaseFrameHold = nil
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
