// Compile with yina/FadeableViewController.swift.
import AppKit

@main struct WindowChromeFadeTest {
  private final class ToolbarContent: NSView {
    override var isFlipped: Bool { true }
  }

  private final class PlayerWindow: NSWindow {
    var detachedClose: NSButton?
    override func standardWindowButton(_ type: NSWindow.ButtonType) -> NSButton? {
      if type == .closeButton, let detachedClose { return detachedClose }
      return super.standardWindowButton(type)
    }
  }

  @MainActor private static func checkHover() {
    let bounds = CGRect(x: 0, y: 0, width: 800, height: 92)
    let player = PlayerWindow(contentRect: bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    let titlebar = FullscreenTitlebar()
    titlebar.follow(player) // The host and backing don't exist at entry.
    let host = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    host.contentView = ToolbarContent(frame: bounds)
    let content = host.contentView!
    content.wantsLayer = true
    let root = content.layer!
    let controls = NSView(frame: CGRect(x: 0, y: -52, width: 800, height: 52))
    controls.wantsLayer = true
    content.addSubview(controls)
    let close = NSWindow.standardWindowButton(.closeButton, for: [.titled, .closable])!
    close.setFrameOrigin(NSPoint(x: 19, y: 19))
    controls.addSubview(close)
    player.detachedClose = close
    let unrelated = CALayer()
    unrelated.frame = CGRect(x: 0, y: 0, width: 20, height: 52)
    unrelated.backgroundColor = NSColor.white.cgColor
    root.insertSublayer(unrelated, at: 0)
    func insertFill() -> CALayer {
      let fill = CALayer()
      fill.backgroundColor = NSColor.white.cgColor
      fill.frame = controls.bounds
      root.insertSublayer(fill, at: 0)
      return fill
    }
    // Sample the composite over a dark movie pixel far from the buttons.
    func column(_ x: Int) -> [UInt8] {
      let context = CGContext(data: nil, width: 800, height: 92, bitsPerComponent: 8,
                              bytesPerRow: 3200, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.setFillColor(red: 0.2, green: 0.1, blue: 0.1, alpha: 1)
      context.fill(bounds)
      root.render(in: context)
      return (0..<92).map { context.data!.load(fromByteOffset: 3200 * $0 + 4 * x, as: UInt8.self) }
    }
    func pixel() -> UInt8 { column(400)[46] }
    let original = pixel()
    let first = insertFill()
    precondition(original < 100 && pixel() > 245)
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: host)
    precondition(pixel() == original && close.window === host)
    first.removeFromSuperlayer()
    let next = insertFill()
    precondition(pixel() > 245)
    controls.setFrameOrigin(.zero)
    precondition(pixel() == original && !controls.isHidden && controls.alphaValue == 1)
    precondition(!close.isHidden && unrelated.opacity == 1 && unrelated.backgroundColor != nil)
    next.backgroundColor = NSColor.darkGray.cgColor
    next.opacity = 1
    NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: host)
    precondition(pixel() == original)

    // At full display height the 52 pt row parks above the ordinary tile.
    // Its 14 pt close button would be visible at y=7 in the 33 pt camera strip.
    let light = CALayer()
    light.backgroundColor = NSColor.red.cgColor
    light.cornerRadius = 7
    root.addSublayer(light)
    func moveRow(_ top: CGFloat) {
      controls.setFrameOrigin(CGPoint(x: 0, y: top))
      light.frame = content.convert(close.bounds, from: close)
    }
    func lightVisible() -> Bool { column(Int(light.frame.midX)).contains { $0 > 240 } }
    var tile = host.frame
    tile.size.height -= 33
    moveRow(-19)
    precondition(light.frame.midY == 7 && lightVisible(), "Failed to reproduce parked controls")
    titlebar.controlFrame = tile
    precondition(!lightVisible() && root.mask?.frame.minY == 33, "Parked button leaked into video")
    moveRow(33)
    precondition(light.frame.midY == 59 && lightVisible() && pixel() == original, "Lost transparent rollover")
    moveRow(-19)
    precondition(!lightVisible())
    titlebar.controlFrame = nil
    precondition(root.mask == nil && lightVisible(), "Normal video retained the expanded mask")
    titlebar.controlFrame = tile
    titlebar.follow(nil)
    precondition(root.mask == nil, "Detached host retained its mask after exit")
    let after = insertFill()
    NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: host)
    precondition(after.opacity == 1 && !player.isVisible && !host.isVisible)
  }

  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    checkHover()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 260),
                          styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.title = "Fixture Show"
    let accessory = NSTitlebarAccessoryViewController()
    accessory.layoutAttribute = .bottom
    accessory.view = NSView(frame: NSRect(x: 0, y: 0, width: 0, height: 32))
    window.addTitlebarAccessoryViewController(accessory)
    let osc = NSView()
    window.contentView!.addSubview(osc)
    let fade = FadeableViewController()
    var chromePolicy = FadeableViewController.State.auto
    fade.add(osc) { .auto }
    fade.add(resolving: { window.playbackTitlebarContainer }) { chromePolicy }
    func title(in view: NSView) -> NSTextField? {
      if let text = view as? NSTextField, text.stringValue == window.title { return text }
      return view.subviews.lazy.compactMap { title(in: $0) }.first
    }
    for toolbarStyle in [nil, NSWindow.ToolbarStyle.unified, .unifiedCompact] {
      if let toolbarStyle { window.toolbar = NSToolbar(); window.toolbarStyle = toolbarStyle }
      window.contentView?.superview?.layoutSubtreeIfNeeded()
      fade.update()
      let chrome = window.playbackTitlebarContainer!
      let label = title(in: chrome)!
      precondition(!window.contentView!.isDescendant(of: chrome))
      precondition(accessory.view.isDescendant(of: chrome))
      for control in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        precondition(window.standardWindowButton(control)!.isDescendant(of: chrome))
      }
      var callbacks: [String] = []
      fade.setVisible(false, duration: 0.16, alongside: {}) { callbacks.append("first hide") }
      precondition(!chrome.isHidden && window.titleVisibility == .visible && !label.isHiddenOrHasHiddenAncestor)
      fade.setVisible(true, duration: 0.14, alongside: {}) { callbacks.append("first show") }
      fade.setVisible(false, duration: 0.18, alongside: {}) { callbacks.append("last hide") }
      let deadline = Date(timeIntervalSinceNow: 1)
      while fade.phase != .hidden && Date() < deadline {
        CATransaction.flush()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
      }
      precondition(fade.phase == .hidden && callbacks == ["last hide"], "An obsolete fade completed the current transition")
      precondition(chrome.isHidden && chrome.alphaValue == 0 && osc.isHidden && !window.contentView!.isHidden)
      window.title += " 2"
      precondition(title(in: chrome)!.isHiddenOrHasHiddenAncestor)
      fade.setVisible(true, duration: 0.1, alongside: {}) {}
      CATransaction.flush()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
      precondition(fade.phase == .shown && chrome.alphaValue == 1 && !chrome.isHidden && !osc.isHidden)
      // Sidebar/docked and fullscreen chrome can be pinned independently of the OSC.
      chromePolicy = .alwaysShown
      fade.update()
      fade.hideImmediately()
      precondition(!chrome.isHidden && osc.isHidden)
      chromePolicy = .auto
      fade.update()
      precondition(chrome.isHidden)
      fade.setVisible(true, duration: 0, alongside: {}) {}
    }
    precondition(!window.isVisible)
    print("PASS: title, proxy/traffic lights and native effects share one fade; pinned chrome, toolbar changes and reversals")
  }
}
