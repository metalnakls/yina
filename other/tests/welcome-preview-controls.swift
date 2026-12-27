import AppKit

/// Number keys change only the size of the preview. Keep modified
/// shortcuts in AppKit and accept the number pad on extended keyboards.
func welcomePreviewCount(for event: NSEvent) -> Int? {
  guard event.type == .keyDown,
        event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
  let row: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
  let pad: [UInt16] = [82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
  return row.firstIndex(of: event.keyCode) ?? pad.firstIndex(of: event.keyCode)
}

/// Build the preview deck once. Repeating artwork can then share a CGImage
/// while each card keeps a stable identity, phase and position across counts.
func welcomePreviewDeck(_ saved: [(show: ShowFolder, art: ShowFolderCardArtwork)])
  -> [(show: ShowFolder, art: ShowFolderCardArtwork)] {
  guard !saved.isEmpty else { return [] }
  var deck = Array(saved.prefix(9))
  while deck.count < 9 {
    let (source, artwork) = saved[deck.count % saved.count]
    let folder = URL(fileURLWithPath: "/fixtures/welcome/\(deck.count)", isDirectory: true)
    let card = ShowFolder(folderURL: folder, primaryTitle: source.primaryTitle, resumeURL: source.resumeURL,
                          secondaryTitle: source.secondaryTitle, lastPlayedAt: source.lastPlayedAt,
                          position: source.position, duration: source.duration,
                          thumbnailCacheName: source.thumbnailCacheName,
                          movieIdentity: source.isMovie ? folder.path : nil)
    deck.append((card, artwork))
  }
  return deck
}

/// Keep the material choice on the preview, so new cards inherit it.
@MainActor final class WelcomePreviewGlass: NSObject {
  let item = NSMenuItem(title: "Clear Glass", action: #selector(toggle), keyEquivalent: "b")
  var changed: (() -> Void)?
  var style: NSGlassEffectView.Style { item.state == .on ? .clear : .regular }

  override init() {
    super.init()
    item.target = self
    item.keyEquivalentModifierMask = []
  }

  @objc func toggle() {
    item.state = item.state == .on ? .off : .on
    changed?()
  }
}

/// Standalone Welcome previews have no main nib to supply the app menus.
@MainActor
func installWelcomePreviewMenus(for window: NSWindow, glass: WelcomePreviewGlass? = nil) {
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
  if let glass {
    view.addItem(glass.item)
    view.addItem(.separator())
  }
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
