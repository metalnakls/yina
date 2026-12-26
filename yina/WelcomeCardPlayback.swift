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

  func awaitVideo(in controller: MainWindowController) {
    let layer = controller.videoView.videoLayer
#if IINA_ENABLE_METAL_RENDERER
    layer.onNextWelcomeFrame = { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self else { return }
      self.reveal(in: controller)
    }
    layer.update(force: true)
#endif
    // Audio-only files, an occluded drawable or a stalled decode must never
    // strand the player at the card size with its controls hidden.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self, weak controller] in
      guard let self, !self.revealed, let controller, controller.welcomePlayback === self else { return }
      self.beginExpansion(in: controller)
    }
  }

  private func reveal(in controller: MainWindowController) {
    guard !revealed else { return }
    revealed = true
    let delay = max(0, focusedAt + 0.14 - CACurrentMediaTime())
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak controller] in
      guard let self, let controller, controller.welcomePlayback === self else { return }
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.12
        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
        controller.videoViewContainer.animator().alphaValue = 1
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [weak self, weak controller] in
        guard let self, let controller, controller.welcomePlayback === self else { return }
        self.beginExpansion(in: controller)
      }
    }
  }

  private func beginExpansion(in controller: MainWindowController) {
    guard case .windowed = controller.fsState else { return }
    revealed = true
    // The WindowServer may still consider Welcome key during the crossfade.
    // The active open owns this transition until close, replacement or PiP.
    guard let window = controller.window, window.isVisible, !window.isMiniaturized,
          controller.pipStatus == .notInPIP, !NSApp.isHidden else {
      controller.finishWelcomePlayback()
      return
    }
    controller.videoViewContainer.alphaValue = 1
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
    NSAnimationContext.runAnimationGroup { context in
      context.duration = min(0.16, duration)
      context.timingFunction = ease
      welcome?.window?.animator().alphaValue = 0
    }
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
