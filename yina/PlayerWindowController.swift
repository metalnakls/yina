//
//  PlayerWindowController.swift
//  yina
//
//  Created by Yuze Jiang on 2/15/20.
//  Copyright © 2020 lhc. All rights reserved.
//

import Cocoa

class PlayerWindowController: NSWindowController, NSWindowDelegate {

  unowned let player: PlayerCore
  private(set) weak var livePlayer: PlayerCore?
  var isRetired: Bool { livePlayer == nil }
  
  var videoView: VideoView {
    fatalError("Subclass must implement")
  }

  var menuActionHandler: MainMenuActionHandler!
  
  var isOntop = false {
    didSet {
      player.mpv.setAsync(MPVOption.Window.ontop, .flag(isOntop))
    }
  }
  var loaded = false
  
  let subsystem: Logger.Subsystem

  init(playerCore: PlayerCore) {
    self.player = playerCore
    self.livePlayer = playerCore
    subsystem = Logger.makeSubsystem("window\(playerCore.playerNumber)", ["macwindow"])
    super.init(window: nil)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  // init(window: nil) has no nib to trigger AppKit's lazy window loading. Keep the
  // same first-access lifecycle for programmatic player windows.
  override var window: NSWindow? {
    get {
      if super.window == nil {
        loadWindow()
        windowDidLoad()
      }
      return super.window
    }
    set {
      super.window = newValue
    }
  }
  
  // Cached user defaults values
  internal lazy var followGlobalSeekTypeWhenAdjustSlider: Bool = Preference.bool(for: .followGlobalSeekTypeWhenAdjustSlider)
  internal lazy var useExactSeek: Preference.SeekOption = Preference.enum(for: .useExactSeek)
  internal lazy var relativeSeekAmount: Int = Preference.integer(for: .relativeSeekAmount)
  internal lazy var volumeScrollAmount: Int = Preference.integer(for: .volumeScrollAmount)
  internal lazy var playbackSpeedScrollAmount: Int = Preference.integer(for: .playbackSpeedScrollAmount)
  internal lazy var singleClickAction: Preference.MouseClickAction = Preference.enum(for: .singleClickAction)
  internal lazy var doubleClickAction: Preference.MouseClickAction = Preference.enum(for: .doubleClickAction)
  internal lazy var horizontalScrollAction: Preference.ScrollAction = Preference.enum(for: .horizontalScrollAction)
  internal lazy var verticalScrollAction: Preference.ScrollAction = Preference.enum(for: .verticalScrollAction)
  
  internal var observedPrefKeys: [Preference.Key] = [
    .enableToneMapping,
    .enableToneMappingTargetPeakOverride,
    .toneMappingTargetPeak,
    .loadIccProfile,
    .toneMappingAlgorithm,
    .toneMappingTargetPeakOverride,
    .themeMaterial,
    .showRemainingTime,
    .alwaysFloatOnTop,
    .useExactSeek,
    .relativeSeekAmount,
    .volumeScrollAmount,
    .playbackSpeedScrollAmount,
    .singleClickAction,
    .doubleClickAction,
    .horizontalScrollAction,
    .verticalScrollAction,
    .playlistShowMetadata,
  ]
  
  override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
    guard !isRetired, let keyPath, let change else { return }
    
    switch keyPath {
    case PK.enableToneMapping.rawValue,
      PK.enableToneMappingTargetPeakOverride.rawValue,
      PK.toneMappingTargetPeak.rawValue,
      PK.loadIccProfile.rawValue,
      PK.toneMappingAlgorithm.rawValue,
      PK.toneMappingTargetPeakOverride.rawValue:
      videoView.refreshEdrMode()
    case PK.themeMaterial.rawValue:
      if let newValue = change[.newKey] as? Int {
        setMaterial(Preference.Theme(rawValue: newValue))
      }
    case PK.showRemainingTime.rawValue:
      if let newValue = change[.newKey] as? Bool {
        rightLabel.mode = newValue ? .remaining : .duration
      }
    case PK.alwaysFloatOnTop.rawValue:
      if let newValue = change[.newKey] as? Bool {
        if player.info.state == .playing {
          setWindowFloatingOnTop(newValue)
        }
      }
    case PK.useExactSeek.rawValue:
      if let newValue = change[.newKey] as? Int {
        useExactSeek = Preference.SeekOption(rawValue: newValue)!
      }
    case PK.relativeSeekAmount.rawValue:
      if let newValue = change[.newKey] as? Int {
        relativeSeekAmount = newValue.clamped(to: 1...5)
      }
    case PK.volumeScrollAmount.rawValue:
      if let newValue = change[.newKey] as? Int {
        volumeScrollAmount = newValue.clamped(to: 1...4)
      }
    case PK.playbackSpeedScrollAmount.rawValue:
      if let newValue = change[.newKey] as? Int {
        playbackSpeedScrollAmount = newValue.clamped(to: 1...4)
      }
    case PK.singleClickAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        singleClickAction = Preference.MouseClickAction(rawValue: newValue)!
      }
    case PK.doubleClickAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        doubleClickAction = Preference.MouseClickAction(rawValue: newValue)!
      }
    default:
      return
    }
  }

  var volumeSlider: NSSlider!
  var muteButton: VolumeButton!
  var playButton: PlaybackButtonHost!
  let oscTimeline = OSCTimelineState()
  var playSlider: PlaySlider!
  var rightLabel: DurationDisplayTextField!
  var leftLabel: DurationDisplayTextField!

  /** Differentiate between single clicks and double clicks. */
  internal var singleClickTimer: Timer?
  internal var mouseExitEnterCount = 0

  // Scroll direction

  /** The direction of current scrolling event. */
  enum ScrollDirection {
    case horizontal
    case vertical
  }

  internal var scrollDirection: ScrollDirection?

  /** We need to pause the video when a user starts seeking by scrolling.
   This property records whether the video is paused initially so we can
   recover the status when scrolling finished. */
  private var isScrollSeeking = false
  
  /** Subclasses should set these value to true if the mouse is in some
   special views (e.g. volume slider, play slider) before calling
   `super.scrollWheel()` and set them back to false after calling
   `super.scrollWheel()`.*/
  internal var seekOverride = false
  internal var volumeOverride = false

  internal var mouseActionDisabledViews: [NSView?] {[]}

  /** This variable is true when the window ready to show but waiting for size from mpv.
   In the `notifyWindowVideoSizeChanged()` call, this variable will be checked and the
   window will be shown if this variable is true.
   */
  internal var pendingShow = false

  // MARK: - Initialization

  override func windowDidLoad() {
    super.windowDidLoad()
    loaded = true
    // Issue #5319 seemed to be triggered by the window not loading. Need to know when the window
    // has loaded to be able to debug such issues.
    log("Player window has been loaded")

    guard let window else { return }
    
    // Insert `menuActionHandler` into the responder chain
    menuActionHandler = MainMenuActionHandler(playerCore: player)
    let responder = window.nextResponder
    window.nextResponder = menuActionHandler
    menuActionHandler.nextResponder = responder
    
    window.initialFirstResponder = nil
    window.titlebarAppearsTransparent = true
    window.titlebarSeparatorStyle = .none
    
    setMaterial(Preference.enum(for: .themeMaterial))
    
    addObserver(to: .default, forName: .yinaMediaTitleChanged, object: player) { [unowned self] _ in
        self.updateTitle()
    }

    playButton = PlaybackButtonHost(rootView: PlaybackButton(controls: player.playbackControls) { [weak self] in
      self?.playButtonAction()
    })
    playButton.translatesAutoresizingMaskIntoConstraints = false
    playButton.sizingOptions = [.intrinsicContentSize]
    playButton.setContentHuggingPriority(.required, for: .horizontal)
    playButton.setContentHuggingPriority(.required, for: .vertical)
    playButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    playButton.setContentCompressionResistancePriority(.required, for: .vertical)

    self.muteButton = VolumeButton(player: player, target: self, action: #selector(muteButtonAction))
    muteButton.size(width: 24, height: 24)

    self.volumeSlider = VolumeSlider()
    volumeSlider.translatesAutoresizingMaskIntoConstraints = false
    volumeSlider.refusesFirstResponder = true
    volumeSlider.controlSize = .mini
    volumeSlider.minValue = PlayerCore.minimumVolume
    volumeSlider.maxValue = PlayerCore.maximumVolume
    volumeSlider.target = self
    volumeSlider.action = #selector(volumeSliderChanges)

    self.playSlider = PlaySlider()
    playSlider.translatesAutoresizingMaskIntoConstraints = false
    playSlider.refusesFirstResponder = true
    playSlider.minValue = 0
    playSlider.maxValue = 100
    playSlider.target = self
    playSlider.action = #selector(playSliderChanges)

    self.leftLabel = DurationDisplayTextField(labelWithString: "-:--:--")
    self.rightLabel = DurationDisplayTextField(labelWithString: "-:--:--")
    [leftLabel, rightLabel].forEach { label in
      label!.translatesAutoresizingMaskIntoConstraints = false
      label!.controlSize = .mini
      label!.setContentHuggingPriority(.init(251), for: .horizontal)
      label!.wantsLayer = true
    }

    leftLabel.mode = .current
    rightLabel.mode = Preference.bool(for: .showRemainingTime) ? .remaining : .duration

    updateVolume()

    observedPrefKeys.forEach { key in
      AppEnvironment.defaults.addObserver(self, forKeyPath: key.rawValue, options: .new, context: nil)
    }

    addObserver(to: .default, forName: .yinaFileLoaded, object: player) { [unowned self] _ in
      self.updateTitle()
    }

    addObserver(to: NSWorkspace.shared.notificationCenter, forName: NSWorkspace.willSleepNotification) { [weak player] _ in
      if Preference.bool(for: .pauseWhenGoesToSleep) {
        player?.pause()
      }
    }

    addObserver(to: .default, forName: NSScreen.colorSpaceDidChangeNotification) { [weak player] _ in
      player?.refreshEdrMode()
    }
  }

  func retireWindow() {
    livePlayer = nil
    if loaded { window?.delegate = nil }
    removeWindowObservers()
  }

  deinit {
    removeWindowObservers()
  }

  private func removeWindowObservers() {
    for (center, token) in notificationObservers {
      center.removeObserver(token)
    }
    notificationObservers.removeAll()
    guard loaded else { return }
    ObjcUtils.silenced {
      for key in self.observedPrefKeys {
        AppEnvironment.defaults.removeObserver(self, forKeyPath: key.rawValue)
      }
    }
    observedPrefKeys.removeAll()
  }

  /// Tokens for block-based notification observers registered through `addObserver(to:forName:object:using:)`.
  /// NotificationCenter keeps the block alive until the token is removed, so the tokens have to be
  /// retained here and torn down in `deinit`. Without this the registrations outlive the controller.
  private var notificationObservers: [(NotificationCenter, NSObjectProtocol)] = []

  internal func addObserver(to notificationCenter: NotificationCenter, forName name: Notification.Name, object: Any? = nil, using block: @escaping (Notification) -> Void) {
    let token = notificationCenter.addObserver(forName: name, object: object, queue: .main) { [weak self] notification in
      guard let self, !self.isRetired else { return }
      block(notification)
    }
    notificationObservers.append((notificationCenter, token))
  }

  internal func setMaterial(_ theme: Preference.Theme?) {
    guard let window, let theme else { return }

    window.appearance = NSAppearance(yinaTheme: theme)
    window.backgroundColor = .black
  }

  // MARK: - Mouse / Trackpad events


  @discardableResult
  func handleKeyBinding(_ keyBinding: KeyMapping) -> Bool {
    if keyBinding.isYINACommand {
      // - YINA command
      if let yinaCommand = YINACommand(rawValue: keyBinding.rawAction) {
        handleYINACommand(yinaCommand)
        return true
      } else {
        log("Unknown yina command \(keyBinding.rawAction)", level: .error)
        return false
      }
    } else {
      // - mpv command
      // Intercept only standalone visibility commands. Compound/custom mpv commands retain
      // their original semantics; menus and Quick Settings use the same PlayerCore entry point.
      let action = keyBinding.action
      if Preference.bool(for: .lockVolumeAt100), action.count >= 2,
         ["add", "set", "multiply", "cycle", "cycle-values"].contains(action[0]),
         action[1] == MPVOption.Audio.volume {
        return true
      }
      if action == ["cycle", MPVOption.Subtitles.subVisibility] {
        player.toggleSubVisibility()
        return true
      }
      if action.count == 3, action[0] == "set", action[1] == MPVOption.Subtitles.subVisibility,
         ["yes", "no"].contains(action[2]) {
        player.toggleSubVisibility(action[2] == "yes")
        return true
      }
      if action == ["cycle", "pause"] {
        player.togglePause(source: "key-binding")
        return true
      }
      if action.count == 3, action[0] == "set", action[1] == "pause",
         ["yes", "no"].contains(action[2]) {
        player.togglePause(action[2] == "yes", source: "key-binding")
        return true
      }
      if action == ["playlist-next"] || action == ["playlist-prev"] {
        player.stepPlaylist(action)
        return true
      }
      if (2...4).contains(action.count), action[0] == "seek", Double(action[1]) != nil {
        player.seekFromInput(action)
        return true
      }
      if action == ["frame-step"] || action == ["frame-back-step"] {
        player.frameStep(backwards: action[0] == "frame-back-step")
        return true
      }
      if SharedPlaybackSync.isTransportCommand(action) {
        player.sharedPlaybackControlChanged()
      }
      let returnValue: Int32
      // execute the command
      switch keyBinding.action.first! {

      case MPVCommand.abLoop.rawValue:
        abLoop()
        returnValue = 0

      case MPVCommand.quit.rawValue:
        // Initiate application termination. AppKit requires this be done from the main thread,
        // however the main dispatch queue must not be used to avoid blocking the queue as per
        // instructions from Apple. YINA must support quitting being initiated by mpv as the user
        // could use mpv's IPC interface to send the quit command directly to mpv. However the
        // shutdown sequence is cleaner when initiated by YINA, so we do not send the quit command
        // to mpv and instead trigger the normal app termination sequence.
        RunLoop.main.perform(inModes: [.common]) {
          NSApp.terminate(nil)
        }
        returnValue = 0

      case MPVCommand.screenshot.rawValue:
        return player.screenshot(fromKeyBinding: keyBinding)

      default:
        returnValue = player.mpv.command(rawString: keyBinding.rawAction)
      }

      if returnValue == 0 {
        return true
      } else {
        log("Return value \(returnValue) when executing key command \(keyBinding.rawAction)", level: .error)
        return false
      }
    }
  }

  func abLoop() {
    player.abLoop()
    syncSlider()
  }

  func syncSlider() {
    let a = player.abLoopA
    playSlider.abLoopA.isHidden = a == 0
    playSlider.abLoopA.doubleValue = secondsToPercent(a)
    let b = player.abLoopB
    playSlider.abLoopB.isHidden = b == 0
    playSlider.abLoopB.doubleValue = secondsToPercent(b)
    playSlider.needsDisplay = true
    oscTimeline.loopA = a == 0 ? nil : secondsToPercent(a)
    oscTimeline.loopB = b == 0 ? nil : secondsToPercent(b)
  }

  /// Returns the percent of the total duration of the video the given position in seconds represents.
  ///
  /// The percentage returned must be considered an estimate that could change. The duration of the video is obtained from the
  /// [mpv](https://mpv.io/manual/stable/) `duration` property. The documentation for this property cautions that mpv
  /// is not always able to determine the duration and when it does return a duration it may be an estimate. If the duration is unknown
  /// this method will fallback to using the current playback position, if that is known. Otherwise this method will return zero.
  /// - Parameter seconds: Position in the video as seconds from start.
  /// - Returns: The percent of the video the given position represents.
  private func secondsToPercent(_ seconds: Double) -> Double {
    if let duration = player.info.videoDuration?.second {
      return duration == 0 ? 0 : seconds / duration * 100
    } else if let position = player.info.videoPosition?.second {
      return position == 0 ? 0 : seconds / position * 100
    } else {
      return 0
    }
  }

  override func keyDown(with event: NSEvent) {
    let keyCode = KeyCodeHelper.mpvKeyCode(from: event)
    let normalizedKeyCode = KeyCodeHelper.normalizeMpv(keyCode)
    
    PluginInputManager.handle(
      input: normalizedKeyCode, event: .keyDown, player: player,
      arguments: keyEventArgs(event), handler: {
      if let kb = PlayerCore.keyBindings[normalizedKeyCode] {
        if kb.isTemporarilyDisabledMuteShortcut { return true }
        self.handleKeyBinding(kb)
        return true
      }
      return false
    }, defaultHandler: {
      super.keyDown(with: event)
    })
  }
  
  override func keyUp(with event: NSEvent) {
    let keyCode = KeyCodeHelper.mpvKeyCode(from: event)
    let normalizedKeyCode = KeyCodeHelper.normalizeMpv(keyCode)
    
    PluginInputManager.handle(
      input: normalizedKeyCode, event: .keyUp, player: player,
      arguments: keyEventArgs(event)
    )
  }
  
  
  override func mouseDown(with event: NSEvent) {
    PluginInputManager.handle(
      input: PluginInputManager.Input.mouse, event: .mouseDown,
      player: player, arguments: mouseEventArgs(event)
    )
    // we don't call super here because before adding the plugin system,
    // MainWindowController didn't call super at all
  }

  override func mouseUp(with event: NSEvent) {
    guard !event.inAnyOf(mouseActionDisabledViews) else { return }

    PluginInputManager.handle(
      input: PluginInputManager.Input.mouse, event: .mouseUp, player: player,
      arguments: mouseEventArgs(event), defaultHandler: { [self] in
      // default handler
      if event.clickCount == 1 {
        if doubleClickAction == .none {
          performMouseAction(singleClickAction)
        } else {
          singleClickTimer = Timer.scheduledTimer(timeInterval: NSEvent.doubleClickInterval, target: self, selector: #selector(performMouseActionLater), userInfo: singleClickAction, repeats: false)
          mouseExitEnterCount = 0
        }
      } else if event.clickCount == 2 {
        if let timer = singleClickTimer {
          timer.invalidate()
          singleClickTimer = nil
        }
        performMouseAction(doubleClickAction)
      }
    })
  }

  /// This method is provided soly for invoking plugin input handlers.
  func informPluginMouseDragged(with event: NSEvent) {
    PluginInputManager.handle(
      input: PluginInputManager.Input.mouse, event: .mouseDrag, player: player,
      arguments: mouseEventArgs(event)
    )
  }

  override func rightMouseDown(with event: NSEvent) {
    PluginInputManager.handle(
      input: PluginInputManager.Input.rightMouse, event: .mouseDown,
      player: player, arguments: mouseEventArgs(event)
    )
  }

  override func rightMouseUp(with event: NSEvent) {
    guard !event.inAnyOf(mouseActionDisabledViews) else { return }

    PluginInputManager.handle(
      input: PluginInputManager.Input.rightMouse, event: .mouseUp, player: player,
      arguments: mouseEventArgs(event), defaultHandler: {
      self.performMouseAction(Preference.enum(for: .rightClickAction))
    })
  }

  override func otherMouseUp(with event: NSEvent) {
    guard !event.inAnyOf(mouseActionDisabledViews) else { return }
    
    PluginInputManager.handle(
      input: PluginInputManager.Input.otherMouse, event: .mouseUp, player: player,
      arguments: mouseEventArgs(event), defaultHandler: {
      if event.type == .otherMouseUp {
        self.performMouseAction(Preference.enum(for: .middleClickAction))
      } else {
        super.otherMouseUp(with: event)
      }
    })
  }

  internal func performMouseAction(_ action: Preference.MouseClickAction) {
    switch action {
    case .pause:
      player.togglePause(source: "video-click")
    default:
      break
    }
  }
  
  override func scrollWheel(with event: NSEvent) {
    guard event.modifierFlags.contains(.command) else {
      if isScrollSeeking {
        isScrollSeeking = false
        player.setScrubbing(.scroll, active: false)
      }
      scrollDirection = nil
      return
    }
    let isMouse = event.phase.isEmpty
    let isTrackpadBegan = event.phase.contains(.began)
    let isTrackpadEnd = event.phase.contains(.ended)

    // determine direction

    if isMouse || isTrackpadBegan {
      if event.scrollingDeltaX != 0 {
        scrollDirection = .horizontal
      } else if event.scrollingDeltaY != 0 {
        scrollDirection = .vertical
      }
    } else if isTrackpadEnd {
      scrollDirection = nil
    }

    let scrollAction: Preference.ScrollAction
    if seekOverride {
      scrollAction = .seek
    } else if volumeOverride {
      scrollAction = .volume
    } else {
      scrollAction = scrollDirection == .horizontal ? horizontalScrollAction : verticalScrollAction
    }

    if scrollAction == .seek && isTrackpadBegan {
      isScrollSeeking = true
      player.setScrubbing(.scroll, active: true)
    }

    defer {
      if isTrackpadEnd && isScrollSeeking {
        isScrollSeeking = false
        player.setScrubbing(.scroll, active: false)
      }
    }

    // handle the delta value

    let isPrecise = event.hasPreciseScrollingDeltas
    let isNatural = event.isDirectionInvertedFromDevice

    var deltaX = isPrecise ? Double(event.scrollingDeltaX) : event.scrollingDeltaX.unifiedDouble
    var deltaY = isPrecise ? Double(event.scrollingDeltaY) : event.scrollingDeltaY.unifiedDouble * 2

    if isNatural {
      deltaY = -deltaY
    } else {
      deltaX = -deltaX
    }

    let delta = scrollDirection == .horizontal ? deltaX : deltaY

    // perform action
    
    switch scrollAction {
    case .seek:
      let seekAmount = (isMouse ? AppData.seekAmountMapMouse : AppData.seekAmountMap)[relativeSeekAmount] * delta
      player.seek(relativeSecond: seekAmount, option: useExactSeek)
    case .volume:
      // don't use precised delta for mouse
      let newVolume = player.info.volume + (isMouse ? delta : AppData.volumeMap[volumeScrollAmount] * delta)
      player.setVolume(newVolume)
      volumeSlider.doubleValue = player.info.volume
    case .playbackSpeed:
      let min = 0.05
      let max = 4.0
      let newSpeed = round(1000 * (player.info.playSpeed + (player.info.playSpeed * AppData.playbackSpeedMap[playbackSpeedScrollAmount] * delta)).clamped(to: min...max)) / 1000
      player.setSpeed(newSpeed)
    default:
      break
    }
  }

  /**
   Being called to perform single click action after timeout.

   - SeeAlso:
   mouseUp(with:)
   */
  @objc internal func performMouseActionLater(_ timer: Timer) {
    guard let action = timer.userInfo as? Preference.MouseClickAction else { return }
    if mouseExitEnterCount >= 2 && action == .hideOSC {
      // the counter being greater than or equal to 2 means that the mouse re-entered the window
      // `showUI()` must be called due to the movement in the window, thus `hideOSC` action should be cancelled
      return
    }
    performMouseAction(action)
  }
  
  // MARK: - Window delegate: Activeness status

  func windowDidBecomeMain(_ notification: Notification) {
    PlayerCore.lastActive = player
    NowPlayingInfoManager.shared.updateInfo(withTitle: true)
    AppDelegate.shared.menuController?.updatePluginMenu()

    NotificationCenter.default.post(name: .yinaMainWindowChanged, object: true)
  }

  /// The window changed its occlusion state.
  ///
  /// If the entire window is now occluded then no action is needed. But if the window has become visible then the view may need to
  /// be drawn.
  /// - Note: The window [isVisible](https://developer.apple.com/documentation/appkit/nswindow/isvisible)
  ///     property is intentionally not used. That property is `true` even when the window is fully obscured. Instead the
  ///     [occlusionState](https://developer.apple.com/documentation/appkit/nswindow/occlusionstate-swift.property)
  ///     property is used as it will not indicate the window is visible when it is obscured by other windows.
  func windowDidChangeOcclusionState(_ notification: Notification) {
    guard let window, window.occlusionState.contains(.visible) else { return }
    forceDraw("window became visible")
  }

  func windowDidResignMain(_ notification: Notification) {
    NotificationCenter.default.post(name: .yinaMainWindowChanged, object: false)
  }

  func windowDidChangeScreen(_ notification: Notification) {
    guard !isRetired else { return }
    videoView.updateDisplayLink()
  }

  // MARK: - UI

  func setupUI() {
    player.syncUI([.time, .playbackState, .volume])
  }

  @objc
  func updateTitle() {
    fatalError("Must implement in the subclass")
  }
  
  func updateVolume() {
    volumeSlider.doubleValue = player.info.volume
    muteButton.update()
  }
  
  func updatePlayTime(withDuration: Bool, andProgressBar: Bool) {
    // YINA listens for changes to mpv properties such as chapter that can occur during file loading
    // resulting in this function being called before mpv has set its position and duration
    // properties. Confirm the window and file have been loaded.
    guard loaded, player.info.state.loaded else { return }
    // The mpv documentation for the duration property indicates mpv is not always able to determine
    // the video duration in which case the property is not available.
    guard let duration = player.info.videoDuration else {
      log("Video duration not available", level: .warning)
      return
    }
    guard let pos = player.info.videoPosition else {
      log("Video position not available", level: .warning)
      return
    }
    guard let remaining = player.info.videoRemaining else {
      log("Video remaining not available", level: .warning)
      return
    }
    let frameRate = player.info.currentTrack(.video)?.demuxFps
    [leftLabel, rightLabel].forEach { $0.updateText(with: duration, given: pos, and: remaining, frameRate: frameRate) }
    let hasFrameRate = (frameRate ?? 0) > 0
    if oscTimeline.hasFrameRate != hasFrameRate { oscTimeline.hasFrameRate = hasFrameRate }
    if oscTimeline.elapsed != leftLabel.stringValue { oscTimeline.elapsed = leftLabel.stringValue }
    if oscTimeline.remaining != rightLabel.stringValue { oscTimeline.remaining = rightLabel.stringValue }
    let chapters = Preference.bool(for: .showChapterPos) && duration.second > 0
      ? player.info.chapters.dropFirst().map { $0.time.second / duration.second }.filter { $0 > 0 && $0 < 1 } : []
    if oscTimeline.chapters != chapters { oscTimeline.chapters = chapters }
    if andProgressBar && !playSlider.isTrackingPlaybackThumb && !oscTimeline.editing {
      let percentage = duration.second > 0 ? (pos.second / duration.second) * 100 : 0
      playSlider.doubleValue = percentage
      oscTimeline.percent = min(max(percentage, 0), 100)
    }
  }
  
  /** This method will not set `isOntop`! */
  func setWindowFloatingOnTop(_ onTop: Bool, updateOnTopStatus: Bool = true) {
    guard let window else { return }
    window.level = onTop ? .yinaFloating : .normal
    if (updateOnTopStatus) {
      self.isOntop = onTop
    }
  }

  func handleVideoSizeChange() {
    fatalError("Must implement in the subclass")
  }

  /// Force a draw, if needed.
  ///
  /// If a video is actively being played then there is no need to force a draw as the view is actively being drawn. Otherwise the view
  /// must be drawn. Video tracks can be images or cover art. Even when there isn't a video track drawing sometimes must be forced
  /// to clear a previous image, such as when an audio only file is played in the main window after it was used to play a video.
  /// - Parameters:
  ///   - reason: Reason for forcing drawing.
  ///   - always: Draw even when playback is in progress and there isn't a video track. Used to clear any previous image.
  func forceDraw(_ reason: String, always: Bool = false) {
    guard player.info.state.active else { return }
    if !always {
      let notVideo = player.info.currentTrack(.video)?.isImage ?? true
      guard player.info.state == .paused || notVideo else { return }
    }
    log("Forcing drawing, \(reason)")
    videoView.videoLayer.update(force: true)
  }

  // MARK: - IBActions

  @IBAction func volumeSliderChanges(_ sender: NSSlider) {
    let value = sender.doubleValue
    if value > PlayerCore.minimumVolume && value < PlayerCore.minimumVolume + 1 {
      NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
    }
    player.setVolume(value)
    sender.doubleValue = player.info.volume
  }

  func playButtonAction() {
    player.togglePause(source: "play-button")
  }

  @IBAction func muteButtonAction(_ sender: NSButton) {
    player.toggleMute()
  }

  @IBAction func playSliderChanges(_ sender: NSSlider) {
    guard player.info.state.active else { return }
    let percentage = 100 * sender.doubleValue / sender.maxValue
    player.seek(percent: percentage, forceExact: !followGlobalSeekTypeWhenAdjustSlider)
  }

  internal func handleYINACommand(_ cmd: YINACommand) {
    switch cmd {
    case .openFile:
      AppDelegate.shared.openFile(self)
    case .openURL:
      AppDelegate.shared.openURL(self)
    case .deleteCurrentFile:
      menuActionHandler.menuDeleteCurrentFile(.dummy)
    case .deleteCurrentFileHard:
      menuActionHandler.menuDeleteCurrentFileHard(.dummy)
    default:
      break
    }
  }

  // MARK: - Utils

  func log(_ message: @autoclosure () -> String, level: Logger.Level = .debug) {
    Logger.log(message, level: level, subsystem: subsystem)
  }
}


fileprivate func mouseEventArgs(_ event: NSEvent) -> [[String: Any]] {
  return [[
    "x": event.locationInWindow.x,
    "y": event.locationInWindow.y,
    "clickCount": event.clickCount,
    "pressure": event.pressure
  ] as [String : Any]]
}

fileprivate func keyEventArgs(_ event: NSEvent) -> [[String: Any]] {
  return [[
    "x": event.locationInWindow.x,
    "y": event.locationInWindow.y,
    "isRepeat": event.isARepeat
  ] as [String : Any]]
}
