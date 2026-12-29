// Compile with yina/FadeableViewController.swift.
import AppKit

@main struct WindowChromeFadeTest {
  @MainActor static func checkFullscreenTitlebar() {
    // Recorded fullscreen host. Its solid fill is a sibling of the title row.
    let host = CALayer()
    host.frame = CGRect(x: 0, y: 0, width: 1512, height: 92)
    func add(_ layer: CALayer = CALayer()) -> CALayer {
      layer.frame = CGRect(x: 0, y: 0, width: 1512, height: 52)
      layer.backgroundColor = NSColor.white.cgColor
      host.addSublayer(layer)
      return layer
    }
    let film = add()
    film.frame = host.bounds
    let material = add()
    material.backgroundColor = NSColor.white.withAlphaComponent(0.5).cgColor
    let artwork = add()
    artwork.contents = NSImage(size: NSSize(width: 4, height: 4))
    let fill = add()
    let label = add(CATextLayer())
    let row = add()
    let button = CALayer()
    row.addSublayer(button)
    let overlay = add()
    for _ in 0..<2 {
      NSWindow.clearTitlebarFill(behind: row)
      precondition(fill.isHidden)
      precondition([film, material, artwork, label, row, button, overlay].allSatisfy { !$0.isHidden })
    }
  }

  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    checkFullscreenTitlebar()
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
