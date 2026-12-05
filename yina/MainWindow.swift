//
//  MainWindow.swift
//  yina
//
//  Created by Collider LI on 10/1/2018.
//  Copyright © 2018 lhc. All rights reserved.
//

import Cocoa
import SwiftUI

class MainWindow: CommonWindow, NotchFullscreenHosting {
  let notchFullscreen = NotchFullscreen()

  override func toggleFullScreen(_ sender: Any?) {
    if !styleMask.contains(.fullScreen) { (windowController as? MainWindowController)?.prepareNotchFullscreen() }
    super.toggleFullScreen(sender)
  }

  override func keyDown(with event: NSEvent) {
    if menu?.performKeyEquivalent(with: event) == true {
      return
    }
    /// Forward all key events which the window receives to its controller.
    /// This allows `ESC` & `TAB` key bindings to work, instead of getting swallowed by
    /// MacOS keyboard focus navigation (which we don't use).
    if let controller = windowController as? MainWindowController {
      controller.keyDown(with: event)
    } else {
      super.keyDown(with: event)
    }
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if let controller = windowController as? MainWindowController, controller.quickSettingsHost != nil {
      let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .function])
      if (event.keyCode == 53 && modifiers.isEmpty) ||
         (modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "w") {
        PlaybackSettingsWindowController.dismiss(for: controller.player)
        return true
      }
    }
    /// AppKit by default will prioritize menu item key equivalents over arrow key navigation
    /// (although for some reason it is the opposite for `ESC`, `TAB`, `ENTER` or `RETURN`).
    /// Need to add an explicit check here for arrow keys to ensure that they always work when desired.
    if let responder = firstResponder, shouldFavorArrowKeyNavigation(for: responder) {

      let keyCode = KeyCodeHelper.mpvKeyCode(from: event)
      let normalizedKeyCode = KeyCodeHelper.normalizeMpv(keyCode)

      switch normalizedKeyCode {
      case "UP", "DOWN", "LEFT", "RIGHT":
        // Send arrow keys to view to enable key navigation
        responder.keyDown(with: event)
        return true
      default:
        break
      }
    }
    return super.performKeyEquivalent(with: event)
  }

  private func shouldFavorArrowKeyNavigation(for responder: NSResponder) -> Bool {
    return responder as? NSTextView != nil
  }

}

class MainWindowContentView: PlayerOverlayCanvas {
  override func resetCursorRects() {
    guard let controller = window?.windowController as? MainWindowController else { return }
    for side in [SidebarController.Side.leading, .trailing] where controller.sidebars.sideBar(for: side).status != .hidden {
      addCursorRect(controller.sidebars.resizeHandleRect(for: side), cursor: .resizeLeftRight)
    }
  }

  /// Invoked automatically when the view’s geometry changes such that its tracking areas need to be recalculated.
  ///
}

/// Hosts the video beneath AppKit's native soft titlebar edge effect. The video
/// fills the clip view and never scrolls; wheel events still reach the player.
final class VideoBackdropView: NSScrollView {
  private final class FixedClipView: NSClipView {
    override func scroll(to newOrigin: NSPoint) {
      super.scroll(to: .zero)
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
      NSRect(origin: .zero, size: proposedBounds.size)
    }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    contentView = FixedClipView()
    contentView.drawsBackground = false
    drawsBackground = false
    borderType = .noBorder
    hasHorizontalScroller = false
    hasVerticalScroller = false
    horizontalScrollElasticity = .none
    verticalScrollElasticity = .none
    allowsMagnification = false
    isTouchScrollingEnabled = false
    automaticallyAdjustsContentInsets = true
    translatesAutoresizingMaskIntoConstraints = false
  }

  override func scrollWheel(with event: NSEvent) {
    nextResponder?.scrollWheel(with: event)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// SwiftUI owns the full-window surface ordering and size. The AppKit views
// retain their identities because mpv and system PiP reparent the video.
struct PlayerRootView: View {
  let videoBackdrop: NSView
  @ObservedObject var pipPlaceholder: PiPPlaceholderState
  let overlay: NSView

  var body: some View {
    ZStack {
      PlayerNativeSurface(view: videoBackdrop)
      if pipPlaceholder.isVisible {
        PiPPlaceholderView()
      }
      PlayerNativeSurface(view: overlay)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .ignoresSafeArea()
  }
}

final class PiPPlaceholderState: ObservableObject {
  @Published var isVisible = false
}

private struct PiPPlaceholderView: View {
  private let hint = NSLocalizedString("pip.playing_in_background",
    value: "This video is playing in picture in picture",
    comment: "Shown over the video window while in picture in picture")

  var body: some View {
    ZStack {
      Color.black
      Image(systemName: "pip")
        .font(.system(size: 80, weight: .thin))
        .overlay(alignment: .bottom) {
          Text(verbatim: hint)
            .font(.system(size: NSFont.systemFontSize))
            .fixedSize()
            .alignmentGuide(.bottom) { $0[.top] - 20 }
        }
        .foregroundStyle(.primary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .contentShape(Rectangle())
    .environment(\.colorScheme, .dark)
  }
}

private struct PlayerNativeSurface: NSViewRepresentable {
  let view: NSView

  func makeNSView(context: Context) -> NSView { view }
  func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Empty overlay space yields to the video. AppKit controls retain native hit testing.
class PlayerOverlayCanvas: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point), hit !== self else { return nil }
    return hit
  }
}
