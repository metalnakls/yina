//
//  MainWindowMenuActions.swift
//  yina
//
//  Created by lhc on 25/12/2016.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa


class MainMenuActionHandler: NSResponder, NSMenuItemValidation {

  unowned var player: PlayerCore

  init(playerCore: PlayerCore) {
    self.player = playerCore
    super.init()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  @objc func menuToggleFullDisplayHeight(_ sender: NSMenuItem) {
    Preference.set(!Preference.bool(for: .useFullDisplayHeight), for: .useFullDisplayHeight)
  }

  @objc func menuToggleHDR(_ sender: NSMenuItem) {
    guard canToggleHDR else { return }
    player.info.hdrEnabled.toggle()
    player.postNotification(.yinaHDRChanged)
    player.refreshEdrMode()
  }

  var canToggleHDR: Bool {
    let info = player.info
    return info.state.loaded && info.hdrAvailable && (info.vid ?? 0) > 0
  }

  @objc func menuSavePlaylist(_ sender: NSMenuItem) {
    Utility.quickSavePanel(title: "Save to playlist", types: ["m3u8"], sheetWindow: player.currentWindow) { (url) in
      if url.isFileURL {
        var playlist = ""
        self.player.info.$playlist.withLock {
          for item in $0 {
            playlist.append((item.filename + "\n"))
          }
        }
        do {
          try playlist.write(to: url, atomically: true, encoding: String.Encoding.utf8)
        } catch let error as NSError {
          Utility.showAlert("error_saving_file", arguments: ["playlist",
                                                            error.localizedDescription])
        }
      }
    }
  }

  @objc func menuShowCurrentFileInFinder(_ sender: NSMenuItem) {
    guard let url = player.info.currentURL, !player.info.isNetworkResource else { return }
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }

  @objc func menuDeleteCurrentFile(_ sender: NSMenuItem) {
    deleteCurrentFile(permanently: false)
  }

  // Currently only used for key commands.
  @objc func menuDeleteCurrentFileHard(_ sender: NSMenuItem) {
    deleteCurrentFile(permanently: true)
  }

  private func deleteCurrentFile(permanently: Bool) {
    guard let url = player.info.currentURL, !player.info.isNetworkResource else { return }
    player.removeCurrentPlaylistEntry { success in
      guard success else { return }
      do {
        if permanently { try FileManager.default.removeItem(at: url) }
        else { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }
      } catch {
        Utility.showAlert("playlist.error_deleting", arguments: [error.localizedDescription])
      }
    }
  }

}

// MARK: - Control

extension MainMenuActionHandler {
  @objc func menuTogglePause(_ sender: NSMenuItem) {
    player.togglePause()
    // set speed to 0 if is fastforwarding
    if player.mainWindow.isFastforwarding {
      player.setSpeed(1)
      player.mainWindow.isFastforwarding = false
    }
  }

  @objc func menuStop(_ sender: NSMenuItem) {
    // FIXME: handle stop
    player.stop()
  }

  @objc func menuStep(_ sender: NSMenuItem) {
    if let args = sender.representedObject as? (Double, Preference.SeekOption) {
      player.seek(relativeSecond: args.0, option: args.1)
    } else {
      let seconds = Double(abs((sender.representedObject as? Int) ?? 5))
      if sender.tag == 0 { // -> 5s
        player.seek(relativeSecond: seconds, option: Preference.SeekOption.defaultValue)
      } else if sender.tag == 1 { // <- 5s
        player.seek(relativeSecond: -seconds, option: Preference.SeekOption.defaultValue)
      }
    }
  }

  @objc func menuStepFrame(_ sender: NSMenuItem) {
    if player.info.state == .playing {
      player.pause()
    }
    if sender.tag == 0 { // -> 1f
      player.frameStep(backwards: false)
    } else if sender.tag == 1 { // <- 1f
      player.frameStep(backwards: true)
    }
  }

  @objc func menuChangeSpeed(_ sender: NSMenuItem) {
    if sender.tag == 5 {
      player.setSpeed(1)
      return
    }
    if let multiplier = sender.representedObject as? Double {
      player.setSpeed(player.info.playSpeed * multiplier)
    }
  }

  @objc func menuJumpToBegin(_ sender: NSMenuItem) {
    player.seek(absoluteSecond: 0)
  }

  @objc func menuJumpTo(_ sender: NSMenuItem) {
    // Make certain the cached video position in the playback info is up to date.
    player.syncPositionIfNeeded()
    Utility.quickPromptPanel("jump_to", inputValue: self.player.info.videoPosition?.stringRepresentationWithPrecision(3)) { input in
      if let vt = VideoTime(input) {
        self.player.seek(absoluteSecond: vt.second)
      }
    }
  }

  @objc func menuSnapshot(_ sender: NSMenuItem) {
    player.screenshot()
  }

  @objc func menuABLoop(_ sender: NSMenuItem) {
    player.mainWindow.abLoop()
  }

  @objc func menuFileLoop(_ sender: NSMenuItem) {
    player.toggleFileLoop()
  }

  @objc func menuPlaylistLoop(_ sender: NSMenuItem) {
    player.togglePlaylistLoop()
  }

  @objc func menuPlaylistItem(_ sender: NSMenuItem) {
    let index = sender.tag
    player.playFileInPlaylist(index)
  }

  @objc func menuChapterSwitch(_ sender: NSMenuItem) {
    let index = sender.tag
    guard player.playChapter(index) != nil else {
      Logger.log("Cannot switch to chapter \(index) because it was not found! Will ignore request and reload chapters instead",
                 subsystem: player.subsystem)
      player.getChapters()
      return
    }
  }

  @objc func menuChangeTrack(_ sender: NSMenuItem) {
    if let trackObj = sender.representedObject as? (MPVTrack, MPVTrack.TrackType) {
      player.setTrack(trackObj.0.id, forType: trackObj.1)
    } else if let trackObj = sender.representedObject as? MPVTrack {
      player.setTrack(trackObj.id, forType: trackObj.type)
    }
  }

  @objc func menuToggleTrack(_ sender: NSMenuItem) {
    guard let type = sender.representedObject as? MPVTrack.TrackType else { return }
    let tracks = player.info.trackList(type)
    guard !tracks.isEmpty else { return }
    let selected = player.info.trackId(type) ?? 0
    switch type {
    case .audio, .video:
      player.setTrack(selected > 0 ? 0 : tracks[0].id, forType: type)
    case .sub:
      if selected > 0 {
        player.toggleSubVisibility()
      } else if let first = TrackSelectionPolicy.firstAvailableSubtitleID(tracks.map(\.id),
                                                                         otherSelected: player.info.secondSid) {
        player.setTrack(first, forType: .sub)
        player.toggleSubVisibility(true)
      }
    case .secondSub:
      if selected > 0 {
        player.toggleSecondSubVisibility()
      } else if let first = TrackSelectionPolicy.firstAvailableSubtitleID(tracks.map(\.id),
                                                                         otherSelected: player.info.sid) {
        player.setTrack(first, forType: .secondSub)
      }
    }
  }

  @objc func menuNextMedia(_ sender: NSMenuItem) {
    player.navigateInPlaylist(nextMedia: true)
  }

  @objc func menuPreviousMedia(_ sender: NSMenuItem) {
    player.navigateInPlaylist(nextMedia: false)
  }

  @objc func menuNextChapter(_ sender: NSMenuItem) {
    player.mpv.performOrdered([.command(["add", "chapter", "1"])])
  }

  @objc func menuPreviousChapter(_ sender: NSMenuItem) {
    player.mpv.performOrdered([.command(["add", "chapter", "-1"])])
  }
}

// MARK: - Video

extension MainMenuActionHandler {
  @objc func menuChangeAspect(_ sender: NSMenuItem) {
    if let aspectStr = sender.representedObject as? String {
      player.setVideoAspect(aspectStr)
    } else {
      Logger.log("Unknown aspect in menuChangeAspect(): \(sender.representedObject.debugDescription)", level: .error)
    }
  }

  @objc func menuChangeCrop(_ sender: NSMenuItem) {
    if let cropStr = sender.representedObject as? String {
      if cropStr == "Custom" {
        player.mainWindow.sidebars.hideAllSideBars {
          self.player.mainWindow.interactiveMode
            .enter(mode: .crop, selectWholeVideoByDefault: true)
        }
        return
      }
      player.setCrop(fromString: cropStr)
    } else {
      Logger.log("sender.representedObject is not a string in menuChangeCrop()", level: .error)
    }
  }

  @objc func menuChangeRotation(_ sender: NSMenuItem) {
    if let rotationInt = sender.representedObject as? Int {
      player.setVideoRotate(rotationInt)
    }
  }

  @objc func menuToggleFlip(_ sender: NSMenuItem) {
    if player.info.flipFilter == nil {
      player.setFlip(true)
    } else {
      player.setFlip(false)
    }
  }

  @objc func menuToggleMirror(_ sender: NSMenuItem) {
    if player.info.mirrorFilter == nil {
      player.setMirror(true)
    } else {
      player.setMirror(false)
    }
  }

  @objc func menuToggleDeinterlace(_ sender: NSMenuItem) {
    player.toggleDeinterlace(sender.state != .on)
  }

  @objc
  func menuToggleVideoFilterString(_ sender: NSMenuItem) {
    if let string = (sender.representedObject as? String) {
      menuToggleFilterString(string, forType: MPVProperty.vf)
    }
  }

  private func menuToggleFilterString(_ string: String, forType type: String) {
    guard let filter = MPVFilter(rawString: string) else { return }
    player.toggleFilter(filter, in: type) { success in
      if !success { Utility.showAlert("filter.incorrect") }
    }
  }
}

// MARK: - Audio

extension MainMenuActionHandler {
  @objc func menuLoadExternalAudio(_ sender: NSMenuItem) {
    let currentDir = player.info.currentURL?.deletingLastPathComponent()
    Utility.quickOpenPanel(title: "Load external audio file", chooseDir: false, dir: currentDir,
                           sheetWindow: player.currentWindow,
                           allowedFileTypes: Utility.playableFileExt) { url in
      self.player.loadExternalAudioFile(url)
    }
  }

  @objc func menuChangeVolume(_ sender: NSMenuItem) {
    if let volumeDelta = sender.representedObject as? Int {
      let newVolume = Double(volumeDelta) + player.info.volume
      player.setVolume(newVolume)
    } else {
      Logger.log("sender.representedObject is not int in menuChangeVolume()", level: .error)
    }
  }

  @objc func menuToggleMute(_ sender: NSMenuItem) {
    player.toggleMute()
  }

  @objc func menuChangeAudioDelay(_ sender: NSMenuItem) {
    if let delayDelta = sender.representedObject as? Double {
      let newDelay = player.info.audioDelay + delayDelta
      player.setAudioDelay(newDelay)
    } else {
      Logger.log("sender.representedObject is not Double in menuChangeAudioDelay()", level: .error)
    }
  }

  @objc func menuResetAudioDelay(_ sender: NSMenuItem) {
    player.setAudioDelay(0)
  }

  @objc
  func menuToggleAudioFilterString(_ sender: NSMenuItem) {
    if let string = (sender.representedObject as? String) {
      menuToggleFilterString(string, forType: MPVProperty.af)
    }
  }
}

// MARK: - Sub

extension MainMenuActionHandler {
  @objc func menuLoadExternalSub(_ sender: NSMenuItem) {
    let currentDir = player.info.currentURL?.deletingLastPathComponent()
    // In addition to subtitle files allow the user to choose video files as mpv will look for and
    // load embedded subtitle streams in the video file.
    Utility.quickOpenPanel(title: "Load external subtitle", chooseDir: false, dir: currentDir,
                           sheetWindow: player.currentWindow,
                           allowedFileTypes: Utility.containsSubExt) { url in
      self.player.loadExternalSubFile(url, delay: true)
    }
  }

  @objc func menuToggleSubVisibility(_ sender: NSMenuItem) {
    player.toggleSubVisibility()
  }

  @objc func menuToggleSecondSubVisibility(_ sender: NSMenuItem) {
    player.toggleSecondSubVisibility()
  }

  @objc func menuChangeSubDelay(_ sender: NSMenuItem) {
    if let delayDelta = sender.representedObject as? Double {
      let newDelay = player.info.subDelay + delayDelta
      player.setSubDelay(newDelay)
    } else {
      Logger.log("sender.representedObject is not Double in menuChangeSubDelay()", level: .error)
    }
  }

  @objc func menuChangeSubScale(_ sender: NSMenuItem) {
    let primary = (sender.representedObject as? MPVTrack.TrackType) != .secondSub
    if sender.tag == 0 {
      player.setSubScale(1, forPrimary: primary)
      return
    }
    let amount = sender.tag > 0 ? 0.1 : -0.1
    let currentScale = primary ? player.info.subScale : player.info.secondarySubScale
    let displayValue = currentScale >= 1 ? currentScale : -1/currentScale
    let truncated = round(displayValue * 100) / 100
    var newTruncated = truncated + amount
    // range for this value should be (~, -1), (1, ~)
    if newTruncated > 0 && newTruncated < 1 || newTruncated > -1 && newTruncated < 0 {
      newTruncated = -truncated + amount
    }
    player.setSubScale(abs(newTruncated > 0 ? newTruncated : 1 / newTruncated), forPrimary: primary)
  }

  @objc func menuResetSubDelay(_ sender: NSMenuItem) {
    player.setSubDelay(0)
  }

  @objc func menuSetSubEncoding(_ sender: NSMenuItem) {
    player.setSubEncoding((sender.representedObject as? String) ?? "auto")
    player.reloadAllSubs()
  }

  @objc func menuSubFont(_ sender: NSMenuItem) {
    player.chooseSubFont()
  }

  @objc func menuFindOnlineSub(_ sender: NSMenuItem) {
    // return if last search is not finished
    guard let url = player.info.currentURL else { return }
    if player.isSearchingOnlineSubtitle {
      player.showOnlineSubtitleWindow()
      return
    }

    player.isSearchingOnlineSubtitle = true
    OnlineSubtitle.search(forFile: url, player: player, providerID: sender.representedObject as? String) { urls in
      guard self.player.info.currentURL == url else {
        self.player.isSearchingOnlineSubtitle = false
        self.player.hideOnlineSubtitleWindow()
        return
      }
      if urls.isEmpty {
        self.player.showOnlineSubtitleMessage(.foundSub(0))
      } else {
        for url in urls {
          Logger.log("Saved subtitle to \(url.path)")
          self.player.loadExternalSubFile(url)
          if let existing = self.player.info.$subTracks.withLock({ $0.first { $0.externalFilename == url.path } }) {
            self.player.setTrack(existing.id, forType: .sub)
          }
        }
        self.player.requestSubtitleVisibility(true)
        self.player.showOnlineSubtitleMessage(.downloadedSub(
          urls.map({ $0.lastPathComponent }).joined(separator: "\n")
        ))
      }
      self.player.isSearchingOnlineSubtitle = false
    }
  }

  @objc func saveDownloadedSub(_ sender: NSMenuItem) {
    let selected = player.info.$subTracks.withLock { $0.filter { $0.id == player.info.sid } }
    guard selected.count > 0 else {
      Utility.showAlert("sub.no_selected")

      return
    }
    let sub = selected[0]
    // make sure it's a downloaded sub
    guard let path = sub.externalFilename, path.contains("/var/") else {
      Utility.showAlert("sub.no_selected")
      return
    }
    let subURL = URL(fileURLWithPath: path)
    let subFileName = subURL.lastPathComponent
    let windowTitle = NSLocalizedString("alert.sub.save_downloaded.title", comment: "Save Downloaded Subtitle")
    Utility.quickSavePanel(title: windowTitle, filename: subFileName, sheetWindow: player.currentWindow) { (destURL) in
      do {
        // The Save panel checks to see if a file already exists and if so asks if it should be
        // replaced. The quickSavePanel would not have called this code if the user canceled, so if
        // the destination file already exists move it to the trash.
        do {
          try FileManager.default.trashItem(at: destURL, resultingItemURL: nil)
            Logger.log("Trashed existing subtitle file \(destURL)")
          } catch CocoaError.fileNoSuchFile {
            // Expected, ignore error. The Apple Secure Coding Guide in the section Race Conditions
            // and Secure File Operations recommends attempting an operation and handling errors
            // gracefully instead of trying to figure out ahead of time whether the operation will
            // succeed.
          }
          try FileManager.default.copyItem(at: subURL, to: destURL)
          Logger.log("Saved downloaded subtitle to \(destURL.path)")
      } catch let error as NSError {
        Utility.showAlert("error_saving_file", arguments: ["subtitle", error.localizedDescription])
      }
    }
  }

  @objc func menuCycleTrack(_ sender: NSMenuItem) {
    switch sender.tag {
    case 0: player.mpv.performOrdered([.command(["cycle", "video"])])
    case 1: player.mpv.performOrdered([.command(["cycle", "audio"])])
    case 2: player.mpv.performOrdered([.command(["cycle", "sub"])])
    default: break
    }
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    switch menuItem.action {
    case #selector(menuToggleHDR(_:)): return canToggleHDR
    case #selector(menuDeleteCurrentFile(_:)), #selector(menuShowCurrentFileInFinder(_:)):
      return player.info.currentURL != nil && !player.info.isNetworkResource
    default:
      break
    }
    return true
  }

  // MARK: - Plugin

  @objc func showPluginsPanel(_ sender: NSMenuItem) {
    player.mainWindow.sidebars.show(sidebar: .plugins)
  }
}
