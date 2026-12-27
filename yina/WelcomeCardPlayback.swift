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
  private var outputReady = false
  private var presentedVideo = false
  private var revealed = false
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
    controller.videoView.videoLayer.observeWelcomeFrame { [weak self, weak controller] in
      guard let self, !self.presentedVideo, let controller, controller.welcomePlayback === self else { return }
      controller.videoView.videoLayer.observeWelcomeFrame(nil)
      self.presentedVideo = true
      self.reveal(in: controller)
    }
#else
    presentedVideo = true
#endif
  }

  func awaitVideo(in controller: MainWindowController) {
    outputReady = true
    if controller.player.info.isAudio == .isAudio { presentedVideo = true }
    reveal(in: controller)
    guard !revealed else { return }
    // A slow initial render can still be in flight. Request a redraw on
    // the same queue, keeping the card visible until it reaches the screen.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self, weak controller] in
      guard let self, !self.revealed, let controller, controller.welcomePlayback === self else { return }
      controller.videoView.videoLayer.update(force: true)
    }
    // A failed video surface must not strand the user with hidden controls
    // or start a fullscreen animation with an unconfirmed black frame.
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak controller] in
      guard let self, !self.revealed, let controller, controller.welcomePlayback === self else { return }
      controller.finishWelcomePlayback()
    }
  }

  private func reveal(in controller: MainWindowController) {
    guard presentedVideo, outputReady, !revealed else { return }
    revealed = true
    let delay = max(0, focusedAt + 0.16 - CACurrentMediaTime())
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self else { return }
      self.beginExpansion(in: controller)
    }
  }

  private func beginExpansion(in controller: MainWindowController) {
    guard case .windowed = controller.fsState else { return }
    revealed = true
    // The WindowServer may still consider Welcome key during the handoff.
    // The active open owns this transition until close, replacement or PiP.
    guard let window = controller.window, window.isVisible, !window.isMiniaturized,
          controller.pipStatus == .notInPIP, !NSApp.isHidden else {
      controller.finishWelcomePlayback()
      return
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      controller.videoViewContainer.alphaValue = 1
    }
    window.animationBehavior = animationBehavior
    controller.toggleWindowFullScreen()
  }

  func expand(video: NSView, duration: TimeInterval) {
    let ease = CAMediaTimingFunction(controlPoints: 0.22, 0.74, 0.23, 1)
    let flatten = CABasicAnimation(keyPath: "cornerRadius")
    flatten.fromValue = radius
    flatten.toValue = 0
    flatten.duration = duration * 0.84
    flatten.timingFunction = ease
    video.layer?.cornerRadius = 0
    video.layer?.add(flatten, forKey: "welcomeCorner")
    // Keep the original card underneath until the video has expanded.
  }

  func finish(_ window: NSWindow, video: NSView, restore: Bool) {
    video.layer?.removeAnimation(forKey: "welcomeCorner")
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
