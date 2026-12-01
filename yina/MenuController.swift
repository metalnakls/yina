//
//  MenuController.swift
//  yina
//
//  Created by lhc on 31/8/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa

fileprivate func sameKeyAction(_ lhs: [String], _ rhs: [String], _ normalizeLastNum: Bool, _ numRange: ClosedRange<Double>?) -> (Bool, Double?, Any?) {
  var lhs = lhs
  var extraData: Any? = nil
  if lhs.first == "seek", rhs.first == "seek", lhs.count > 2, let last = lhs.last {
    // This is a seek command that includes flags. Adjust the command before checking for a match.
    if lhs.count == 4 {
      // The original mpv seek command required that the keyframes and exact flags be passed as a
      // 3rd parameter. This is considered deprecated but still supported by mpv. Convert this to
      // the current command format by combining the flags using a "+" separator.
      lhs[2] = "\(lhs[2])+\(lhs[3])"
      lhs = [String](lhs.dropLast())
    }
    var splitArray = last.split(whereSeparator: { $0 == "+" })
    if let index = splitArray.firstIndex(of: "relative") {
      // The mpv seek command seeks relative to current position by default. Because of that the
      // seek command used by menu items does not specify this flag. Ignore it when checking for a
      // match.
      splitArray.remove(at: index)
    }
    if let index = splitArray.firstIndex(of: "exact") {
      // Alter the behavior of the menu item by passing this flag on the side as extra data.
      splitArray.remove(at: index)
      extraData = Preference.SeekOption.exact
    }
    // NOTE at this time PlayerCore does not support specifying the keyframes flag, so it can't
    // be specified on the side as extra data as is done for exact. Although the mpv seek command
    // normally defaults to seeking by keyframes, that default can be changed by the hr-seek option.
    // When hr-seek has been set to enable exact seeks by default the keyframes flag will override
    // that default.
    if splitArray.isEmpty {
      // All flags were recognized as ones we do not need to consider when checking for a match.
      lhs = [String](lhs.dropLast())
    }
  }
  guard lhs.count > 0 && lhs.count == rhs.count else {
    return (false, nil, nil)
  }
  if normalizeLastNum {
    for i in 0..<lhs.count-1 {
      if lhs[i] != rhs[i] {
        return (false, nil, nil)
      }
    }
    guard let ld = Double(lhs.last!), let rd = Double(rhs.last!) else {
      return (false, nil, nil)
    }
    if let range = numRange {
      return (range.contains(ld), ld, extraData)
    } else {
      return (ld == rd, ld, extraData)
    }
  } else {
    for i in 0..<lhs.count {
      if lhs[i] != rhs[i] {
        return (false, nil, nil)
      }
    }
  }
  return (true, nil, nil)
}

class MenuController: NSObject, NSMenuDelegate {

  /** For convenient bindings. see `bind(...)` below. [menu: check state block] */
  private var menuBindingList: [NSMenu: (NSMenuItem) -> Bool] = [:]

  // File
  var fileMenu: NSMenu!
  var open: NSMenuItem!
  var openAlternative: NSMenuItem!
  var openURL: NSMenuItem!
  var openURLAlternative: NSMenuItem!
  var savePlaylist: NSMenuItem!
  var showCurrentFileInFinder: NSMenuItem!
  var deleteCurrentFile: NSMenuItem!
  var newWindow: NSMenuItem!
  var newWindowSeparator: NSMenuItem!
  var otherKeyBindingsMenu: NSMenu!
  private var speedMenu: NSMenu!
  private var windowsMenu: NSMenu!
  // Playback
  var playbackMenu: NSMenu!
  var pause: NSMenuItem!
  var stop: NSMenuItem!
  var forward: NSMenuItem!
  var nextFrame: NSMenuItem!
  var backward: NSMenuItem!
  var previousFrame: NSMenuItem!
  var jumpToBegin: NSMenuItem!
  var jumpTo: NSMenuItem!
  var speedIndicator: NSMenuItem!
  var speedUp: NSMenuItem!
  var speedUpSlightly: NSMenuItem!
  var speedDown: NSMenuItem!
  var speedDownSlightly: NSMenuItem!
  var speedReset: NSMenuItem!
  var screenshot: NSMenuItem!
  var gotoScreenshotFolder: NSMenuItem!
  var advancedScreenshot: NSMenuItem!
  var abLoop: NSMenuItem!
  var fileLoop: NSMenuItem!
  var playlistPanel: NSMenuItem!
  var playlist: NSMenuItem!
  var playlistLoop: NSMenuItem!
  var playlistMenu: NSMenu!
  var nextMedia: NSMenuItem!
  var previousMedia: NSMenuItem!
  var chapterPanel: NSMenuItem!
  var nextChapter: NSMenuItem!
  var previousChapter: NSMenuItem!
  var chapter: NSMenuItem!
  var chapterMenu: NSMenu!
  // Video
  var videoMenu: NSMenu!
  private var toggleHDR: NSMenuItem!
  var quickSettingsVideo: NSMenuItem!
  var showExtensions: NSMenuItem!
  var cycleVideoTracks: NSMenuItem!
  var videoTrack: NSMenuItem!
  var videoTrackMenu: NSMenu!
  var halfSize: NSMenuItem!
  var normalSize: NSMenuItem!
  var normalSizeRetina: NSMenuItem!
  var doubleSize: NSMenuItem!
  var biggerSize: NSMenuItem!
  var smallerSize: NSMenuItem!
  var fitToScreen: NSMenuItem!
  var fullScreen: NSMenuItem!
  var pictureInPicture: NSMenuItem!
  var alwaysOnTop: NSMenuItem!
  var lockAspectRatio: NSMenuItem!
  var liveText: NSMenuItem!
  var aspectMenu: NSMenu!
  var cropMenu: NSMenu!
  var rotationMenu: NSMenu!
  var flipMenu: NSMenu!
  var mirror: NSMenuItem!
  var flip: NSMenuItem!
  var deinterlace: NSMenuItem!
  var delogo: NSMenuItem!
  var videoFilters: NSMenuItem!
  var savedVideoFiltersMenu: NSMenu!
  //Audio
  var audioMenu: NSMenu!
  var quickSettingsAudio: NSMenuItem!
  var cycleAudioTracks: NSMenuItem!
  var audioTrackMenu: NSMenu!
  var loadExternalAudio: NSMenuItem!
  var volumeIndicator: NSMenuItem!
  var increaseVolume: NSMenuItem!
  var increaseVolumeSlightly: NSMenuItem!
  var decreaseVolume: NSMenuItem!
  var decreaseVolumeSlightly: NSMenuItem!
  var mute: NSMenuItem!
  var audioDelayIndicator: NSMenuItem!
  var increaseAudioDelay: NSMenuItem!
  var increaseAudioDelaySlightly: NSMenuItem!
  var decreaseAudioDelay: NSMenuItem!
  var decreaseAudioDelaySlightly: NSMenuItem!
  var resetAudioDelay: NSMenuItem!
  var audioFilters: NSMenuItem!
  var audioDeviceMenu: NSMenu!
  var savedAudioFiltersMenu: NSMenu!
  // Subtitle
  var subMenu: NSMenu!
  var quickSettingsSub: NSMenuItem!
  var hideSubtitles: NSMenuItem!
  var hideSecondSubtitles: NSMenuItem!
  var cycleSubtitles: NSMenuItem!
  var subTrackMenu: NSMenu!
  var secondSubTrackMenu: NSMenu!
  var loadExternalSub: NSMenuItem!
  var increaseTextSize: NSMenuItem!
  var decreaseTextSize: NSMenuItem!
  var resetTextSize: NSMenuItem!
  var subDelayIndicator: NSMenuItem!
  var increaseSubDelay: NSMenuItem!
  var increaseSubDelaySlightly: NSMenuItem!
  var decreaseSubDelay: NSMenuItem!
  var decreaseSubDelaySlightly: NSMenuItem!
  var resetSubDelay: NSMenuItem!
  var encodingMenu: NSMenu!
  var subFont: NSMenuItem!
  var findOnlineSub: NSMenuItem!
  var onlineSubSourceMenu: NSMenu!
  var saveDownloadedSub: NSMenuItem!
  // Plugin
  var pluginMenu: NSMenu!
  var pluginMenuItem: NSMenuItem!
  // Window
  var miniPlayer: NSMenuItem!
  var debugDump: NSMenuItem!

  /// If `true` then all menu items are disabled.
  private var isDisabled = false

  func connectMenus(_ menus: ApplicationMenus) {
    speedMenu = menus.menu("speedMenu")
    windowsMenu = menus.menu("windowsMenu")
    abLoop = menus.item("abLoop")
    advancedScreenshot = menus.item("advancedScreenshot")
    alwaysOnTop = menus.item("alwaysOnTop")
    aspectMenu = menus.menu("aspectMenu")
    audioDelayIndicator = menus.item("audioDelayIndicator")
    audioDeviceMenu = menus.menu("audioDeviceMenu")
    audioFilters = menus.item("audioFilters")
    audioMenu = menus.menu("audioMenu")
    audioTrackMenu = menus.menu("audioTrackMenu")
    backward = menus.item("backward")
    biggerSize = menus.item("biggerSize")
    chapter = menus.item("chapter")
    chapterMenu = menus.menu("chapterMenu")
    chapterPanel = menus.item("chapterPanel")
    cropMenu = menus.menu("cropMenu")
    cycleAudioTracks = menus.item("cycleAudioTracks")
    cycleSubtitles = menus.item("cycleSubtitles")
    cycleVideoTracks = menus.item("cycleVideoTracks")
    debugDump = menus.item("debugDump")
    decreaseAudioDelay = menus.item("decreaseAudioDelay")
    decreaseAudioDelaySlightly = menus.item("decreaseAudioDelaySlightly")
    decreaseSubDelay = menus.item("decreaseSubDelay")
    decreaseSubDelaySlightly = menus.item("decreaseSubDelaySlightly")
    decreaseTextSize = menus.item("decreaseTextSize")
    decreaseVolume = menus.item("decreaseVolume")
    decreaseVolumeSlightly = menus.item("decreaseVolumeSlightly")
    deinterlace = menus.item("deinterlace")
    deleteCurrentFile = menus.item("deleteCurrentFile")
    delogo = menus.item("delogo")
    doubleSize = menus.item("doubleSize")
    encodingMenu = menus.menu("encodingMenu")
    fileLoop = menus.item("fileLoop")
    fileMenu = menus.menu("fileMenu")
    findOnlineSub = menus.item("findOnlineSub")
    fitToScreen = menus.item("fitToScreen")
    flip = menus.item("flip")
    flipMenu = menus.menu("flipMenu")
    forward = menus.item("forward")
    fullScreen = menus.item("fullScreen")
    gotoScreenshotFolder = menus.item("gotoScreenshotFolder")
    halfSize = menus.item("halfSize")
    hideSecondSubtitles = menus.item("hideSecondSubtitles")
    hideSubtitles = menus.item("hideSubtitles")
    increaseAudioDelay = menus.item("increaseAudioDelay")
    increaseAudioDelaySlightly = menus.item("increaseAudioDelaySlightly")
    increaseSubDelay = menus.item("increaseSubDelay")
    increaseSubDelaySlightly = menus.item("increaseSubDelaySlightly")
    increaseTextSize = menus.item("increaseTextSize")
    increaseVolume = menus.item("increaseVolume")
    increaseVolumeSlightly = menus.item("increaseVolumeSlightly")
    jumpTo = menus.item("jumpTo")
    jumpToBegin = menus.item("jumpToBegin")
    liveText = menus.item("liveText")
    loadExternalAudio = menus.item("loadExternalAudio")
    loadExternalSub = menus.item("loadExternalSub")
    lockAspectRatio = menus.item("lockAspectRatio")
    miniPlayer = menus.item("miniPlayer")
    mirror = menus.item("mirror")
    mute = menus.item("mute")
    newWindow = menus.item("newWindow")
    newWindowSeparator = menus.item("newWindowSeparator")
    nextChapter = menus.item("nextChapter")
    nextFrame = menus.item("nextFrame")
    nextMedia = menus.item("nextMedia")
    normalSize = menus.item("normalSize")
    normalSizeRetina = menus.item("normalSizeRetina")
    onlineSubSourceMenu = menus.menu("onlineSubSourceMenu")
    open = menus.item("open")
    openAlternative = menus.item("openAlternative")
    openURL = menus.item("openURL")
    openURLAlternative = menus.item("openURLAlternative")
    otherKeyBindingsMenu = menus.menu("otherKeyBindingsMenu")
    pause = menus.item("pause")
    pictureInPicture = menus.item("pictureInPicture")
    playbackMenu = menus.menu("playbackMenu")
    playlist = menus.item("playlist")
    playlistLoop = menus.item("playlistLoop")
    playlistMenu = menus.menu("playlistMenu")
    playlistPanel = menus.item("playlistPanel")
    pluginMenu = menus.menu("pluginMenu")
    pluginMenuItem = menus.item("pluginMenuItem")
    previousChapter = menus.item("previousChapter")
    previousFrame = menus.item("previousFrame")
    previousMedia = menus.item("previousMedia")
    quickSettingsAudio = menus.item("quickSettingsAudio")
    quickSettingsSub = menus.item("quickSettingsSub")
    toggleHDR = menus.item("toggleHDR")
    quickSettingsVideo = menus.item("quickSettingsVideo")
    showExtensions = menus.item("showExtensions")
    resetAudioDelay = menus.item("resetAudioDelay")
    resetSubDelay = menus.item("resetSubDelay")
    resetTextSize = menus.item("resetTextSize")
    rotationMenu = menus.menu("rotationMenu")
    saveDownloadedSub = menus.item("saveDownloadedSub")
    savePlaylist = menus.item("savePlaylist")
    savedAudioFiltersMenu = menus.menu("savedAudioFiltersMenu")
    savedVideoFiltersMenu = menus.menu("savedVideoFiltersMenu")
    screenshot = menus.item("screenshot")
    secondSubTrackMenu = menus.menu("secondSubTrackMenu")
    showCurrentFileInFinder = menus.item("showCurrentFileInFinder")
    smallerSize = menus.item("smallerSize")
    speedDown = menus.item("speedDown")
    speedDownSlightly = menus.item("speedDownSlightly")
    speedIndicator = menus.item("speedIndicator")
    speedReset = menus.item("speedReset")
    speedUp = menus.item("speedUp")
    speedUpSlightly = menus.item("speedUpSlightly")
    stop = menus.item("stop")
    subDelayIndicator = menus.item("subDelayIndicator")
    subFont = menus.item("subFont")
    subMenu = menus.menu("subMenu")
    subTrackMenu = menus.menu("subTrackMenu")
    videoFilters = menus.item("videoFilters")
    videoMenu = menus.menu("videoMenu")
    videoTrack = menus.item("videoTrack")
    videoTrackMenu = menus.menu("videoTrackMenu")
    volumeIndicator = menus.item("volumeIndicator")
  }

  // MARK: - Construct Menus

  func bindMenuItems() {

    [cycleSubtitles, cycleAudioTracks, cycleVideoTracks].forEach { item in
      item?.action = #selector(MainMenuActionHandler.menuCycleTrack(_:))
    }

    // File menu

    fileMenu.delegate = self

    savePlaylist.action = #selector(MainMenuActionHandler.menuSavePlaylist(_:))
    showCurrentFileInFinder.action = #selector(MainMenuActionHandler.menuShowCurrentFileInFinder(_:))
    deleteCurrentFile.action = #selector(MainMenuActionHandler.menuDeleteCurrentFile(_:))

    if Preference.bool(for: .enableCmdN) {
      newWindowSeparator.isHidden = false
      newWindow.isHidden = false
    }

    otherKeyBindingsMenu.delegate = self

    // Playback menu

    playbackMenu.delegate = self
    speedMenu.delegate = self
    windowsMenu.delegate = self

    pause.action = #selector(MainMenuActionHandler.menuTogglePause(_:))
    stop.action = #selector(MainMenuActionHandler.menuStop(_:))

    // -- seeking
    forward.action = #selector(MainMenuActionHandler.menuStep(_:))
    nextFrame.action = #selector(MainMenuActionHandler.menuStepFrame(_:))
    backward.action = #selector(MainMenuActionHandler.menuStep(_:))
    previousFrame.action = #selector(MainMenuActionHandler.menuStepFrame(_:))
    jumpToBegin.action = #selector(MainMenuActionHandler.menuJumpToBegin(_:))
    jumpTo.action = #selector(MainMenuActionHandler.menuJumpTo(_:))

    // -- speed
    [speedUp, speedDown, speedUpSlightly, speedDownSlightly, speedReset].forEach { item in
      item?.action = #selector(MainMenuActionHandler.menuChangeSpeed(_:))
    }

    // -- screenshot
    screenshot.action = #selector(MainMenuActionHandler.menuSnapshot(_:))
    gotoScreenshotFolder.action = #selector(AppDelegate.menuOpenScreenshotFolder(_:))
    // advancedScreenShot

    // -- list and chapter
    abLoop.action = #selector(MainMenuActionHandler.menuABLoop(_:))
    fileLoop.action = #selector(MainMenuActionHandler.menuFileLoop(_:))
    playlistMenu.delegate = self
    chapterMenu.delegate = self
    for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
                 .yinaChapterListChanged, .yinaFileLoaded, .yinaPlayerStopped, .yinaPlayerShutdown] {
      NotificationCenter.default.addObserver(self, selector: #selector(chapterContextChanged(_:)), name: name, object: nil)
    }
    refreshChapterVisibility()
    playlistLoop.action = #selector(MainMenuActionHandler.menuPlaylistLoop(_:))
    playlistPanel.action = #selector(MainWindowController.menuShowPlaylistPanel(_:))
    chapterPanel.action = #selector(MainWindowController.menuShowChaptersPanel(_:))

    nextMedia.action = #selector(MainMenuActionHandler.menuNextMedia(_:))
    previousMedia.action = #selector(MainMenuActionHandler.menuPreviousMedia(_:))

    nextChapter.action = #selector(MainMenuActionHandler.menuNextChapter(_:))
    previousChapter.action = #selector(MainMenuActionHandler.menuPreviousChapter(_:))

    // Video menu

    videoMenu.delegate = self

    quickSettingsVideo.action = #selector(MainWindowController.menuShowVideoQuickSettings(_:))
    showExtensions.target = self
    showExtensions.action = #selector(menuToggleShowExtensions(_:))
    videoTrackMenu.delegate = self

    // -- window size
    (halfSize.tag, normalSize.tag, normalSizeRetina.tag, doubleSize.tag, fitToScreen.tag, biggerSize.tag, smallerSize.tag) = (0, 1, -1, 2, 3, 11, 10)
    for item in [halfSize, normalSize, normalSizeRetina, doubleSize, fitToScreen, biggerSize, smallerSize] {
      item?.action = #selector(MainWindowController.menuChangeWindowSize(_:))
    }

    // -- screen
    fullScreen.action = #selector(MainWindowController.menuToggleFullScreen(_:))
    pictureInPicture.action = #selector(MainWindowController.menuTogglePIP(_:))
    alwaysOnTop.action = #selector(MainWindowController.menuAlwaysOnTop(_:))
    lockAspectRatio.action = #selector(MainWindowController.menuLockAspectRatio(_:))
    liveText.action = #selector(MainWindowController.menuToggleLiveText(_:))

    // -- aspect
    var aspectList = AppData.aspects
    // we need to set the represented object separately, since `Constants.String.default` may be localized.
    var aspectListObject = AppData.aspects
    aspectList.insert(Constants.String.default, at: 0)
    aspectListObject.insert("Default", at: 0)
    bind(menu: aspectMenu, withOptions: aspectList, objects: aspectListObject, objectMap: nil, action: #selector(MainMenuActionHandler.menuChangeAspect(_:))) {
      PlayerCore.active.info.unsureAspect == $0.representedObject as? String
    }

    // -- crop
    var cropList = AppData.aspects
    // same as aspectList above.
    var cropListForObject = AppData.aspects
    cropList.insert(Constants.String.none, at: 0)
    cropListForObject.insert("None", at: 0)
    // Allow custom crop size.
    cropList.append(Constants.String.custom)
    cropListForObject.append("Custom")
    bind(menu: cropMenu, withOptions: cropList, objects: cropListForObject, objectMap: nil, action: #selector(MainMenuActionHandler.menuChangeCrop(_:))) {
      return PlayerCore.active.info.unsureCrop == $0.representedObject as? String
    }
    // Separate "Custom..." from other crop sizes.
    cropMenu.insertItem(NSMenuItem.separator(), at: 1 + AppData.aspects.count)

    // -- rotation
    let rotationTitles = AppData.rotations.map { "\($0)\(Constants.String.degree)" }
    bind(menu: rotationMenu, withOptions: rotationTitles, objects: AppData.rotations, objectMap: nil, action: #selector(MainMenuActionHandler.menuChangeRotation(_:))) {
      PlayerCore.active.info.rotation == $0.representedObject as? Int
    }

    // -- flip and mirror
    flipMenu.delegate = self
    flip.action = #selector(MainMenuActionHandler.menuToggleFlip(_:))
    mirror.action = #selector(MainMenuActionHandler.menuToggleMirror(_:))

    // -- deinterlace
    deinterlace.action = #selector(MainMenuActionHandler.menuToggleDeinterlace(_:))

    // -- delogo
    delogo.action = #selector(MainWindowController.menuSetDelogo(_:))

    // -- filter
    videoFilters.action = #selector(AppDelegate.showVideoFilterWindow(_:))

    savedVideoFiltersMenu.delegate = self
    updateSavedFilters(forType: MPVProperty.vf,
                       from: Preference.array(for: .savedVideoFilters)?.compactMap(SavedFilter.init(dict:)) ?? [])

    // Audio menu

    audioMenu.delegate = self
    quickSettingsAudio.action = #selector(MainWindowController.menuShowAudioQuickSettings(_:))
    audioTrackMenu.delegate = self
    loadExternalAudio.action = #selector(MainMenuActionHandler.menuLoadExternalAudio(_:))

    // - volume
    [increaseVolume, decreaseVolume, increaseVolumeSlightly, decreaseVolumeSlightly].forEach { item in
      item?.action = #selector(MainMenuActionHandler.menuChangeVolume(_:))
    }
    mute.action = #selector(MainMenuActionHandler.menuToggleMute(_:))

    // - audio delay
    [increaseAudioDelay, decreaseAudioDelay, increaseAudioDelaySlightly, decreaseAudioDelaySlightly].forEach { item in
      item?.action = #selector(MainMenuActionHandler.menuChangeAudioDelay(_:))
    }
    resetAudioDelay.action = #selector(MainMenuActionHandler.menuResetAudioDelay(_:))

    // - audio device
    audioDeviceMenu.delegate = self

    // - filters
    audioFilters.action = #selector(AppDelegate.showAudioFilterWindow(_:))

    savedAudioFiltersMenu.delegate = self
    updateSavedFilters(forType: MPVProperty.af,
                       from: Preference.array(for: .savedAudioFilters)?.compactMap(SavedFilter.init(dict:)) ?? [])

    // Subtitle

    subMenu.delegate = self
    quickSettingsSub.action = #selector(MainWindowController.menuShowSubQuickSettings(_:))
    loadExternalSub.action = #selector(MainMenuActionHandler.menuLoadExternalSub(_:))
    subTrackMenu.delegate = self
    hideSubtitles.action = #selector(MainMenuActionHandler.menuToggleSubVisibility(_:))
    hideSecondSubtitles.action = #selector(MainMenuActionHandler.menuToggleSecondSubVisibility(_:))
    secondSubTrackMenu.delegate = self

    findOnlineSub.action = #selector(MainMenuActionHandler.menuFindOnlineSub(_:))
    saveDownloadedSub.action = #selector(MainMenuActionHandler.saveDownloadedSub(_:))

    onlineSubSourceMenu.delegate = self

    // - text size
    [increaseTextSize, decreaseTextSize, resetTextSize].forEach {
      $0.action = #selector(MainMenuActionHandler.menuChangeSubScale(_:))
    }

    // - delay
    [increaseSubDelay, decreaseSubDelay, increaseSubDelaySlightly, decreaseSubDelaySlightly].forEach { item in
      item?.action = #selector(MainMenuActionHandler.menuChangeSubDelay(_:))
    }
    resetSubDelay.action = #selector(MainMenuActionHandler.menuResetSubDelay(_:))

    // encoding
    let encodingTitles = AppData.encodings.map { $0.title }
    let encodingObjects = AppData.encodings.map { $0.code }
    bind(menu: encodingMenu, withOptions: encodingTitles, objects: encodingObjects, objectMap: nil, action: #selector(MainMenuActionHandler.menuSetSubEncoding(_:))) {
      PlayerCore.active.info.subEncoding == $0.representedObject as? String
    }
    subFont.action = #selector(MainMenuActionHandler.menuSubFont(_:))
    // Separate Auto from other encoding types
    encodingMenu.insertItem(NSMenuItem.separator(), at: 1)

    // Plugin

    if IINA_ENABLE_PLUGIN_SYSTEM {
      pluginMenu.delegate = self
      pluginMenu.autoenablesItems = false
    } else {
      pluginMenuItem.isHidden = true
    }

    // Window

    miniPlayer.action = #selector(MainWindowController.menuSwitchToMiniPlayer(_:))

    debugDump.isAlternate = false
    debugDump.keyEquivalentModifierMask = []
  }

  // MARK: - Update Menus

  func updateOtherKeyBindings(replacingAllWith newItems: [NSMenuItem]) {
    otherKeyBindingsMenu.removeAllItems()
    for item in newItems {
      otherKeyBindingsMenu.addItem(item)
    }
  }

  private func updatePlaylist() {
    playlistMenu.removeAllItems()
    PlayerCore.active.info.$playlist.withLock { playlist in
      for (index, item) in playlist.enumerated() {
        playlistMenu.addItem(withTitle: item.filenameForDisplay, action: #selector(MainMenuActionHandler.menuPlaylistItem(_:)),
                             tag: index, obj: nil, stateOn: item.isCurrent)
      }
    }
  }

  @objc private func chapterContextChanged(_ notification: Notification) {
    // A resign notification can arrive before AppKit updates mainWindow.
    DispatchQueue.main.async { [weak self] in self?.refreshChapterVisibility() }
  }

  private func refreshChapterVisibility() {
    let player = (NSApp.mainWindow?.windowController as? PlayerWindowController)?.livePlayer
    chapter.isHidden = !(player?.info.state.loaded == true && player?.info.chapters.isEmpty == false)
  }

  private func updateChapterList() {
    chapterMenu.removeAllItems()
    let player = PlayerCore.active
    let info = player.info
    let chapters = info.chapters
    let padder = { (time: String) -> String in
      let standard = (chapters.last?.time.stringRepresentation ?? "").reversed()
      return String((time.reversed() + standard[standard.index(standard.startIndex, offsetBy: time.count)...].map {
        $0 == ":" ? ":" : "0"
      }).reversed())
    }
    player.syncPositionIfNeeded()
    for (index, chapter) in chapters.enumerated() {
      let menuTitle = "\(padder(chapter.time.stringRepresentation)) – \(chapter.title)"
      let nextChapterTime = chapters[at: index+1]?.time ?? Constants.Time.infinite
      let isPlaying = info.videoPosition?.between(chapter.time, nextChapterTime) ?? false
      let menuItem = NSMenuItem(title: menuTitle, action: #selector(MainMenuActionHandler.menuChapterSwitch(_:)), keyEquivalent: "")
      menuItem.tag = index
      menuItem.state = isPlaying ? .on : .off
      menuItem.attributedTitle = NSAttributedString(string: menuTitle, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 0, weight: .regular)])
      chapterMenu.addItem(menuItem)
    }
  }

  private func updateTracks(forMenu menu: NSMenu, type: MPVTrack.TrackType) {
    let info = PlayerCore.active.info
    menu.removeAllItems()
    let tracks = info.trackList(type)
    let titleKey: String
    let isOn: Bool
    let canEnable: Bool
    switch type {
    case .audio:
      titleKey = "menu.track.enable_audio"
      isOn = (info.aid ?? 0) > 0
      canEnable = !tracks.isEmpty
    case .video:
      titleKey = "menu.track.enable_video"
      isOn = (info.vid ?? 0) > 0
      canEnable = !tracks.isEmpty
    case .sub:
      titleKey = "menu.track.enable_subtitles"
      isOn = (info.sid ?? 0) > 0 && info.isSubVisible
      canEnable = TrackSelectionPolicy.firstAvailableSubtitleID(tracks.map(\.id),
                                                                otherSelected: info.secondSid) != nil
    case .secondSub:
      titleKey = "menu.track.enable_secondary_subtitles"
      isOn = (info.secondSid ?? 0) > 0 && info.isSecondSubVisible
      canEnable = TrackSelectionPolicy.firstAvailableSubtitleID(tracks.map(\.id),
                                                                otherSelected: info.sid) != nil
    }
    menu.addItem(withTitle: NSLocalizedString(titleKey, comment: "Track visibility"),
                 action: #selector(MainMenuActionHandler.menuToggleTrack(_:)),
                 obj: type, stateOn: isOn, enabled: canEnable)
    menu.addItem(.separator())
    for track in tracks {
      let conflict = (type == .secondSub && track.id == info.sid) ||
                     (type == .sub && track.id == info.secondSid)
      menu.addItem(withTitle: track.readableTitle,
                   action: #selector(MainMenuActionHandler.menuChangeTrack(_:)),
                   obj: (track, type), stateOn: track.id == info.trackId(type), enabled: !conflict)
    }
  }

  private func updatePlaybackMenu() {
    let player = PlayerCore.active
    let playlistPanelVisible = player.isInMiniPlayer ? player.miniPlayer.isPlaylistVisible : player.mainWindow.sidebars.isShowing(.playlist)
    let isDisplayingPlaylist = playlistPanelVisible && player.mainWindow.sidebars.playlistView.currentTab == .playlist
    playlistPanel?.title = isDisplayingPlaylist ? Constants.String.hidePlaylistPanel : Constants.String.playlistPanel
    let isDisplayingChapters = playlistPanelVisible && player.mainWindow.sidebars.playlistView.currentTab == .chapters
    chapterPanel?.title = isDisplayingChapters ? Constants.String.hideChaptersPanel : Constants.String.chaptersPanel
    pause.title = player.info.state == .paused ? Constants.String.resume : Constants.String.pause
    abLoop.state = player.isABLoopActive ? .on : .off
    let loopMode = player.getLoopMode()
    fileLoop.state = loopMode == .file ? .on : .off
    speedReset.state = player.info.playSpeed == 1 ? .on : .off
    playlistLoop.state = loopMode == .playlist ? .on : .off
    let speed = player.info.playSpeed.groupedStringUpTo6Decimals
    speedIndicator.title = String(format: NSLocalizedString("menu.speed", comment: "Speed:"), speed)
  }

  private func updateVideoMenu() {
    let player = PlayerCore.active
    quickSettingsVideo?.title = "Video Settings"
    let info = player.info
    toggleHDR.isHidden = !(info.state.loaded && info.sourceIsHDR && (info.vid ?? 0) > 0)
    toggleHDR.state = info.hdrAvailable && info.hdrEnabled ? .on : .off
    showExtensions?.state = Preference.bool(for: .showExtensions) ? .on : .off
    let isInFullScreen = player.mainWindow.fsState.isFullscreen
    let isInPIP = player.mainWindow.pipStatus == .inPIP
    let isOntop = player.isInMiniPlayer ? player.miniPlayer.isOntop : player.mainWindow.isOntop
    let isDelogo = player.info.delogoFilter != nil
    alwaysOnTop.state = isOntop ? .on : .off
    lockAspectRatio.state = .on
    lockAspectRatio.isEnabled = false
    liveText.state = Preference.isLiveTextEnabled ? .on : .off
    deinterlace.state = player.info.deinterlace ? .on : .off
    fullScreen.title = isInFullScreen ? Constants.String.exitFullScreen : Constants.String.fullScreen
    pictureInPicture?.title = isInPIP ? Constants.String.exitPIP : Constants.String.pip
    miniPlayer.title = player.isInMiniPlayer ? Constants.String.exitMiniPlayer : Constants.String.miniPlayer
    delogo.state = isDelogo ? .on : .off
  }

  @objc private func menuToggleShowExtensions(_ sender: NSMenuItem) {
    Preference.set(!Preference.bool(for: .showExtensions), for: .showExtensions)
    NotificationCenter.default.post(name: Preference.showExtensionsDidChange, object: nil)
  }

  private func updateAudioMenu() {
    let player = PlayerCore.active
    let isDisplayingSettings = MainActor.assumeIsolated { PlaybackSettingsWindowController.section(for: player) == .audio }
    quickSettingsAudio?.title = isDisplayingSettings ? Constants.String.hideAudioPanel :
        Constants.String.audioPanel
    let volFmtString: String
    if player.info.isMuted {
      volFmtString = NSLocalizedString("menu.volume_muted", comment: "Volume: (Muted)")
      mute.state = .on
    } else {
      volFmtString = NSLocalizedString("menu.volume", comment: "Volume:")
      mute.state = .off
    }
    let volumeString = player.info.volume.groupedStringUpTo6Decimals
    volumeIndicator.title = String(format: volFmtString, volumeString)
    let audioDelayString = player.info.audioDelay.groupedStringUpTo6Decimals
    audioDelayIndicator.title = String(format: NSLocalizedString("menu.audio_delay", comment: "Audio Delay:"), audioDelayString)
  }

  private func updateAudioDevice() {
    let player = PlayerCore.active
    func populate() {
      audioDeviceMenu.removeAllItems()
      for device in player.cachedAudioDevices {
        audioDeviceMenu.addItem(withTitle: String(describing: device),
          action: #selector(AppDelegate.menuSelectAudioDevice(_:)), tag: nil,
          obj: device.name, stateOn: device.name == player.cachedAudioDevice)
      }
    }
    populate()
    player.refreshAudioDeviceSnapshot { [weak self, weak player] in
      guard let self, let player, PlayerCore.active === player else { return }
      self.audioDeviceMenu.removeAllItems()
      for device in player.cachedAudioDevices {
        self.audioDeviceMenu.addItem(withTitle: String(describing: device),
          action: #selector(AppDelegate.menuSelectAudioDevice(_:)), tag: nil,
          obj: device.name, stateOn: device.name == player.cachedAudioDevice)
      }
    }
  }

  private func updateFlipAndMirror() {
    let info = PlayerCore.active.info
    flip.state = info.flipFilter == nil ? .off : .on
    mirror.state = info.mirrorFilter == nil ? .off : .on
  }

  private func updateSubMenu() {
    let player = PlayerCore.active
    let isDisplayingSettings = MainActor.assumeIsolated { PlaybackSettingsWindowController.section(for: player) == .subtitles }
    quickSettingsSub?.title = isDisplayingSettings ? Constants.String.hideSubtitlesPanel :
        Constants.String.subtitlesPanel
    hideSubtitles.title = "Show Subtitles"
    hideSubtitles.state = player.info.isSubVisible ? .on : .off
    hideSecondSubtitles.title = player.info.isSecondSubVisible ? Constants.String.hideSecondSubtitles :
        Constants.String.showSecondSubtitles
    let subDelayString = player.info.subDelay.groupedStringUpTo6Decimals
    subDelayIndicator.title = String(format: NSLocalizedString("menu.sub_delay", comment: "Subtitle Delay:"), subDelayString)

    let encodingCode = player.info.subEncoding ?? "auto"
    for encoding in AppData.encodings {
      if encoding.code == encodingCode {
        encodingMenu.item(withTitle: encoding.title)?.state = .on
      }
    }

    let providerID = Preference.string(for: .onlineSubProvider) ?? OnlineSubtitle.Providers.openSub.id
    let providerName = OnlineSubtitle.Providers.nameForID(providerID)
    findOnlineSub.title = String(format: Constants.String.findOnlineSubtitles, providerName)
  }

  private func updateOnlineSubSourceMenu() {
    OnlineSubtitle.populateMenu(onlineSubSourceMenu,
                                action: #selector(MainMenuActionHandler.menuFindOnlineSub(_:)))
  }

  func updateSavedFiltersMenu(type: String) {
    let player = PlayerCore.active
    func populate() {
      let filters = type == MPVProperty.vf ? player.cachedVideoFilters : player.cachedAudioFilters
      let menu = type == MPVProperty.vf ? savedVideoFiltersMenu : savedAudioFiltersMenu
      for item in menu!.items {
        if let string = item.representedObject as? String, let filter = MPVFilter(rawString: string) {
          item.state = filters.contains { $0 == filter } ? .on : .off
        }
      }
    }
    populate()
    player.refreshFilterSnapshot { if PlayerCore.active === player { populate() } }
  }

  func updatePluginMenu() {
    guard IINA_ENABLE_PLUGIN_SYSTEM else { return }
    let isDisplayingPluginsPanel = PlayerCore.active.mainWindow.sidebars.isShowing(.plugins)
    let managePluginsItem = NSMenuItem(
      title: Constants.String.managePlugins,
      action: #selector(AppDelegate.showPluginPreferences(_:)),
      keyEquivalent: "")
    let showPanelItem = NSMenuItem(
      title: isDisplayingPluginsPanel ? Constants.String.hidePluginsPanel : Constants.String.showPluginsPanel,
      action: #selector(MainMenuActionHandler.showPluginsPanel(_:)),
      keyEquivalent: "")
    let developerTool = NSMenuItem()
    let reloadPluginsItem = NSMenuItem(
      title: NSLocalizedString("menu.reload_plugins", comment: "Reload All Plugins"),
      action: #selector(AppDelegate.reloadAllPlugins(_:)),
      keyEquivalent: "")

    pluginMenu.removeAllItems()
    pluginMenu.addItem(managePluginsItem)
    pluginMenu.addItem(showPanelItem)
    pluginMenu.addItem(.separator())

    developerTool.title = NSLocalizedString("menu.developer_tool", comment: "Developer Tool")
    developerTool.submenu = NSMenu()

    var errorList: [(String, String)] = []
    for (index, instance) in PlayerCore.active.plugins.enumerated() {
      var counter = 0
      var rootMenu: NSMenu! = pluginMenu
      let menuItems = (instance.plugin.globalInstance?.menuItems ?? []) + instance.menuItems

      if !menuItems.isEmpty {
        if index != 0 {
          pluginMenu.addItem(.separator())
        }

        pluginMenu.addItem(.sectionHeader(title: instance.plugin.name))

        for item in menuItems {
          if counter == 5 {
            Logger.log("Please avoid adding too much first-level menu items. yina will only display the first 5 of them.",
                       level: .warning, subsystem: instance.subsystem)
            let moreItem = NSMenuItem()
            moreItem.title = NSLocalizedString("menu.more_plugin", comment: "More…")
            rootMenu = NSMenu()
            moreItem.submenu = rootMenu
            pluginMenu.addItem(moreItem)
          }
          add(menuItemDef: item, to: rootMenu, for: instance, errorList: &errorList)
          counter += 1
        }
      }

      developerTool.submenu?.addItem(
        menuItem(forPluginInstance: instance, tag: JavasctiptDevTool.JSMenuItemInstance))
      if let globalInst = instance.plugin.globalInstance {
        developerTool.submenu?.addItem(
          menuItem(forPluginInstance: globalInst, tag: JavasctiptDevTool.JSMenuItemInstance))
      }
    }

    if errorList.count > 0 {
      let item = NSMenuItem(title: NSLocalizedString("menu.conflicting_shortcuts", comment: "Conflicting key shortcuts…"), action: nil, keyEquivalent: "")
      item.badge = NSMenuItemBadge.alerts(count: errorList.count)
      pluginMenu.insertItem(item, at: 0)
    }

    pluginMenu.addItem(.separator())
    pluginMenu.addItem(developerTool)
    pluginMenu.addItem(reloadPluginsItem)

  }
  
  
  @discardableResult
  private func add(menuItemDef item: JavascriptPluginMenuItem,
                   to menu: NSMenu,
                   for plugin: JavascriptPluginInstance,
                   errorList: inout [(String, String)]) -> NSMenuItem {
    if (item.isSeparator) {
      let item = NSMenuItem.separator()
      menu.addItem(item)
      return item
    }

    let menuItem: NSMenuItem
    if item.action == nil {
      menuItem = menu.addItem(withTitle: item.title, action: nil, target: plugin, obj: item)
    } else {
      menuItem = menu.addItem(withTitle: item.title,
                              action: #selector(plugin.menuItemAction(_:)),
                              target: plugin,
                              obj: item)
    }

    menuItem.isEnabled = item.enabled
    menuItem.state = item.selected ? .on : .off
    if let key = item.keyBinding {
      if PlayerCore.keyBindings[key] != nil {
        errorList.append((plugin.plugin.name, key))
      } else if let (kEqv, kMdf) = KeyCodeHelper.macOSKeyEquivalent(from: key) {
        menuItem.keyEquivalent = kEqv
        menuItem.keyEquivalentModifierMask = kMdf
      }
    }
    if !item.items.isEmpty {
      menuItem.submenu = NSMenu()
      for submenuItem in item.items {
        add(menuItemDef: submenuItem, to: menuItem.submenu!, for: plugin, errorList: &errorList)
      }
    }
    item.nsMenuItem = menuItem
    return menuItem
  }

  /**
   Bind a menu with a list of available options.

   - parameter menu:            the NSMenu
   - parameter withOptions:     option titles for each menu item, as an array
   - parameter objects:         objects that will be bind to each menu item, as an array
   - parameter objectMap:       alternatively, can pass a map like [title: object]
   - parameter action:          the action for each menu item
   - parameter checkStateBlock: a block to set each menu item's state
   */
  private func bind(menu: NSMenu,
                    withOptions titles: [String]?, objects: [Any?]?,
                    objectMap: [String: Any?]?,
                    action: Selector?, checkStateBlock block: @escaping (NSMenuItem) -> Bool) {
    // if use title
    if let titles {
      // options and objects must be same
      guard objects == nil || titles.count == objects?.count else {
        Logger.log("different object count when binding menu", level: .error)
        return
      }
      // add menu items
      for (index, title) in titles.enumerated() {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        if let object = objects?[index] {
          menuItem.representedObject = object
        } else {
          menuItem.representedObject = title
        }
        menu.addItem(menuItem)
      }
    }
    // if use map
    if let objectMap {
      for (title, obj) in objectMap {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.representedObject = obj
        menu.addItem(menuItem)
      }
    }
    // add to list
    menu.delegate = self
    menuBindingList.updateValue(block, forKey: menu)
  }

  private func updateOpenMenuItems() {
    open.title = "Open File…"
    openURL.title = "Open URL…"
  }

  // MARK: - Menu delegate

  func menuWillOpen(_ menu: NSMenu) {
    // If all menu items are disabled do not update the menus.
    guard !isDisabled else { return }
    switch menu {
    case fileMenu:
      updateOpenMenuItems()
    case playlistMenu:
      updatePlaylist()
    case chapterMenu:
      updateChapterList()
    case playbackMenu, speedMenu:
      updatePlaybackMenu()
    case videoMenu:
      updateVideoMenu()
      updatePlaybackMenu()
      updateSubMenu()
    case windowsMenu:
      updateVideoMenu()
    case videoTrackMenu:
      updateTracks(forMenu: menu, type: .video)
    case flipMenu:
      updateFlipAndMirror()
    case audioMenu:
      updateAudioMenu()
    case audioTrackMenu:
      updateTracks(forMenu: menu, type: .audio)
    case audioDeviceMenu:
      updateAudioDevice()
    case subMenu:
      updateSubMenu()
    case subTrackMenu:
      updateTracks(forMenu: menu, type: .sub)
    case secondSubTrackMenu:
      updateTracks(forMenu: menu, type: .secondSub)
    case onlineSubSourceMenu:
      updateOnlineSubSourceMenu()
    case savedVideoFiltersMenu:
      updateSavedFiltersMenu(type: MPVProperty.vf)
    case savedAudioFiltersMenu:
      updateSavedFiltersMenu(type: MPVProperty.af)
    case pluginMenu:
      PlayerCore.active.events.emit(.menuUpdate)
      updatePluginMenu()
    default: break
    }
    // check conveniently bound menus
    if let checkEnableBlock = menuBindingList[menu] {
      for item in menu.items {
        item.state = checkEnableBlock(item) ? .on : .off
      }
    }
  }

  // MARK: - Others

  func updateSavedFilters(forType type: String, from filters: [SavedFilter]) {
    let isVideo = type == MPVProperty.vf
    let menu: NSMenu! = isVideo ? savedVideoFiltersMenu : savedAudioFiltersMenu
    menu.removeAllItems()
    for filter in filters {
      let menuItem = NSMenuItem()
      menuItem.title = filter.name
      menuItem.action = isVideo ? #selector(MainMenuActionHandler.menuToggleVideoFilterString(_:)) : #selector(MainMenuActionHandler.menuToggleAudioFilterString(_:))
      menuItem.keyEquivalent = filter.shortcutKey
      menuItem.keyEquivalentModifierMask = filter.shortcutKeyModifiers
      menuItem.representedObject = filter.filterString
      menu.addItem(menuItem)
    }
  }

  func updateKeyEquivalentsFrom(_ keyBindings: [KeyMapping]) {
    let settings: [(NSMenuItem, Bool, [String], Bool, ClosedRange<Double>?, String?)] = [
      (showCurrentFileInFinder, true, [YINACommand.showCurrentFileInFinder.rawValue], false, nil, nil),
      (deleteCurrentFile, true, [YINACommand.deleteCurrentFile.rawValue], false, nil, nil),
      (savePlaylist, true, [YINACommand.saveCurrentPlaylist.rawValue], false, nil, nil),
      (playlistPanel, true, [YINACommand.playlistPanel.rawValue], false, nil, nil),
      (chapterPanel, true, [YINACommand.chapterPanel.rawValue], false, nil, nil),
      (findOnlineSub, true, [YINACommand.findOnlineSubs.rawValue], false, nil, nil),
      (saveDownloadedSub, true, [YINACommand.saveDownloadedSub.rawValue], false, nil, nil),
      (flip, true, [YINACommand.flip.rawValue], false, nil, nil),
      (mirror, true, [YINACommand.mirror.rawValue], false, nil, nil),
      (biggerSize, true, [YINACommand.biggerWindow.rawValue], false, nil, nil),
      (smallerSize, true, [YINACommand.smallerWindow.rawValue], false, nil, nil),
      (fitToScreen, true, [YINACommand.fitToScreen.rawValue], false, nil, nil),
      (miniPlayer, true, [YINACommand.toggleMusicMode.rawValue], false, nil, nil),
      (liveText, true, [YINACommand.liveText.rawValue], false, nil, nil),
      (pictureInPicture, true, [YINACommand.togglePIP.rawValue], false, nil, nil),
      (cycleVideoTracks, false, ["cycle", "video"], false, nil, nil),
      (cycleAudioTracks, false, ["cycle", "audio"], false, nil, nil),
      (cycleSubtitles, false, ["cycle", "sub"], false, nil, nil),
      (nextChapter, false, ["add", "chapter", "1"], false, nil, nil),
      (previousChapter, false, ["add", "chapter", "-1"], false, nil, nil),
      (pause, false, ["cycle", "pause"], false, nil, nil),
      (stop, false, ["stop"], false, nil, nil),
      (forward, false, ["seek", "5"], true, 5.0...60.0, "seek_forward"),
      (backward, false, ["seek", "-5"], true, -60.0...(-5.0), "seek_backward"),
      (nextFrame, false, ["frame-step"], false, nil, nil),
      (previousFrame, false, ["frame-back-step"], false, nil, nil),
      (nextMedia, false, ["playlist-next"], false, nil, nil),
      (previousMedia, false, ["playlist-prev"], false, nil, nil),
      (speedUp, false, ["multiply", "speed", "2.0"], true, 1.5...3.0, "speed_up"),
      (speedUpSlightly, false, ["multiply", "speed", "1.1"], true, 1.01...1.49, "speed_up"),
      (speedDown, false, ["multiply", "speed", "0.5"], true, 0...0.7, "speed_down"),
      (speedDownSlightly, false, ["multiply", "speed", "0.9"], true, 0.71...0.99, "speed_down"),
      (speedReset, false, ["set", "speed", "1.0"], true, nil, nil),
      (abLoop, false, ["ab-loop"], false, nil, nil),
      (fileLoop, false, ["cycle-values", "loop", "\"inf\"", "\"no\""], false, nil, nil),
      (screenshot, false, ["screenshot"], false, nil, nil),
      (halfSize, false, ["set", "window-scale", "0.5"], true, nil, nil),
      (normalSize, false, ["set", "window-scale", "1"], true, nil, nil),
      (doubleSize, false, ["set", "window-scale", "2"], true, nil, nil),
      (fullScreen, false, ["cycle", "fullscreen"], false, nil, nil),
      (alwaysOnTop, false, ["cycle", "ontop"], false, nil, nil),
      (increaseVolume, false, ["add", "volume", "5"], true, 5.0...10.0, "volume_up"),
      (decreaseVolume, false, ["add", "volume", "-5"], true, -10.0...(-5.0), "volume_down"),
      (increaseVolumeSlightly, false, ["add", "volume", "1"], true, 1.0...2.0, "volume_up"),
      (decreaseVolumeSlightly, false, ["add", "volume", "-1"], true, -2.0...(-1.0), "volume_down"),
      (decreaseAudioDelay, false, ["add", "audio-delay", "-0.5"], true, nil, "audio_delay_down"),
      (decreaseAudioDelaySlightly, false, ["add", "audio-delay", "-0.1"], true, nil, "audio_delay_down"),
      (increaseAudioDelay, false, ["add", "audio-delay", "0.5"], true, nil, "audio_delay_up"),
      (increaseAudioDelaySlightly, false, ["add", "audio-delay", "0.1"], true, nil, "audio_delay_up"),
      (resetAudioDelay, false, ["set", "audio-delay", "0"], true, nil, nil),
      (hideSubtitles, false, ["cycle", "sub-visibility"], false, nil, nil),
      (hideSecondSubtitles, false, ["cycle", "secondary-sub-visibility"], false, nil, nil),
      (decreaseSubDelay, false, ["add", "sub-delay", "-0.5"], true, nil, "sub_delay_down"),
      (decreaseSubDelaySlightly, false, ["add", "sub-delay", "-0.1"], true, nil, "sub_delay_down"),
      (increaseSubDelay, false, ["add", "sub-delay", "0.5"], true, nil, "sub_delay_up"),
      (increaseSubDelaySlightly, false, ["add", "sub-delay", "0.1"], true, nil, "sub_delay_up"),
      (resetSubDelay, false, ["set", "sub-delay", "0"], true, nil, nil),
      (increaseTextSize, false, ["multiply", "sub-scale", "1.1"], true, 1.01...1.49, nil),
      (decreaseTextSize, false, ["multiply", "sub-scale", "0.9"], true, 0.71...0.99, nil),
      (resetTextSize, false, ["set", "sub-scale", "1"], true, nil, nil),
      (alwaysOnTop, false, ["cycle", "ontop"], false, nil, nil),
      (fullScreen, false, ["cycle", "fullscreen"], false, nil, nil),
    ]

    var otherActionsMenuItems: [NSMenuItem] = []

    /// Loop over all the list of menu items which can be matched with one or more `KeyMapping`s
    settings.forEach { (menuItem, isYINACmd, actions, normalizeLastNum, numRange, l10nKey) in
      /// Loop over all key bindings. Examine each binding's action and see if it is equivalent to `menuItem`'s action
      var didBindMenuItem = false
      for kb in keyBindings where !kb.isTemporarilyDisabledMuteShortcut {
        guard kb.isYINACommand == isYINACmd else { continue }
        let (sameAction, value, extraData) = sameKeyAction(kb.action, actions, normalizeLastNum, numRange)
        if sameAction, let (kEqv, kMdf) = KeyCodeHelper.macOSKeyEquivalent(from: kb.normalizedMpvKey) {
          /// If we got here, `KeyMapping`'s action qualifies for being bound to `menuItem`.
          let kbMenuItem: NSMenuItem

          if didBindMenuItem {
            /// This `KeyMapping` matches a menu item whose key equivalent was set from a different `KeyMapping`.
            /// There can only be one key equivalent per menu item, so we will create a duplicate menu item and put it in a hidden menu.
            kbMenuItem = NSMenuItem(title: menuItem.title, action: menuItem.action, keyEquivalent: "")
            kbMenuItem.tag = menuItem.tag
            otherActionsMenuItems.append(kbMenuItem)
          } else {
            /// This `KeyMapping` was the first match found for this menu item.
            kbMenuItem = menuItem
            didBindMenuItem = true
          }
          updateMenuItem(kbMenuItem, kEqv: kEqv, kMdf: kMdf, l10nKey: l10nKey, value: value, extraData: extraData)
        }
      }

      if !didBindMenuItem {
        // Need to regenerate `title` and `representedObject` from their default values.
        // This is needed for the case where the menu item previously matched to a key binding, but now there is no match.
        // Obviously this is a little kludgey, but it avoids having to do a big refactor and/or writing a bunch of new code.
        let (_, value, extraData) = sameKeyAction(actions, actions, normalizeLastNum, numRange)
        // An "alternate" menu item appear is intended to replace a "normal" menu item in the menu if its modifier key is held down
        // (typically Option). But this key needs to be specified in its modifier flags, or the item may never appear.
        let modifiers: NSEvent.ModifierFlags = menuItem.isAlternate ? [.option] : []
        updateMenuItem(menuItem, kEqv: "", kMdf: modifiers, l10nKey: l10nKey, value: value, extraData: extraData)
      }
    }

    speedUp.title = "Speed Up"
    speedDown.title = "Speed Down"
    updateOtherKeyBindings(replacingAllWith: otherActionsMenuItems)
  }

  /// Updates the key equivalent of the given menu item.
  /// May also update its title and representedObject, for items which can change based on some param value(s).
  private func updateMenuItem(_ menuItem: NSMenuItem, kEqv: String, kMdf: NSEvent.ModifierFlags, l10nKey: String?, value: Double?, extraData: Any?) {
    menuItem.keyEquivalent = kEqv
    menuItem.keyEquivalentModifierMask = kMdf

    if let value, let l10nKey {
      menuItem.title = String(format: NSLocalizedString("menu." + l10nKey, comment: ""), abs(value).groupedStringUpTo6Decimals)
      if let extraData {
        menuItem.representedObject = (value, extraData)
      } else {
        menuItem.representedObject = value
      }
    } else {
      // Clear any previous value
      menuItem.representedObject = nil
    }
  }

  /// Disable all menu items.
  ///
  /// This method is used during application termination to stop any further input from the user and when displaying alerts.
  func disableAllMenus() {
    isDisabled = true
    setIsEnabledInAllMenuItems(NSApp.mainMenu!, false)
  }

  func enableAllMenus() {
    isDisabled = false
    setIsEnabledInAllMenuItems(NSApp.mainMenu!, true)
  }

  /// Set `isEnabled` to the given value in all menu items in the given menu and any submenus.
  ///
  /// This method recursively descends through the entire tree of menu items setting `isEnabled` in all items.
  /// - Parameter menu: Menu to disable or enable.
  /// - Parameter value: Value to set `isEnabled` to.
  private func setIsEnabledInAllMenuItems(_ menu: NSMenu, _ value: Bool) {
    for item in menu.items {
      if item.hasSubmenu {
        setIsEnabledInAllMenuItems(item.submenu!, value)
      }
      item.isEnabled = value
    }
  }
}
