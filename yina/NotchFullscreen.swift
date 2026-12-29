import AppKit
import ObjectiveC

/// Scope the AppKit fullscreen hooks to player windows.
@MainActor protocol NotchFullscreenHosting: AnyObject {
  var notchFullscreen: NotchFullscreen { get }
}

@MainActor final class NotchFullscreen {
  private var display: CGRect?
  // The movie may cover the camera strip. Native controls stay in this tile.
  private(set) var originalFrame: CGRect?
  private var previousLevel: NSWindow.Level?
  private(set) var horizontalExtension: CGFloat = 0

  static func isNativeTile(_ frame: CGRect, screen: CGRect, inset: CGFloat) -> Bool {
    inset > 0 && abs(frame.minX - screen.minX) <= 1 && abs(frame.width - screen.width) <= 1 &&
      abs(frame.minY - screen.minY) <= 1 && abs(screen.maxY - frame.maxY - inset) <= 2
  }

  var isExpanded: Bool { display != nil }

  @discardableResult static func installForPlayer() -> Bool {
    hooksInstalled
  }

  /// Arm the tile overrides before AppKit creates its fullscreen Space.
  func prepare(window: NSWindow, eligible: Bool, enabled: Bool) {
    guard Self.hooksInstalled, eligible, enabled, display == nil, let screen = window.screen,
          screen.auxiliaryTopLeftArea != nil, screen.safeAreaInsets.top > 0 else { return }
    let full = screen.frame
    let native = CGRect(x: full.minX, y: full.minY, width: full.width,
                        height: full.height - screen.safeAreaInsets.top)
    originalFrame = native
    display = full
  }

  func update(window: NSWindow, eligible: Bool, enabled: Bool) {
    guard Self.hooksInstalled, eligible, enabled, window.styleMask.contains(.fullScreen), let screen = window.screen,
          screen.auxiliaryTopLeftArea != nil, screen.safeAreaInsets.top > 0 else {
      restore(window: window)
      return
    }
    if display != screen.frame {
      restore(window: window)
      guard Self.isNativeTile(window.frame, screen: screen.frame, inset: screen.safeAreaInsets.top) else { return }
      prepare(window: window, eligible: true, enabled: true)
      originalFrame = window.frame
    }
    guard let native = originalFrame else { return }
    if previousLevel == nil { previousLevel = window.level }
    horizontalExtension = native.width * (screen.frame.height / native.height - 1) / 2
    raise(window)
    if window.frame != screen.frame { window.setFrame(screen.frame, display: true) }
    reassertLevel(after: window)
  }

  func reassertLevel(after window: NSWindow) {
    DispatchQueue.main.async { [weak self, weak window] in
      if let self, let window { self.raise(window) }
    }
  }

  func yieldLevel(_ window: NSWindow) {
    // Launchers such as Raycast can take key focus without deactivating YINA.
    if let previousLevel, window.level != previousLevel { window.level = previousLevel }
  }

  private func raise(_ window: NSWindow) {
    guard let display, display == window.screen?.frame, previousLevel != nil,
          window.styleMask.contains(.fullScreen), window.isKeyWindow else { return }
    let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
    if window.level < level { window.level = level }
  }

  func restore(window: NSWindow, leavingSpace: Bool = false) {
    guard let display else { return }
    self.display = nil
    horizontalExtension = 0
    yieldLevel(window)
    if !leavingSpace, window.styleMask.contains(.fullScreen), window.screen?.frame == display,
       let originalFrame, window.frame != originalFrame {
      window.setFrame(originalFrame, display: true)
    }
    previousLevel = nil
    originalFrame = nil
  }

  private func adjusted(_ proposed: CGRect) -> CGRect {
    guard let display, let originalFrame,
          abs(proposed.minX - originalFrame.minX) <= 1, abs(proposed.width - originalFrame.width) <= 1,
          abs(proposed.minY - originalFrame.minY) <= 1, proposed.maxY < display.maxY - 0.5
    else { return proposed }
    var expanded = proposed
    expanded.size.height = display.maxY - proposed.minY
    return expanded
  }

  // Horizon installs all three hooks together before creating a fullscreen Space.
  // Forward AppKit’s results for windows without an armed player state.
  private static let hooksInstalled: Bool = {
    let rectEncoding = "{CGRect={CGPoint=dd}{CGSize=dd}}"
    let names = ["_frameForFullScreenMode", "_frameForFullScreenModeInRect:", "_visibleTileFrameForFullScreen"]
    let hooks = names.compactMap { name -> (Method, Selector, Bool)? in
      let selector = NSSelectorFromString(name)
      let takesRect = name.hasSuffix(":")
      guard let method = class_getInstanceMethod(NSWindow.self, selector),
            method_getNumberOfArguments(method) == (takesRect ? 3 : 2) else { return nil }
      let result = method_copyReturnType(method)
      defer { free(result) }
      guard String(cString: result) == rectEncoding else { return nil }
      if takesRect {
        guard let arg = method_copyArgumentType(method, 2) else { return nil }
        defer { free(arg) }
        guard String(cString: arg) == rectEncoding else { return nil }
      }
      return (method, selector, takesRect)
    }
    guard hooks.count == names.count else { return false }
    for (method, selector, takesRect) in hooks {
      let original = method_getImplementation(method)
      let replacement: IMP
      if takesRect {
        let call = unsafeBitCast(original, to: (@convention(c) (NSWindow, Selector, CGRect) -> CGRect).self)
        let block: @convention(block) (NSWindow, CGRect) -> CGRect = { window, rect in
          adjust(window, call(window, selector, rect))
        }
        replacement = imp_implementationWithBlock(block)
      } else {
        let call = unsafeBitCast(original, to: (@convention(c) (NSWindow, Selector) -> CGRect).self)
        let block: @convention(block) (NSWindow) -> CGRect = { window in adjust(window, call(window, selector)) }
        replacement = imp_implementationWithBlock(block)
      }
      method_setImplementation(method, replacement)
    }
    return true
  }()

  private static func adjust(_ window: NSWindow, _ frame: CGRect) -> CGRect {
    (window as? NotchFullscreenHosting)?.notchFullscreen.adjusted(frame) ?? frame
  }
}
