import Cocoa
import SwiftUI

/// Owns the former main nib's menu tree. Dynamic playback menus remain in MenuController.
final class ApplicationMenus {
  enum Target { case responderChain, applicationDelegate, updater, fontManager }
  struct Definition {
    let title: String
    let binding: String?
    let items: [Item]
    static func menu(_ title: String, binding: String?, items: [Item]) -> Definition {
      Definition(title: title, binding: binding, items: items)
    }
  }
  struct Item {
    let title: String
    let binding: String?
    let key: String
    let modifiers: NSEvent.ModifierFlags
    let action: String?
    let target: Target
    let tag: Int
    let hidden: Bool
    let enabled: Bool
    let alternate: Bool
    let separator: Bool
    let submenu: Definition?
    static func item(_ title: String, binding: String? = nil, key: String = "",
                     modifiers: NSEvent.ModifierFlags = [.command], action: String? = nil,
                     target: Target = .responderChain, tag: Int = 0, hidden: Bool = false,
                     enabled: Bool = true, alternate: Bool = false, submenu: Definition? = nil) -> Item {
      Item(title: title, binding: binding, key: key, modifiers: modifiers, action: action,
           target: target, tag: tag, hidden: hidden, enabled: enabled, alternate: alternate,
           separator: false, submenu: submenu)
    }
    static func separator(binding: String? = nil, hidden: Bool = false) -> Item {
      Item(title: "", binding: binding, key: "", modifiers: [], action: nil,
           target: .responderChain, tag: 0, hidden: hidden, enabled: true,
           alternate: false, separator: true, submenu: nil)
    }
  }

  private var menuBindings: [String: NSMenu] = [:]
  private var itemBindings: [String: NSMenuItem] = [:]
  private var targets: [Target: AnyObject]
  private var recentDocuments: RecentDocumentsMenuController?
  let chapterModel = PlaybackMenuList()
  let playlistModel = PlaybackMenuList()
  private(set) var mainMenu: NSMenu!
  private(set) var dockMenu: NSMenu!

  init(applicationDelegate: AnyObject, updater: AnyObject, fontManager: AnyObject) {
    targets = [.applicationDelegate: applicationDelegate, .updater: updater, .fontManager: fontManager]
    mainMenu = build(Self.mainDefinition)
    let appItem = mainMenu.items[0]
    let appMenu = NSHostingMenu(rootView: AppMenuContent(target: applicationDelegate, updater: updater))
    appMenu.title = "yina"
    appMenu.autoenablesItems = true
    appMenu.items.filter(\.isSeparatorItem).forEach { $0.keyEquivalentModifierMask = [] }
    let services = NSMenu(title: "Services")
    appMenu.item(at: 6)!.submenu = services
    menuBindings["servicesMenu"] = services
    itemBindings["exportManagedDefaults"] = appMenu.item(at: 4)!
    itemBindings["exportManagedDefaults"]?.isHidden = true
    for (index, action, target) in [
      (0, "showAboutWindow:", applicationDelegate as AnyObject?),
      (1, "checkForUpdates:", updater as AnyObject?),
      (3, "showPreferences:", applicationDelegate as AnyObject?),
      (4, "exportManagedDefaults:", applicationDelegate as AnyObject?),
      (8, "hide:", nil), (9, "hideOtherApplications:", nil),
      (10, "unhideAllApplications:", nil), (12, "terminate:", nil),
    ] {
      appMenu.item(at: index)!.action = NSSelectorFromString(action)
      appMenu.item(at: index)!.target = target
    }
    appItem.submenu = appMenu
    menuBindings["applicationMenu"] = appMenu
    let helpItem = mainMenu.items.first { $0.submenu === menu("helpMenu") }!
    let help = NSHostingMenu(rootView: HelpMenuContent(target: applicationDelegate))
    help.title = "Help"
    help.autoenablesItems = true
    helpItem.submenu = help
    menuBindings["helpMenu"] = help
    itemBindings["debugDump"] = help.item(at: 0)!
    organizeMainMenu()
    installPlaylistMenu()
    installFileMenu(target: applicationDelegate)
    installViewMenu()
    installWindowMenu(target: applicationDelegate)
    installChapterMenu()
#if DEBUG
    itemBindings["exportManagedDefaults"]?.isHidden = false
#endif
    dockMenu = NSHostingMenu(rootView: DockMenuContent(target: applicationDelegate))
    // Menu items retain neither their targets nor their delegates.
    targets.removeAll()
  }

  /// Keep detached command objects for existing shortcut bindings and context-menu actions.
  /// Only the curated menus below are installed in the menu bar.
  private func organizeMainMenu() {
    func move(_ item: NSMenuItem, to menu: NSMenu) {
      item.menu?.removeItem(item)
      menu.addItem(item)
    }
    let file = menu("fileMenu")
    let view = menu("videoMenu")

    let windows = menu("windowsMenu")
    let floatPlaceholder = NSMenuItem()
    floatPlaceholder.keyEquivalentModifierMask = []
    windows.insertItem(floatPlaceholder, at: 0)
    windows.insertItem(.separator(), at: 1)
    let bindings = NSMenuItem(title: "Key Bindings…", action: NSSelectorFromString("showKeyBindings:"), keyEquivalent: "")
    bindings.isHidden = true
    bindings.target = targets[.applicationDelegate]
    windows.insertItem(bindings, at: 2)
    windows.items.first { $0.action == NSSelectorFromString("showLogWindow:") }?.allowsKeyEquivalentWhenHidden = true

    let application = mainMenu.items[0]
    let edit = mainMenu.items.first { $0.title == "Edit" }!
    let fileItem = mainMenu.items.first { $0.submenu === file }!
    let viewItem = mainMenu.items.first { $0.submenu === view }!
    let chapters = item("chapter")
    chapters.isHidden = true
    let windowItem = mainMenu.items.first { $0.submenu === windows }!
    let helpItem = mainMenu.items.first { $0.submenu === menu("helpMenu") }!
    viewItem.title = "View"
    view.title = "View"
    mainMenu.removeAllItems()
    for command in [application, fileItem, edit, viewItem, chapters, windowItem, helpItem] {
      move(command, to: mainMenu)
    }
  }

  private func installPlaylistMenu() {
    let playlistItem = item("playlist")
    let old = playlistItem.submenu!
    playlistItem.submenu = nil
    let hosted = NSHostingMenu(rootView: PlaybackListMenuContent(model: playlistModel, action: NSSelectorFromString("menuPlaylistItem:")))
    hosted.title = old.title
    playlistItem.submenu = hosted
    menuBindings["playlistMenu"] = hosted
  }

  private func installFileMenu(target: AnyObject) {
    let original = menu("fileMenu")
    let holder = mainMenu.items.first { $0.submenu === original }!
    let hosted = NSHostingMenu(rootView: FileMenuContent(target: target))
    hosted.title = "File"
    hosted.autoenablesItems = true
    let recent = menu("recentDocumentsMenu")
    let playlist = menu("playlistMenu")
    let shared = menu("sharedShowMenu")
    let plugins = menu("pluginMenu")
    let other = menu("otherKeyBindingsMenu")
    for (index, submenu) in [(2, recent), (6, playlist), (7, shared), (8, plugins), (11, other)] {
      submenu.supermenu?.items.first(where: { $0.submenu === submenu })?.submenu = nil
      hosted.item(at: index)!.submenu = submenu
      hosted.item(at: index)!.keyEquivalentModifierMask = []
    }
    hosted.item(at: 2)!.tag = 901
    hosted.item(at: 11)!.isHidden = true
    for (index, binding) in [(0, "open"), (1, "openURL"), (4, "jumpTo"), (5, "screenshot"),
                             (6, "playlist"), (7, "sharedShow"), (8, "pluginMenuItem")] {
      let replacement = hosted.item(at: index)!
      if index >= 6 { item(binding).menu?.removeItem(item(binding)) }
      if index == 4 || index == 5 {
        replacement.action = nil
        replacement.target = nil
      }
      itemBindings[binding] = replacement
    }
    // Keep the dynamic submenu slots stable for Playlist, Plugins and key bindings.
    item("sharedShow").isHidden = !AppEnvironment.sharedShowEnabled
    item("sharedShow").isEnabled = AppEnvironment.sharedShowEnabled
    hosted.item(at: 0)!.keyEquivalent = "o"
    hosted.item(at: 0)!.keyEquivalentModifierMask = [.command]
    hosted.item(at: 1)!.keyEquivalent = "O"
    hosted.item(at: 1)!.keyEquivalentModifierMask = [.shift, .command]
    hosted.item(at: 4)!.keyEquivalent = "j"
    hosted.item(at: 4)!.keyEquivalentModifierMask = [.command]
    hosted.item(at: 5)!.keyEquivalent = "S"
    hosted.item(at: 5)!.keyEquivalentModifierMask = [.shift, .command]
    let close = hosted.item(at: 10)!
    close.action = #selector(NSWindow.performClose(_:))
    close.target = nil
    holder.submenu = hosted
    menuBindings["fileMenu"] = hosted
  }

  private func installViewMenu() {
    let original = menu("videoMenu")
    let holder = mainMenu.items.first { $0.submenu === original }!
    let hosted = NSHostingMenu(rootView: PlayerViewMenuContent())
    hosted.title = "View"
    hosted.autoenablesItems = true
    hosted.item(at: 0)!.keyEquivalentModifierMask = .command
    let speed = hosted.item(at: 0)!.submenu!
    speed.autoenablesItems = true
    let replacements: [(NSMenuItem, String)] = [
      (speed.item(at: 0)!, "speedUp"), (speed.item(at: 1)!, "speedDown"),
      (speed.item(at: 2)!, "speedReset"), (hosted.item(at: 1)!, "fileLoop"),
      (hosted.item(at: 3)!, "hideSubtitles"), (hosted.item(at: 4)!, "toggleHDR"),
      (hosted.item(at: 5)!, "fullDisplayHeight"),
    ]
    for (replacement, binding) in replacements {
      replacement.action = nil
      replacement.target = nil
      replacement.keyEquivalentModifierMask = []
      itemBindings[binding] = replacement
    }
    item("speedDown").tag = 1
    item("speedReset").tag = 5
    item("toggleHDR").action = NSSelectorFromString("menuToggleHDR:")
    item("toggleHDR").isHidden = true
    item("fullDisplayHeight").action = NSSelectorFromString("menuToggleFullDisplayHeight:")
    item("fullDisplayHeight").isHidden = true
    menuBindings["speedMenu"] = speed
    menuBindings["videoMenu"] = hosted
    holder.submenu = hosted
  }

  private func installWindowMenu(target: AnyObject) {
    let original = menu("windowsMenu")
    let holder = mainMenu.items.first { $0.submenu === original }!
    let hosted = NSHostingMenu(rootView: WindowMenuContent(target: target))
    hosted.title = "Window"
    hosted.autoenablesItems = true
    for (index, previous) in original.items.enumerated() {
      let replacement = hosted.item(at: index)!
      replacement.action = previous.action
      replacement.target = previous.target
      replacement.tag = previous.tag
      replacement.isHidden = previous.isHidden
      replacement.allowsKeyEquivalentWhenHidden = previous.allowsKeyEquivalentWhenHidden
      replacement.keyEquivalent = previous.keyEquivalent
      replacement.keyEquivalentModifierMask = previous.keyEquivalentModifierMask
    }
    itemBindings["alwaysOnTop"] = hosted.item(at: 0)!
    menuBindings["windowsMenu"] = hosted
    holder.submenu = hosted
  }

  private func installChapterMenu() {
    let chapterItem = item("chapter")
    let old = chapterItem.submenu!
    chapterItem.submenu = nil
    let hosted = NSHostingMenu(rootView: PlaybackListMenuContent(model: chapterModel, action: NSSelectorFromString("menuChapterSwitch:")).monospacedDigit())
    hosted.title = old.title
    chapterItem.submenu = hosted
    menuBindings["chapterMenu"] = hosted
  }

  func menu(_ binding: String) -> NSMenu { menuBindings[binding]! }
  func item(_ binding: String) -> NSMenuItem { itemBindings[binding]! }

  func install(in application: NSApplication) {
    application.mainMenu = mainMenu
    application.servicesMenu = menu("servicesMenu")
    application.windowsMenu = menu("windowsMenu")
    application.helpMenu = menu("helpMenu")
  }

  func configureRecentDocuments(target: AnyObject, openAction: Selector,
                                urls: @escaping () -> [URL], clear: @escaping () -> Void) {
    let controller = RecentDocumentsMenuController(target: target, openAction: openAction, urls: urls, clear: clear)
    recentDocuments = controller
    let recentMenu = menu("recentDocumentsMenu")
    recentMenu.autoenablesItems = false
    recentMenu.delegate = controller
    // AppKit asks the delegate to populate this menu when it opens. Resolving
    // recent-document bookmarks here can block startup on unavailable shares.
  }

  private func build(_ definition: Definition) -> NSMenu {
    let menu = NSMenu(title: definition.title)
    if let binding = definition.binding { menuBindings[binding] = menu }
    for definition in definition.items {
      let item = definition.separator ? NSMenuItem.separator() : NSMenuItem(
        title: definition.title, action: definition.action.map(NSSelectorFromString), keyEquivalent: definition.key)
      item.keyEquivalentModifierMask = definition.modifiers
      item.target = targets[definition.target]
      item.tag = definition.tag
      item.isHidden = definition.hidden
      item.isEnabled = definition.enabled
      item.isAlternate = definition.alternate
      if let binding = definition.binding { itemBindings[binding] = item }
      if let submenu = definition.submenu { item.submenu = build(submenu) }
      menu.addItem(item)
    }
    return menu
  }

  private static let mainDefinition: Definition =
    .menu("Main Menu", binding: "mainMenu", items: [
      .item("yina", modifiers: [], submenu: .menu("yina", binding: "applicationMenu", items: [])),
      .item("File", modifiers: [], submenu:
        .menu("File", binding: "fileMenu", items: [
          .item("Open in New Window…", binding: "openAlternative", key: "o", modifiers: [.option, .command], action: "openFile:", target: .applicationDelegate, tag: 1, alternate: true),
          .item("Open URL in New Window…", binding: "openURLAlternative", key: "O", modifiers: [.shift, .option, .command], action: "openURL:", target: .applicationDelegate, tag: 1, alternate: true),
          .item("Open Recent", modifiers: [], tag: 901, submenu:
            .menu("Open Recent", binding: "recentDocumentsMenu", items: [
              .item("Clear Menu", modifiers: [], action: "clearRecentDocuments:"),
            ])),
          .separator(binding: "newWindowSeparator", hidden: true),
          .item("New Window", binding: "newWindow", key: "n", action: "menuNewWindow:", target: .applicationDelegate, hidden: true),
          .separator(),
          .item("Playback History", key: "H", modifiers: [.shift, .command], action: "showHistoryWindow:", target: .applicationDelegate),
          .separator(),
          .item("Show Current File in Finder", binding: "showCurrentFileInFinder", modifiers: []),
          .item("Delete Current File", binding: "deleteCurrentFile", modifiers: []),
          .item("Save Current Playlist...", binding: "savePlaylist", modifiers: []),
          .separator(),
          .item("Other Actions From Key Bindings", modifiers: [], hidden: true, submenu:
            .menu("Other Actions From Key Bindings", binding: "otherKeyBindingsMenu", items: [
            ])),
        ])),
      .item("Edit", modifiers: [], hidden: true, submenu:
        .menu("Edit", binding: nil, items: [
          .item("Undo", key: "z", action: "undo:"),
          .item("Redo", key: "Z", action: "redo:"),
          .separator(),
          .item("Cut", key: "x", action: "cut:", tag: 601),
          .item("Copy", key: "c", action: "copy:", tag: 602),
          .item("Paste", key: "v", action: "paste:", tag: 603),
          .item("Delete", modifiers: [], action: "delete:", tag: 604),
          .item("Select All", key: "a", action: "selectAll:"),
          .separator(),
          .item("Transformations", modifiers: [], submenu:
            .menu("Transformations", binding: nil, items: [
              .item("Make Upper Case", modifiers: [], action: "uppercaseWord:"),
              .item("Make Lower Case", modifiers: [], action: "lowercaseWord:"),
              .item("Capitalize", modifiers: [], action: "capitalizeWord:"),
            ])),
          .item("Speech", modifiers: [], submenu:
            .menu("Speech", binding: nil, items: [
              .item("Start Speaking", modifiers: [], action: "startSpeaking:"),
              .item("Stop Speaking", modifiers: [], action: "stopSpeaking:"),
            ])),
        ])),
      .item("Playback", modifiers: [], submenu:
        .menu("Playback", binding: "playbackMenu", items: [
          .item("Pause", binding: "pause", modifiers: []),
          .item("Stop and Clear Playlists", binding: "stop", modifiers: []),
          .separator(),
          .item("Step Forward 5s", binding: "forward", modifiers: []),
          .item("Next Frame", binding: "nextFrame", modifiers: [], alternate: true),
          .item("Step Backward 5s", binding: "backward", modifiers: [], tag: 1),
          .item("Previous Frame", binding: "previousFrame", modifiers: [], tag: 1, alternate: true),
          .item("Jump to Beginning", binding: "jumpToBegin", modifiers: []),
          .separator(),
          .item("Speed:", binding: "speedIndicator", modifiers: [], enabled: false),
          .item("Speed Up to 1.1x", binding: "speedUpSlightly", modifiers: [], tag: 2, alternate: true),
          .item("Speed Down to 0.9x", binding: "speedDownSlightly", modifiers: [], tag: 3, alternate: true),
          .separator(),
          .item("Go to Screenshot Folder", binding: "gotoScreenshotFolder", modifiers: []),
          .item("Advanced Screenshot...", binding: "advancedScreenshot", modifiers: [], hidden: true),
          .separator(),
          .item("A-B Loop", binding: "abLoop", modifiers: []),
          .separator(),
          .item("Playlist Loop", binding: "playlistLoop", modifiers: []),
          .item("Playlist", binding: "playlist", modifiers: [], submenu:
            .menu("Playlist", binding: "playlistMenu", items: [
            ])),
          .item("Shared Show", binding: "sharedShow", modifiers: [], submenu:
            .menu("Shared Show", binding: "sharedShowMenu", items: [
            ])),
          .separator(),
          .item("Next Media", binding: "nextMedia", modifiers: []),
          .item("Previous Media", binding: "previousMedia", modifiers: []),
          .separator(),
          .item("Chapters", binding: "chapter", modifiers: [], submenu:
            .menu("Chapters", binding: "chapterMenu", items: [
            ])),
          .separator(),
          .item("Next Chapter", binding: "nextChapter", modifiers: []),
          .item("Previous Chapter", binding: "previousChapter", modifiers: []),
        ])),
      .item("Video", modifiers: [], submenu:
        .menu("Video", binding: "videoMenu", items: [
          .item("Show Video Panel", binding: "quickSettingsVideo", modifiers: []),
          .item("Show Extensions", binding: "showExtensions", modifiers: []),
          .separator(),
          .item("Cycle Video Tracks", binding: "cycleVideoTracks", modifiers: []),
          .item("Video Track", binding: "videoTrack", modifiers: [], submenu:
            .menu("Video Track", binding: "videoTrackMenu", items: [
            ])),
          .separator(),
          .item("Half Size", binding: "halfSize", modifiers: []),
          .item("Normal Size", binding: "normalSize", modifiers: []),
          .item("Normal Size (Retina)", binding: "normalSizeRetina", key: "1", modifiers: [.option, .command], hidden: true, alternate: true),
          .item("Double Size", binding: "doubleSize", modifiers: []),
          .item("Fit to Screen", binding: "fitToScreen", modifiers: []),
          .separator(),
          .item("Bigger Size", binding: "biggerSize", modifiers: [], tag: 11),
          .item("Smaller Size", binding: "smallerSize", modifiers: [], tag: 10),
          .separator(),
          .item("Enter Picture in Picture", binding: "pictureInPicture", modifiers: []),
          .item("Enter Full Screen", binding: "fullScreen", modifiers: []),
          .item("Lock Window Aspect Ratio", binding: "lockAspectRatio", modifiers: []),
          .item("Live Text", binding: "liveText", modifiers: []),
          .separator(),
          .separator(),
          .item("Aspect Ratio", modifiers: [], submenu:
            .menu("", binding: "aspectMenu", items: [
            ])),
          .item("Crop", modifiers: [], submenu:
            .menu("Crop", binding: "cropMenu", items: [
            ])),
          .item("Rotation", modifiers: [], submenu:
            .menu("Rotation", binding: "rotationMenu", items: [
            ])),
          .item("Flip", modifiers: [], submenu:
            .menu("Flip", binding: "flipMenu", items: [
              .item("Horizontal (Mirror)", binding: "mirror", modifiers: []),
              .item("Vertical (Flip)", binding: "flip", modifiers: []),
            ])),
          .item("Deinterlace", binding: "deinterlace", modifiers: []),
          .item("Delogo", binding: "delogo", modifiers: []),
          .separator(),
          .item("Saved Video Filters", modifiers: [], submenu:
            .menu("Saved Video Filters", binding: "savedVideoFiltersMenu", items: [
            ])),
        ])),
      .item("Audio", modifiers: [], submenu:
        .menu("Audio", binding: "audioMenu", items: [
          .item("Show Audio Panel", binding: "quickSettingsAudio", modifiers: []),
          .separator(),
          .item("Cycle Audio Tracks", binding: "cycleAudioTracks", modifiers: [], tag: 1),
          .item("Audio Track", modifiers: [], submenu:
            .menu("Audio Track", binding: "audioTrackMenu", items: [
            ])),
          .item("Load External Audio…", binding: "loadExternalAudio", modifiers: []),
          .separator(),
          .item("Volume:", binding: "volumeIndicator", modifiers: [], enabled: false),
          .item("Volume + 5%", binding: "increaseVolume", modifiers: [], tag: 10),
          .item("Volume + 1%", binding: "increaseVolumeSlightly", modifiers: [], tag: 1, alternate: true),
          .item("Volume - 5%", binding: "decreaseVolume", modifiers: [], tag: 10),
          .item("Volume - 1%", binding: "decreaseVolumeSlightly", modifiers: [], tag: 1, alternate: true),
          .item("Mute", binding: "mute", modifiers: []),
          .separator(),
          .item("Audio Delay:", binding: "audioDelayIndicator", modifiers: [], enabled: false),
          .item("Audio Delay + 0.5s", binding: "increaseAudioDelay", modifiers: []),
          .item("Audio Delay + 0.1s", binding: "increaseAudioDelaySlightly", modifiers: [], alternate: true),
          .item("Audio Delay - 0.5s", binding: "decreaseAudioDelay", modifiers: []),
          .item("Audio Delay - 0.1s", binding: "decreaseAudioDelaySlightly", modifiers: [], alternate: true),
          .item("Reset Audio Delay", binding: "resetAudioDelay", modifiers: []),
          .separator(),
          .item("Audio Device", modifiers: [], submenu:
            .menu("Audio Device", binding: "audioDeviceMenu", items: [
            ])),
          .separator(),
          .item("Saved Audio Filters", modifiers: [], submenu:
            .menu("Saved Audio Filters", binding: "savedAudioFiltersMenu", items: [
            ])),
        ])),
      .item("Subtitles", modifiers: [], submenu:
        .menu("Subtitles", binding: "subMenu", items: [
          .item("Show Subtitles Panel", binding: "quickSettingsSub", modifiers: []),
          .separator(),
          .item("Cycle Subtitles", binding: "cycleSubtitles", modifiers: [], tag: 2),
          .item("Subtitle", modifiers: [], submenu:
            .menu("Subtitle", binding: "subTrackMenu", items: [
            ])),
          .item("Secondary Subtitle", modifiers: [], submenu:
            .menu("Secondary Subtitle", binding: "secondSubTrackMenu", items: [
            ])),
          .item("Hide Secondary Subtitles", binding: "hideSecondSubtitles", modifiers: []),
          .item("Load External Subtitle…", binding: "loadExternalSub", modifiers: []),
          .separator(),
          .item("Find Online Subtitles…", binding: "findOnlineSub", modifiers: []),
          .item("Find Online Subtitles from", modifiers: [], submenu:
            .menu("Find Online Subtitles from", binding: "onlineSubSourceMenu", items: [
            ])),
          .item("Save Downloaded Subtitle…", binding: "saveDownloadedSub", modifiers: []),
          .separator(),
          .item("Encoding", modifiers: [], submenu:
            .menu("Encoding", binding: "encodingMenu", items: [
            ])),
          .separator(),
          .item("Scale Up", binding: "increaseTextSize", modifiers: [], action: "toggleToolbarShown:", tag: 5),
          .item("Scale Down", binding: "decreaseTextSize", modifiers: [], tag: -5),
          .item("Reset Subtitle Scale", binding: "resetTextSize", modifiers: []),
          .separator(),
          .item("Subtitle Delay: ", binding: "subDelayIndicator", modifiers: [], enabled: false),
          .item("Subtitle Delay + 0.5s", binding: "increaseSubDelay", modifiers: []),
          .item("Subtitle Delay + 0.1s", binding: "increaseSubDelaySlightly", modifiers: [], alternate: true),
          .item("Subtitle Delay - 0.5s", binding: "decreaseSubDelay", modifiers: [], action: "toggleToolbarShown:"),
          .item("Subtitle Delay - 0.1s", binding: "decreaseSubDelaySlightly", modifiers: [], action: "toggleToolbarShown:", alternate: true),
          .item("Reset Subtitle Delay", binding: "resetSubDelay", modifiers: []),
          .separator(),
          .item("Font...", binding: "subFont", modifiers: []),
        ])),
      .item("Plugin", binding: "pluginMenuItem", modifiers: [], submenu:
        .menu("Plugin", binding: "pluginMenu", items: [
        ])),
      .item("Window", modifiers: [], submenu:
        .menu("Window", binding: "windowsMenu", items: [
          .item("Minimize", key: "m", action: "performMiniaturize:"),
          .item("Zoom", modifiers: [], action: "performZoom:"),
          .separator(),
          .item("Log Viewer", key: "l", modifiers: [.control, .command], action: "showLogWindow:", target: .applicationDelegate, hidden: true),
          .separator(),
          .item("Bring All to Front", modifiers: [], action: "arrangeInFront:"),
        ])),
      .item("Help", modifiers: [], submenu:
        .menu("Help", binding: "helpMenu", items: [])),
    ])
}

/// App commands are SwiftUI content; AppKit owns the attached Services submenu.
private struct AppMenuContent: View {
  weak var target: AnyObject?
  weak var updater: AnyObject?

  var body: some View {
    Button("About yina") { send("showAboutWindow:", to: target) }
    Button("Check for Updates...") { send("checkForUpdates:", to: updater) }
    Divider()
    Button("Preferences…") { send("showPreferences:", to: target) }.keyboardShortcut(",", modifiers: .command)
    Button("Export Current Settings as Defaults…") { send("exportManagedDefaults:", to: target) }
    Divider()
    Menu("Services") { Button("") {} }
    Divider()
    Button("Hide yina") { send("hide:") }.keyboardShortcut("h", modifiers: .command)
    Button("Hide Others") { send("hideOtherApplications:") }.keyboardShortcut("h", modifiers: [.command, .option])
    Button("Show All") { send("unhideAllApplications:") }
    Divider()
    Button("Quit yina") { send("terminate:") }.keyboardShortcut("q", modifiers: .command)
  }

  private func send(_ action: String, to target: AnyObject? = nil) {
    NSApp.sendAction(NSSelectorFromString(action), to: target, from: NSMenuItem())
  }
}

/// AppKit supplies the attached dynamic submenus and responder-chain player actions.
private struct FileMenuContent: View {
  weak var target: AnyObject?

  var body: some View {
    Button("Open File…") { send("openFile:") }.keyboardShortcut("o", modifiers: .command)
    Button("Open URL…") { send("openURL:") }.keyboardShortcut("O", modifiers: [.shift, .command])
    Menu("Open Recent") { Button("") {} }
    Divider()
    Button("Jump to…") { sendToResponder("menuJumpTo:") }.keyboardShortcut("j", modifiers: .command)
    Button("Screenshot") { sendToResponder("menuSnapshot:") }.keyboardShortcut("S", modifiers: [.shift, .command])
    Menu("Playlist") { Button("") {} }
    Menu("Shared Show") { Button("") {} }
    Menu("Plugins") { Button("") {} }
    Divider()
    Button("Close") { sendToResponder("performClose:") }.keyboardShortcut("w", modifiers: .command)
    Menu("Other Actions From Key Bindings") { Button("") {} }
  }

  private func send(_ action: String) {
    NSApp.sendAction(NSSelectorFromString(action), to: target, from: NSMenuItem())
  }

  private func sendToResponder(_ action: String) {
    NSApp.sendAction(NSSelectorFromString(action), to: nil, from: NSMenuItem())
  }
}

/// Mutable player actions use these SwiftUI menu items as their responder-chain senders.
private struct PlayerViewMenuContent: View {
  var body: some View {
    Menu("Speed") {
      Button("Speed Up") { send("menuChangeSpeed:") }
      Button("Speed Down") { send("menuChangeSpeed:", tag: 1) }
      Button("Normal Speed") { send("menuChangeSpeed:", tag: 5) }
    }
    Button("Loop") { send("menuFileLoop:") }
    Divider()
    Button("Show Subtitles") { send("menuToggleSubVisibility:") }
    Button("HDR") { send("menuToggleHDR:") }
    Button("Use Full Display Height") { send("menuToggleFullDisplayHeight:") }
  }

  private func send(_ action: String, tag: Int = 0) {
    let sender = NSMenuItem()
    sender.tag = tag
    NSApp.sendAction(NSSelectorFromString(action), to: nil, from: sender)
  }
}

/// AppKit adds the live window list and validates these responder-chain actions.
private struct WindowMenuContent: View {
  weak var target: AnyObject?

  var body: some View {
    Button("Float on Top") { send("menuAlwaysOnTop:") }
    Divider()
    Button("Key Bindings…") { send("showKeyBindings:", to: target) }
    Button("Minimize") { send("performMiniaturize:") }.keyboardShortcut("m", modifiers: .command)
    Button("Zoom") { send("performZoom:") }
    Divider()
    Button("Log Viewer") { send("showLogWindow:", to: target) }.keyboardShortcut("l", modifiers: [.control, .command])
    Divider()
    Button("Bring All to Front") { send("arrangeInFront:") }
  }

  private func send(_ action: String, to target: AnyObject? = nil) {
    NSApp.sendAction(NSSelectorFromString(action), to: target, from: NSMenuItem())
  }
}

struct PlaybackMenuEntry: Identifiable, Equatable {
  let id: Int
  let title: String
  let current: Bool
}

final class PlaybackMenuList: ObservableObject {
  @Published private(set) var entries: [PlaybackMenuEntry] = []

  func update(_ newEntries: [PlaybackMenuEntry]) {
    if entries != newEntries { entries = newEntries }
  }
}

private struct PlaybackListMenuContent: View {
  @ObservedObject var model: PlaybackMenuList
  let action: Selector

  var body: some View {
    ForEach(model.entries) { entry in
      Toggle(entry.title, isOn: Binding(get: { entry.current }, set: { _ in
        let sender = NSMenuItem()
        sender.tag = entry.id
        NSApp.sendAction(action, to: nil, from: sender)
      }))
    }
  }
}

/// Help keeps the system Help menu boundary while declaring its commands in SwiftUI.
private struct HelpMenuContent: View {
  weak var target: AnyObject?

  var body: some View {
    Button("Dump Debug Info") { send("dumpDebugInfo:") }
    Button("GitHub") { send("githubAction:") }
  }

  private func send(_ action: String) {
    NSApp.sendAction(NSSelectorFromString(action), to: target, from: NSMenuItem())
  }
}

/// The Dock is owned by AppKit, while its app-provided actions are SwiftUI menu content.
private struct DockMenuContent: View {
  weak var target: AnyObject?

  var body: some View {
    Button("Open...") { send("openFile:") }
    Button("Open URL…") { send("openURL:") }
  }

  private func send(_ action: String) {
    NSApp.sendAction(NSSelectorFromString(action), to: target, from: NSMenuItem())
  }
}

/// Uses public document-controller APIs; the native recent-list storage remains authoritative.
final class RecentDocumentsMenuController: NSObject, NSMenuDelegate {
  private weak var target: AnyObject?
  private let openAction: Selector
  private let urls: () -> [URL]
  private let clear: () -> Void
  private var cachedURLs: [URL] = []
  private var generation = 0
  private var refreshing = false
  private let refreshQueue = DispatchQueue(label: "yina.recent-menu", qos: .utility)

  init(target: AnyObject, openAction: Selector, urls: @escaping () -> [URL], clear: @escaping () -> Void) {
    self.target = target
    self.openAction = openAction
    self.urls = urls
    self.clear = clear
  }

  func menuWillOpen(_ menu: NSMenu) {
    guard !refreshing else { return }
    refreshing = true
    let requestGeneration = generation
    let provider = urls
    refreshQueue.async { [weak self, weak menu] in
      let documents = provider()
      DispatchQueue.main.async {
        guard let self else { return }
        self.refreshing = false
        guard self.generation == requestGeneration else { return }
        self.cachedURLs = documents
        if let menu { self.menuNeedsUpdate(menu) }
      }
    }
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    // AppKit calls this during keyboard-equivalent traversal, even with the menu closed.
    // Never resolve the system recent-document bookmarks here.
    menu.removeAllItems()
    let documents = cachedURLs
    for url in documents {
      let item = NSMenuItem(title: url.isFileURL ? url.lastPathComponent : url.absoluteString,
                            action: openAction, keyEquivalent: "")
      item.target = target
      item.representedObject = url
      item.toolTip = url.isFileURL ? url.path : url.absoluteString
      menu.addItem(item)
    }
    if !documents.isEmpty { menu.addItem(.separator()) }
    let clearItem = NSMenuItem(title: "Clear Menu", action: #selector(clearDocuments(_:)), keyEquivalent: "")
    clearItem.target = self
    clearItem.isEnabled = !documents.isEmpty
    menu.addItem(clearItem)
  }

  @objc private func clearDocuments(_ sender: NSMenuItem) {
    generation += 1
    cachedURLs = []
    clear()
    if let menu = sender.menu { menuNeedsUpdate(menu) }
  }
}
