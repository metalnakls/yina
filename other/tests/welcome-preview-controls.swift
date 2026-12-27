import AppKit

/// Standalone Welcome previews have no main nib to supply the app menus.
@MainActor
func installWelcomePreviewMenus(for window: NSWindow) {
  let app = NSApplication.shared
  let bar = NSMenu()
  func menu(_ title: String, in parent: NSMenu) -> NSMenu {
    let submenu = NSMenu(title: title)
    parent.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
    return submenu
  }

  let name = window.title
  let application = menu(name, in: bar)
  application.addItem(withTitle: "About " + name, action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
  application.addItem(.separator())
  app.servicesMenu = menu("Services", in: application)
  application.addItem(.separator())
  application.addItem(withTitle: "Hide " + name, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
  let others = application.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
  others.keyEquivalentModifierMask = [.command, .option]
  application.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
  application.addItem(.separator())
  application.addItem(withTitle: "Quit " + name, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

  let file = menu("File", in: bar)
  file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
  let view = menu("View", in: bar)
  let fullScreen = view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
  fullScreen.keyEquivalentModifierMask = [.command, .control]
  let windows = menu("Window", in: bar)
  windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
  windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
  windows.addItem(.separator())
  windows.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
  app.mainMenu = bar
  app.windowsMenu = windows
}
