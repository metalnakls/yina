//
//  AppleScriptSupport.swift
//  yina
//  Adapted from iina/iina#6758 for yina’s asynchronous playback and window lifecycle.
//
//  Created by Ryan Whitney on 2026-12-20.
//  Copyright © 2026 lhc. All rights reserved.
//

import Cocoa

// yina.sdef refers to the properties, methods and classes in this file by name. Renaming one without updating
// the sdef breaks scripting at runtime, with no compiler error.
// Cocoa scripting calls them on the main thread.

// MARK: - Application

extension AppDelegate {

  func application(_ sender: NSApplication, delegateHandlesKey key: String) -> Bool {
    key == "scriptingPlayers"
  }

  @objc var scriptingPlayers: [PlayerCore] {
    PlayerCore.scriptingPlayers
  }
}

// MARK: - Player

extension PlayerCore {

  /// The players with media open, ordered front to back. Reading this list must never allocate a player or load a window.
  static var scriptingPlayers: [PlayerCore] {
    let windows = NSApp.orderedWindows
    func order(of player: PlayerCore) -> Int {
      guard player.mainWindow.isWindowLoaded, let window = player.currentWindow else { return windows.count }
      return windows.firstIndex(of: window) ?? windows.count
    }
    return playerCores.filter { $0.info.state.active }.sorted { order(of: $0) < order(of: $1) }
  }

  @objc var scriptingID: Int {
    playerNumber
  }

  @objc var scriptingName: String {
    info.currentURL?.lastPathComponent ?? ""
  }

  @objc var scriptingFile: URL? {
    guard let url = info.currentURL, url.isFileURL else { return nil }
    return url
  }

  @objc var scriptingURL: String {
    guard let url = info.currentURL, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
    parts.user = nil
    parts.password = nil
    return parts.string ?? ""
  }

  @objc var scriptingIsPlaying: Bool {
    info.state.loaded && !effectivePaused
  }

  @objc var scriptingIsLoading: Bool {
    !info.state.loaded
  }

  @objc var scriptingCurrentTime: Double {
    get {
      return info.videoPosition?.second ?? 0
    }
    set {
      // mpv cannot seek before the file has loaded.
      guard requireFinite(newValue), info.state.loaded else { return }
      seek(absoluteSecond: max(0, newValue))
    }
  }

  @objc var scriptingDuration: Double {
    return info.videoDuration?.second ?? 0
  }

  // Match the controls and read observed state. Waiting for an mpv reply here
  // would block the main thread, including the callback that updates it.
  @objc var scriptingSpeed: Double {
    get { info.playSpeed }
    set {
      // mpv does not accept a speed above 100.
      guard (AppData.mpvMinPlaybackSpeed...100).contains(newValue) else {
        return failScriptCommand("The speed must be from \(AppData.mpvMinPlaybackSpeed) to 100.")
      }
      setSpeed(newValue)
    }
  }

  @objc var scriptingVolume: Double {
    get { info.volume }
    set {
      guard (Self.minimumVolume...Self.maximumVolume).contains(newValue) else {
        return failScriptCommand("The volume must be from 100 to 400.")
      }
      setVolume(newValue)
    }
  }

  @objc var scriptingIsMuted: Bool {
    get { info.isMuted }
    set { toggleMute(newValue) }
  }

  @objc var scriptingLoopMode: FourCharCode {
    get {
      switch getLoopMode() {
      case .off: return ScriptingLoopMode.off
      case .file: return ScriptingLoopMode.file
      case .playlist: return ScriptingLoopMode.playlist
      }
    }
    set {
      switch newValue {
      case ScriptingLoopMode.off: setLoopMode(.off)
      case ScriptingLoopMode.file: setLoopMode(.file)
      case ScriptingLoopMode.playlist: setLoopMode(.playlist)
      default: break
      }
    }
  }

  @objc var scriptingIsShuffled: Bool {
    get { info.isShuffled }
    set {
      guard newValue != info.isShuffled else { return }
      toggleShuffle()
    }
  }

  @objc var scriptingAudioDelay: Double {
    get { info.audioDelay }
    set {
      guard requireFinite(newValue) else { return }
      setAudioDelay(newValue)
    }
  }

  @objc var scriptingSubtitleDelay: Double {
    get { info.subDelay }
    set {
      guard requireFinite(newValue) else { return }
      setSubDelay(newValue)
    }
  }

  @objc var scriptingIsSubtitleVisible: Bool {
    get { info.isSubVisible }
    set { toggleSubVisibility(newValue) }
  }

  @objc var scriptingVideoWidth: Int {
    info.videoWidth ?? 0
  }

  @objc var scriptingVideoHeight: Int {
    info.videoHeight ?? 0
  }

  @objc var scriptingAspectRatio: String {
    get { info.unsureAspect }
    set {
      // `setVideoAspect` resets the aspect ratio to the default when given any other text.
      let isDefault = newValue.caseInsensitiveCompare("Default") == .orderedSame
      let isRatio = Aspect(string: newValue).map { $0.width > 0 && $0.height > 0 } ?? false
      guard isDefault || isRatio else {
        return failScriptCommand("The aspect ratio must be two positive numbers separated by a colon, or \"Default\".")
      }
      setVideoAspect(newValue)
    }
  }

  @objc var scriptingRotation: Int {
    get { info.rotation }
    set {
      guard AppData.rotations.contains(newValue) else {
        return failScriptCommand("The rotation must be 0, 90, 180 or 270.")
      }
      setVideoRotate(newValue)
    }
  }

  @objc var scriptingIsDeinterlaced: Bool {
    get { info.deinterlace }
    set { toggleDeinterlace(newValue) }
  }

  @objc var scriptingIsFullScreen: Bool {
    get { mainWindow.fsState.isFullscreen }
    set {
      guard mainWindow.loaded, mainWindow.pipStatus == .notInPIP,
            newValue != mainWindow.fsState.isFullscreen else { return }
      if case .animating = mainWindow.fsState { return }
      mainWindow.toggleWindowFullScreen()
    }
  }

  @objc var scriptingIsInPictureInPicture: Bool {
    get { mainWindow.pipStatus == .inPIP }
    set {
      if newValue {
        guard mainWindow.loaded, mainWindow.pipStatus == .notInPIP else { return }
        mainWindow.enterPIP()
      } else {
        mainWindow.exitPIP()
      }
    }
  }

  @objc var scriptingIsFloatingOnTop: Bool {
    get { currentController.isOntop }
    set { currentController.setWindowFloatingOnTop(newValue) }
  }

  @objc var scriptingWindow: NSWindow? {
    mainWindow.isWindowLoaded ? currentWindow : nil
  }
}

/// Makes the command that Cocoa scripting is executing fail, so that the script gets an error with this message.
private func failScriptCommand(_ message: String, number: Int = errOSACantAssign) {
  let command = NSScriptCommand.current()
  command?.scriptErrorNumber = number
  command?.scriptErrorString = message
}

/// Returns whether `value` is finite, and fails the command if it is not. JavaScript can send NaN and infinity.
private func requireFinite(_ value: Double, number: Int = errOSACantAssign) -> Bool {
  if !value.isFinite {
    failScriptCommand("The number must be finite.", number: number)
  }
  return value.isFinite
}

/// The four-character codes of the `loop mode` values in yina.sdef.
private enum ScriptingLoopMode {
  static let off: FourCharCode = "LpNo".utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
  static let file: FourCharCode = "LpFl".utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
  static let playlist: FourCharCode = "LpPl".utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
}

// MARK: - Commands

extension PlayerCore {

  @objc func handlePlayScriptCommand(_ command: NSScriptCommand) {
    guard info.state.loaded else { return }
    resume()
  }

  @objc func handlePauseScriptCommand(_ command: NSScriptCommand) {
    guard info.state.loaded else { return }
    pause()
  }

  @objc func handlePlayPauseScriptCommand(_ command: NSScriptCommand) {
    guard info.state.loaded else { return }
    togglePause(source: "AppleScript")
  }

  @objc func handleStopScriptCommand(_ command: NSScriptCommand) {
    stopAndCloseWindow()
  }

  @objc func handleCloseScriptCommand(_ command: NSScriptCommand) {
    stopAndCloseWindow()
  }

  private func stopAndCloseWindow() {
    // windowWillClose prevents PiP from restoring the source window and stops playback.
    if mainWindow.isWindowLoaded { mainWindow.close() }
    if info.state.active { stop() }
  }

  @objc func handleSeekScriptCommand(_ command: NSScriptCommand) {
    guard let seconds = command.evaluatedArguments?["seconds"] as? Double,
          requireFinite(seconds, number: errAECoercionFail), info.state.loaded else { return }
    seek(relativeSecond: seconds, option: .exact)
  }

  @objc func handleNextFrameScriptCommand(_ command: NSScriptCommand) {
    guard info.state.loaded else { return }
    pause()
    frameStep(backwards: false)
  }

  @objc func handlePreviousFrameScriptCommand(_ command: NSScriptCommand) {
    guard info.state.loaded else { return }
    pause()
    frameStep(backwards: true)
  }

  @objc func handleNextMediaScriptCommand(_ command: NSScriptCommand) {
    guard info.state.loaded else { return }
    navigateInPlaylist(nextMedia: true)
  }

  @objc func handlePreviousMediaScriptCommand(_ command: NSScriptCommand) {
    guard info.state.loaded else { return }
    navigateInPlaylist(nextMedia: false)
  }

  @objc func handleTakeScreenshotScriptCommand(_ command: NSScriptCommand) {
    guard info.state.loaded else { return }
    _ = screenshot()
  }
}

/// A command that controls a player.
///
/// When a script names a player, Cocoa scripting calls that player's handler directly. Otherwise it calls
/// `performDefaultImplementation`, which passes the command to the frontmost player.
class PlayerScriptCommand: NSScriptCommand {

  override func performDefaultImplementation() -> Any? {
    guard let player = PlayerCore.scriptingPlayers.first else {
      failScriptCommand("No player has media open.", number: errAENoSuchObject)
      return nil
    }
    guard let playerDescription = player.classDescription as? NSScriptClassDescription,
          let handler = playerDescription.selector(forCommand: commandDescription) else { return nil }
    _ = player.perform(handler, with: self)
    return nil
  }
}

/// Passes URL events to the handler in `AppDelegate`.
///
/// The sdef declares `open URL`, so once Cocoa scripting loads the sdef, it receives URL events in place of
/// that handler.
class OpenURLScriptCommand: NSScriptCommand {

  override func performDefaultImplementation() -> Any? {
    guard let appleEvent else { return nil }
    AppDelegate.shared.handleURLEvent(event: appleEvent, withReplyEvent: NSAppleEventDescriptor.null())
    return nil
  }
}
