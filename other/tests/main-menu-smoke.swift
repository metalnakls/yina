// xcrun swiftc -parse-as-library yina/AppEnvironment.swift yina/ApplicationMenus.swift other/tests/main-menu-smoke.swift -o /tmp/yina-main-menu-smoke
// /tmp/yina-main-menu-smoke other/tests/main-menu-contract.json
import Cocoa

private final class MenuTarget: NSObject, NSApplicationDelegate, NSMenuItemValidation {
  var opens: [Int] = []
  var urlOpens = 0
  var debugDumps = 0
  var githubOpens = 0
  var selectedChapter: Int?
  var selectedPlaylistIndex: Int?
  var allowPlayerAction = false
  var playerActionValue: String?
  var recentURL: URL?
  var settingsOpens = 0
  var keyBindingsOpens = 0
  @objc func showPreferences(_ sender: NSMenuItem) { settingsOpens += 1 }
  @objc func showKeyBindings(_ sender: NSMenuItem) { keyBindingsOpens += 1 }
  @objc func openFile(_ sender: NSMenuItem) { opens.append(sender.tag) }
  @objc func playerAction(_ sender: NSMenuItem) { playerActionValue = sender.representedObject as? String }
  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    item.action == #selector(playerAction(_:)) ? allowPlayerAction : true
  }
  @objc func menuPlaylistItem(_ sender: NSMenuItem) { selectedPlaylistIndex = sender.tag }
  @objc func menuChapterSwitch(_ sender: NSMenuItem) { selectedChapter = sender.tag }
  @objc func dumpDebugInfo(_ sender: NSMenuItem) { debugDumps += 1 }
  @objc func githubAction(_ sender: NSMenuItem) { githubOpens += 1 }
  @objc func openURL(_ sender: NSMenuItem) { urlOpens += 1 }
  @objc func openRecent(_ sender: NSMenuItem) { recentURL = sender.representedObject as? URL }
}
private struct Contract: Decodable {
  let route: [Int]
  let title: String
  let key: String
  let flags: [String]
  let tag: Int
  let hidden: Bool
  let enabled: Bool
  let alternate: Bool
  let separator: Bool
  let action: String?
  let target: String
  let binding: String?
}
@main struct MenuSmoke {
  static func main() throws {
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    let delegate = MenuTarget(), updater = NSObject(), fonts = NSObject()
    let menus = ApplicationMenus(applicationDelegate: delegate, updater: updater, fontManager: fonts)
    let contract = try JSONDecoder().decode([Contract].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
    var actualCount = 0
    func count(_ menu: NSMenu) {
      actualCount += menu.numberOfItems
      menu.items.forEach { if let submenu = $0.submenu { count(submenu) } }
    }
    count(menus.mainMenu); count(menus.dockMenu)
    precondition(actualCount == contract.count,
                 "Menu item count mismatch: expected \(contract.count), actual \(actualCount)")
    let flags: [String: NSEvent.ModifierFlags] = ["command": .command, "option": .option, "shift": .shift, "control": .control]
    for entry in contract {
      var menu = entry.route[0] == 0 ? menus.mainMenu! : menus.dockMenu!
      let route = Array(entry.route.dropFirst())
      for index in route.dropLast() { menu = menu.item(at: index)!.submenu! }
      let item = menu.item(at: route.last!)!
      let label = "Menu contract mismatch: expected \(entry.title) at \(entry.route), got \(item.title), hidden=\(item.isHidden), alternate=\(item.isAlternate), tag=\(item.tag)"
      precondition(item.title == entry.title && item.keyEquivalent == entry.key, label)
      precondition(item.tag == entry.tag && item.isHidden == entry.hidden && item.isAlternate == entry.alternate, label)
      precondition(item.isSeparatorItem == entry.separator, label)
      if !entry.separator { precondition(item.isEnabled == entry.enabled, label) }
      precondition(item.keyEquivalentModifierMask == entry.flags.reduce([]) { $0.union(flags[$1]!) }, label)
      // AppKit supplies its own submenu-opening action when a submenu is assigned.
      let usesSwiftUIDispatch = entry.route.first == 1 || entry.binding == "open" ||
        entry.binding == "openURL" || ["dumpDebugInfo:", "githubAction:"].contains(entry.action ?? "")
      if !usesSwiftUIDispatch {
        if item.submenu == nil || entry.action != nil {
          precondition(item.action.map(NSStringFromSelector) == entry.action, label)
        }
        switch entry.target {
        case "applicationDelegate": precondition(item.target === delegate, label)
        case "updater": precondition(item.target === updater, label)
        case "fontManager": precondition(item.target === fonts, label)
        default: if item.submenu == nil { precondition(item.target == nil, label) }
        }
      }
      if let binding = entry.binding { precondition(menus.item(binding) === item, label) }
    }
    precondition(menus.mainMenu.items.filter { !$0.isHidden }.map(\.title) ==
                 ["yina", "File", "View", "Window", "Help"])
    let sharedShow = menus.menu("fileMenu").items.first { $0.title == "Shared Show" }
    precondition(!AppEnvironment.sharedShowEnabled && sharedShow?.isHidden == true && sharedShow?.isEnabled == false,
                 "Shared Show must stay unavailable without moving other File menu actions")
    // Removed commands remain available to player shortcuts without appearing in the menu bar.
    for binding in ["pause", "nextMedia", "previousMedia", "fullScreen", "liveText", "showExtensions"] {
      precondition(menus.item(binding).menu !== menus.menu("fileMenu"))
      precondition(menus.item(binding).menu !== menus.menu("videoMenu"))
    }
    menus.menu("helpMenu").performActionForItem(at: 0)
    menus.menu("helpMenu").performActionForItem(at: 1)
    precondition(delegate.debugDumps == 1 && delegate.githubOpens == 1, "Help actions did not reach the application delegate")
    menus.dockMenu.performActionForItem(at: 0)
    menus.dockMenu.performActionForItem(at: 1)
    precondition(delegate.opens == [0] && delegate.urlOpens == 1, "Dock actions did not reach the application delegate")
    delegate.opens.removeAll()
    menus.install(in: application)
    menus.menu("fileMenu").update()
    precondition(sharedShow?.isHidden == true && menus.menu("sharedShowMenu").items.isEmpty)
    precondition(application.mainMenu === menus.mainMenu)
    precondition(application.servicesMenu === menus.menu("servicesMenu"))
    precondition(application.windowsMenu === menus.menu("windowsMenu"))
    precondition(application.helpMenu === menus.menu("helpMenu"))
    let help = menus.menu("helpMenu")
    help.performActionForItem(at: help.indexOfItem(withTitle: "Dump Debug Info"))
    help.performActionForItem(at: help.indexOfItem(withTitle: "GitHub"))
    precondition(delegate.debugDumps == 2 && delegate.githubOpens == 2, "registered Help menu lost its actions")
    for modifiers: NSEvent.ModifierFlags in [[.command]] {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
        timestamp: 0, windowNumber: 0, context: nil, characters: "o", charactersIgnoringModifiers: "o",
        isARepeat: false, keyCode: 31)!
      precondition(menus.mainMenu.performKeyEquivalent(with: event))
    }
    let settingsEvent = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
      timestamp: 0, windowNumber: 0, context: nil, characters: ",", charactersIgnoringModifiers: ",",
      isARepeat: false, keyCode: 43)!
    precondition(menus.mainMenu.performKeyEquivalent(with: settingsEvent))
    precondition(delegate.settingsOpens == 1)
    let bindings = menus.menu("windowsMenu").items.first { $0.action == #selector(MenuTarget.showKeyBindings(_:)) }!
    precondition(bindings.isHidden)
    application.sendAction(bindings.action!, to: bindings.target, from: bindings)
    precondition(delegate.keyBindingsOpens == 1)
    menus.dockMenu.performActionForItem(at: 0)
    precondition(delegate.opens == [0, 0])

    application.delegate = delegate
    let appMenu = menus.menu("applicationMenu")
    let reference = NSMenu()
    for (title, action) in [("Hide yina", "hide:"), ("Hide Others", "hideOtherApplications:"),
                            ("Show All", "unhideAllApplications:"), ("Quit yina", "terminate:")] {
      let expected = NSMenuItem(title: title, action: NSSelectorFromString(action), keyEquivalent: "")
      reference.addItem(expected)
    }
    reference.update()
    appMenu.update()
    for expected in reference.items {
      let actual = appMenu.item(withTitle: expected.title)!
      precondition(actual.action == expected.action && actual.isEnabled == expected.isEnabled,
                   "hosted application action did not match native validation: \(expected.title)")
    }
    let speed = menus.item("speedUp")
    speed.action = #selector(MenuTarget.playerAction(_:))
    speed.target = delegate
    speed.representedObject = "remapped"
    speed.keyEquivalent = "k"
    speed.keyEquivalentModifierMask = [.option, .command]
    menus.menu("speedMenu").update()
    precondition(!speed.isEnabled, "player command ignored disabled validation")
    delegate.allowPlayerAction = true
    menus.menu("speedMenu").update()
    precondition(speed.isEnabled && speed.keyEquivalent == "k" && speed.keyEquivalentModifierMask == [.option, .command],
                 "player validation or remapped shortcut was lost")
    menus.menu("speedMenu").performActionForItem(at: 0)
    precondition(delegate.playerActionValue == "remapped", "player action did not receive its represented value")

    let fixtureWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                 styleMask: .titled, backing: .buffered, defer: false)
    application.addWindowsItem(fixtureWindow, title: "Synthetic Window", filename: false)
    precondition(menus.menu("windowsMenu").items.contains { $0.title == "Synthetic Window" },
                 "system window entry was not added")
    application.removeWindowsItem(fixtureWindow)
    precondition(!menus.menu("windowsMenu").items.contains { $0.title == "Synthetic Window" },
                 "system window entry was not removed")

    menus.playlistModel.update([PlaybackMenuEntry(id: 0, title: "First.mkv", current: true),
                                   PlaybackMenuEntry(id: 1, title: "Second.mkv", current: false)])
    let playlist = menus.menu("playlistMenu")
    let playlistDeadline = Date().addingTimeInterval(2)
    while playlist.numberOfItems != 2 && Date() < playlistDeadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(playlist.items.map(\.title) == ["First.mkv", "Second.mkv"], "playlist entries did not update")
    precondition(playlist.items.map(\.state) == [.on, .off], "current playlist item mark was lost")
    playlist.performActionForItem(at: 1)
    precondition(delegate.selectedPlaylistIndex == 1, "playlist action lost its index")

    menus.chapterModel.update([PlaybackMenuEntry(id: 0, title: "00:00 – One", current: true),
                                  PlaybackMenuEntry(id: 1, title: "01:00 – Two", current: false)])
    let chapter = menus.menu("chapterMenu")
    let chapterDeadline = Date().addingTimeInterval(2)
    while chapter.numberOfItems != 2 && Date() < chapterDeadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(chapter.items.map(\.title) == ["00:00 – One", "01:00 – Two"], "chapter entries did not update")
    precondition(chapter.items.map(\.state) == [.on, .off], "current chapter mark was lost")
    chapter.performActionForItem(at: 1)
    precondition(delegate.selectedChapter == 1, "chapter action lost its index")

    // Exercise native-list adaptation without reading or modifying the user's recent documents.
    var urls = [URL(fileURLWithPath: "/tmp/first/movie.mkv"), URL(fileURLWithPath: "/tmp/second/movie.mkv")]
    let gate = DispatchSemaphore(value: 0)
    var clears = 0
    menus.configureRecentDocuments(target: delegate, openAction: #selector(MenuTarget.openRecent(_:)),
                                   urls: { gate.wait(); return urls }, clear: { urls = []; clears += 1 })
    let recent = menus.menu("recentDocumentsMenu")
    // Native recents are populated when the menu opens, not during startup.
    recent.delegate?.menuNeedsUpdate?(recent)
    precondition(recent.numberOfItems == 1)
    let start = Date()
    recent.delegate?.menuWillOpen?(recent)
    recent.delegate?.menuNeedsUpdate?(recent)
    precondition(Date().timeIntervalSince(start) < 0.1, "Blocked keyboard/menu handling")
    precondition(recent.numberOfItems == 1)
    gate.signal()
    let deadline = Date().addingTimeInterval(2)
    while recent.numberOfItems != 4 && Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(recent.numberOfItems == 4)
    precondition(recent.items[0].toolTip != recent.items[1].toolTip)
    recent.performActionForItem(at: 1)
    precondition(delegate.recentURL == urls[1])
    recent.performActionForItem(at: 3)
    precondition(clears == 1 && recent.numberOfItems == 1 && !recent.items[0].isEnabled)
    print("PASS: \(contract.count) menu entries, shortcuts, bindings, system menus, SwiftUI actions and recents.")
  }
}
