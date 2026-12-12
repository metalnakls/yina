//
//  PlayerCore.swift
//  yina
//
//  Created by lhc on 8/7/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa
import os.log

/// Main-thread checkpoint policy, independent of whether playback controls are visible.
/// Tokens prevent a reply for the previous file from changing the current file's policy.
struct PlaybackPositionCheckpoint {
  static let interval: TimeInterval = 10
  private(set) var generation: UInt64 = 0
  private(set) var failures = 0
  private var lastPosition: Double?
  private var lastRequestAt: TimeInterval?
  private var inFlight = false
  private var forcePending = false
  private var completed = false

  mutating func reset() {
    generation &+= 1
    failures = 0
    lastPosition = nil
    lastRequestAt = nil
    inFlight = false
    forcePending = false
    completed = false
  }

  mutating func begin(position: Double, now: TimeInterval, force: Bool) -> UInt64? {
    guard position.isFinite, position >= 0 else { return nil }
    if completed { reset() }
    if inFlight {
      forcePending = forcePending || force
      return nil
    }
    guard force || lastPosition != position,
          force || (lastRequestAt.map({ now - $0 >= Self.interval }) ?? true) else { return nil }
    lastPosition = position
    lastRequestAt = now
    inFlight = true
    return generation
  }

  mutating func finish(token: UInt64, success: Bool) -> Bool {
    guard token == generation else { return false }
    inFlight = false
    if success {
      failures = 0
    } else {
      failures += 1
      lastPosition = nil
    }
    let pending = forcePending
    forcePending = false
    return pending
  }

  mutating func finishMedia() -> Bool {
    guard !completed else { return false }
    reset()
    completed = true
    return true
  }
}

/// Main-thread recovery state. A connection failure must not become a completed video.
struct RemotePlaybackRecovery {
  struct Target {
    let url: URL
    let position: Double
    let playlistEntryID: Int64
    let tracks: [String: Int]
  }

  private(set) var generation: UInt64 = 0
  private(set) var target: Target?
  private(set) var retrying = false
  private var observedURL: URL?
  private var position: Double = 0
  private var duration: Double?

  var waiting: Bool { target != nil }

  mutating func record(url: URL, position: Double?, duration: Double?, eof: Bool) {
    guard !waiting else { return }
    if observedURL != url {
      observedURL = url
      self.position = 0
      self.duration = nil
    }
    if let duration, duration.isFinite, duration > 0 { self.duration = duration }
    // eof-reached causes the UI to display duration. Retain the last real position.
    if !eof, let position, position.isFinite, position >= 0 { self.position = position }
  }

  mutating func begin(url: URL, remote: Bool, failed: Bool, completed: Bool,
                      playlistEntryID: Int64, tracks: [String: Int]) -> Bool {
    guard remote else { return false }
    let prematureEOF = completed && observedURL == url &&
      duration.map { $0 - position > 2 } == true
    guard failed || prematureEOF else { return false }
    if let target, target.url != url { return false }
    if target == nil {
      target = Target(url: url, position: observedURL == url ? position : 0,
                      playlistEntryID: playlistEntryID, tracks: tracks)
    }
    generation &+= 1
    retrying = false
    return true
  }

  mutating func beginRetry() -> UInt64? {
    guard waiting, !retrying else { return nil }
    generation &+= 1
    retrying = true
    return generation
  }

  mutating func cancel() {
    generation &+= 1
    target = nil
    retrying = false
    observedURL = nil
    position = 0
    duration = nil
  }
}

/// Delay the spinner for fast resumes, then keep it until the playback clock moves.
struct PlaybackResumeWait {
  static let indicatorDelay: TimeInterval = 0.25
  private var startedAt: TimeInterval?
  private var position: Double?

  var pending: Bool { startedAt != nil }
  func visible(now: TimeInterval) -> Bool {
    startedAt.map { now - $0 >= Self.indicatorDelay } ?? false
  }
  mutating func begin(position: Double?, now: TimeInterval) {
    self.position = position
    startedAt = now
  }
  mutating func observe(position: Double?, playing: Bool) -> Bool {
    guard pending, playing, let position, position.isFinite else { return false }
    guard let previous = self.position else { self.position = position; return false }
    guard abs(position - previous) > 0.01 else { return false }
    cancel()
    return true
  }
  mutating func cancel() { startedAt = nil; position = nil }
}

class PlayerCore: NSObject {
  static let minimumVolume = 100.0
  static let maximumVolume = 400.0
  private static let shortFileLoopThreshold = 10 * 60.0

  private lazy var subtitleDissolve = SubtitleDissolve(mpv: mpv)

  func finishSubtitleDissolve() { subtitleDissolve.finish() }

  /// Minimum value to set a mpv loop point to.
  ///
  /// Setting a loop point to zero disables looping, so when loop points are being adjusted YINA must insure the mpv property is not
  /// set to zero. However using `Double.leastNonzeroMagnitude` as the minimum value did not work because mpv truncates
  /// the value when storing the A-B loop points in the watch later file. As a result the state of the A-B loop feature is not properly
  /// restored when the movies is played again. Using the following value as the minimum for loop points avoids this issue.
  static private let minLoopPointTime = 0.000001

  // MARK: - Multiple instances

  static let first: PlayerCore = createPlayerCore()

  static private weak var _lastActive: PlayerCore?

  /// - Important: Code referencing this property **must** be run on the main thread as getting the value of this property _may_
  ///              result in a reference the `active` property and that requires use of the main thread.
  static var lastActive: PlayerCore {
    get {
      return _lastActive ?? active
    }
    set {
      _lastActive = newValue
    }
  }

  /// - Important: Code referencing this property **must** be run on the main thread because it references
  ///              [NSApplication.mainWindow`](https://developer.apple.com/documentation/appkit/nsapplication/1428723-mainwindow)
  static var active: PlayerCore {
    if let wc = NSApp.mainWindow?.windowController as? PlayerWindowController {
      return wc.player
    } else {
      return first
    }
  }

  static var newPlayerCore: PlayerCore {
    return findIdlePlayerCore() ?? createPlayerCore()
  }

  static var activeOrNew: PlayerCore {
    if playerCores.isEmpty {
      return first
    }
    if Preference.bool(for: .alwaysOpenInNewWindow) {
      return newPlayerCore
    } else {
      return active
    }
  }

  static var nonIdle: [PlayerCore] {
    return playerCores.filter { $0.info.state != .idle }
  }

  static var playerCores: [PlayerCore] = []
  static private var playerCoreCounter = 0
  private var idleRetirement: DispatchWorkItem?
  private var isRetiring = false

  private func scheduleIdleRetirement() {
    idleRetirement?.cancel()
    guard self !== Self.first else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.info.state == .idle, !self.backgroundTaskInUse,
            !self.mediaPreparationPending, self.pendingUrl == nil,
            (!self.currentController.loaded || self.currentController.window?.isVisible != true) else { return }
      self.isRetiring = true
      self.shutdown()
    }
    idleRetirement = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
  }

  static private func findIdlePlayerCore() -> PlayerCore? {
    playerCores.first { $0.info.state == .idle && !$0.backgroundTaskInUse && !$0.mediaPreparationPending }
  }

  static private func createPlayerCore() -> PlayerCore {
#if DEBUG
    let startedAt = CACurrentMediaTime()
#endif
    let pc = PlayerCore()
    pc.label = "\(playerCoreCounter)"
    playerCores.append(pc)
    pc.startMPV()
    pc.loadPlugins()
#if DEBUG
    os_log("player=%{public}d stage=core ready elapsed_ms=%{public}.1f",
           log: mediaOpeningLog, type: .default,
           pc.playerNumber, (CACurrentMediaTime() - startedAt) * 1000)
#endif
    playerCoreCounter += 1
    return pc
  }

  static func activeOrNewForMenuAction(isAlternative: Bool) -> PlayerCore {
    let useNew = Preference.bool(for: .alwaysOpenInNewWindow) != isAlternative
    return useNew ? newPlayerCore : active
  }

  /**
   Opens the URLs in the right window or windows, depending on user settings.

   - Returns: `nil` if no further action is needed, like opened a BD Folder; otherwise the
   count of playable files.
   */
  @discardableResult
  static func openURLs(_ urls: [URL]) -> Int? {
    let openInCurrentWindow = !Preference.bool(for: .alwaysOpenInNewWindow)
    if openInCurrentWindow {
      // open all urls in the active window if any (or, all in one new window)
      return activeOrNew.openURLs(urls)
    } else if
      urls.count > 1,
      Preference.bool(for: .groupSimultaneousOpensInPlaylist)
    {
      // create new window, open all urls in that window
      // this purposefully ignores `allowDuplicatePlayers`
      return newPlayerCore.openURLs(urls)
    } else {
      // open each url in its own new window. accumulate the return values
      return urls.reduce(nil) { currentReturnValue, url in
        // skip if url is already open in some player
        if !Preference.bool(for: .allowDuplicatePlayers) {
          let activePlayerCores = playerCores.filter { $0.info.state != .idle }
          let relevantActivePlayerCore = activePlayerCores.first { $0.info.currentURL == url }

          if let relevantActivePlayerCore {
            relevantActivePlayerCore.currentController.window?.makeKeyAndOrderFront(nil)
            return currentReturnValue
          }
        }

        // open url, combine open result into return value
        let openResult = newPlayerCore.openURLs([url])

        return
          if let openResult {
            (currentReturnValue ?? 0) + openResult
          } else {
            currentReturnValue
          }
      }
    }
  }

  // MARK: - Fields

  private var observers: [NSObjectProtocol] = []

  lazy var subsystem = Logger.makeSubsystem("player\(label!)", ["play.circle"])

  func log(_ message: @autoclosure () -> String, level: Logger.Level = .debug) {
    Logger.log(message, level: level, subsystem: subsystem)
  }

  var label: String!
  var isManagedByPlugin = false
  private var lastPairedAudioID: Int?
  private var explicitlySelectedSubtitleID: Int?
  private var pendingAutomaticSubtitleID: Int?
  var userLabel: String?
  var disableUI = false
  var disableWindowAnimation = false

  /// A dispatch queue for auto load feature.
  let backgroundQueue: DispatchQueue
  let playlistQueue: DispatchQueue
  let thumbnailQueue: DispatchQueue

  /**
   This ticket will be increased each time before a new task being submitted to `backgroundQueue`.

   Each task holds a copy of ticket value at creation, so that a previous task will perceive and
   quit early if new tasks is awaiting.

   **See also**:

   `autoLoadFilesInCurrentFolder(ticket:)`
   */
  @Atomic var backgroundQueueTicket = 0

  enum TicketExpiredError: Error {
    case ticketExpired
  }

  private var outstandingBackgroundTasks = 0
  private var backgroundTaskInUse: Bool { outstandingBackgroundTasks > 0 }

  var initialWindow: InitialWindowController!

  var mainWindow: MainWindowController!

  var currentController: PlayerWindowController {
    return mainWindow
  }

  var currentWindow: NSWindow? {
    currentController.window
  }

  var mpv: MPVController!

  var receivedEndFileWhileLoading: Bool = false

  var plugins: [JavascriptPluginInstance] = []
  private var pluginMap: [String: JavascriptPluginInstance] = [:]
  var events = EventController()

  lazy var ffmpegController: FFmpegController = {
    let controller = FFmpegController()
    controller.delegate = self
    return controller
  }()

  lazy var info: PlaybackInfo = PlaybackInfo(self)

  var syncUITimer: Timer?
  @MainActor lazy var sharedShow: SharedShowSession? =
    AppEnvironment.sharedShowEnabled ? SharedShowSession(player: self) : nil

  func sharedPlaybackControlChanged(_ intent: SharedShowSession.ControlIntent = .other) {
    guard AppEnvironment.sharedShowEnabled else { return }
    if Thread.isMainThread {
      MainActor.assumeIsolated { sharedShow?.localControlChanged(intent) }
    } else {
      DispatchQueue.main.async { [weak self] in self?.sharedShow?.localControlChanged(intent) }
    }
  }

  func sharedShowLocalMediaChangeRequested() {
    guard AppEnvironment.sharedShowEnabled else { return }
    if Thread.isMainThread {
      MainActor.assumeIsolated { sharedShow?.localMediaChangeRequested() }
    } else {
      DispatchQueue.main.async { [weak self] in self?.sharedShow?.localMediaChangeRequested() }
    }
  }

  func refreshSharedShowReadiness(generation: UInt64) {
    guard AppEnvironment.sharedShowEnabled, info.state.active else { return }
    let identity = transport.media
    mpv.getPropertiesAsync([MPVProperty.timePos, MPVProperty.pausedForCache,
                            MPVOption.PlaybackControl.pause]) { [weak self] values in
      guard let self, self.transport.media == identity else { return }
      MainActor.assumeIsolated {
        self.sharedShow?.playbackObservation(position: values[MPVProperty.timePos] as? Double,
          observedAt: ProcessInfo.processInfo.systemUptime,
          cachePaused: values[MPVProperty.pausedForCache] as? Bool ?? true,
          seeking: self.info.isSeeking, barrierGeneration: generation,
          enginePaused: values[MPVOption.PlaybackControl.pause] as? Bool)
      }
    }
  }

  var displayOSD: Bool = true


  private static let subtitleTimingQueue = DispatchQueue(label: "yina.subtitle-timing", qos: .utility)
  private static let subtitleTimingStore = SubtitleTimingStore(root: Utility.appSupportDirUrl.appendingPathComponent("SubtitleTiming", isDirectory: true))
  private var subtitleTimingSession = SubtitleTimingSession()

  private func subtitleTimingContext(forPrimary: Bool) -> SubtitleTimingContext? {
    guard let media = info.currentURL,
          let track = info.currentTrack(forPrimary ? .sub : .secondSub), track.id > 0 else { return nil }
    let identity: SubtitleTimingTrack
    if let path = track.externalFilename { identity = .external(URL(fileURLWithPath: path)) }
    else { identity = .embedded(track.srcId ?? track.id) }
    return SubtitleTimingContext(media: media, track: identity)
  }

  private func saveSubtitleTiming(_ delay: Double, request: SubtitleTimingSession.Request) {
    Self.subtitleTimingQueue.async {
      do { try Self.subtitleTimingStore.save(delay, for: request.context) }
      catch { Logger.log("Could not save subtitle timing: \(error.localizedDescription)", level: .error) }
    }
  }

  private func confirmSubtitleTiming(_ delay: Double, request: SubtitleTimingSession.Request, option: String) {
    mpv.getPropertiesAsync([option]) { [weak self] values in
      guard let self, let actual = values[option] as? Double, actual == delay else { return }
      self.subtitleTimingSession.confirm(actual, request: request)
    }
  }

  private func restoreSubtitleTiming(forPrimary: Bool) {
    let slot: SubtitleTimingSession.Slot = forPrimary ? .primary : .secondary
    let context = subtitleTimingContext(forPrimary: forPrimary)
    guard subtitleTimingSession.selection(slot) != context else { return }
    let request = subtitleTimingSession.select(context, slot: slot)
    let option = forPrimary ? MPVOption.Subtitles.subDelay : MPVOption.Subtitles.secondarySubDelay
    mpv.asyncClient.discardLatest([option])
    guard let request else {
      mpv.setAsync(option, .double(0))
      return
    }
    Self.subtitleTimingQueue.async { [weak self] in
      let delay = Self.subtitleTimingStore.load(request.context) ?? 0
      DispatchQueue.main.async {
        guard let self, self.info.state.active,
              self.subtitleTimingSession.prepareRestore(delay, request: request) else { return }
        if forPrimary { self.info.subDelay = delay } else { self.info.secondarySubDelay = delay }
        self.postNotification(.yinaSubDelayChanged)
        self.mpv.asyncClient.set(option, .double(delay)) { [weak self] error in
          guard error >= 0 else { return }
          self?.confirmSubtitleTiming(delay, request: request, option: option)
        }
      }
    }
  }

  var isSearchingOnlineSubtitle = false
  private lazy var onlineSubtitleWindow = OnlineSubtitleWindowController()

  func showOnlineSubtitleMessage(_ message: SubtitleSearchMessage, accessoryView: NSView? = nil,
                                chooser: SubChooseViewController? = nil) {
    DispatchQueue.main.async { [self] in
      onlineSubtitleWindow.present(message, accessoryView: accessoryView,
                                   chooser: chooser)
    }
  }

  func hideOnlineSubtitleWindow() {
    DispatchQueue.main.async { [self] in onlineSubtitleWindow.dismiss() }
  }

  func showOnlineSubtitleWindow() {
    onlineSubtitleWindow.showWindow(nil)
    onlineSubtitleWindow.window?.makeKeyAndOrderFront(nil)
  }

  private var loopModeBeforeShortFileAutoLoop: LoopMode?
  private var keepCurrentFileWindowed = false
  private var presentedPreparation: UInt64?
  private var requestedOpeningFullscreen = false

  private func presentOpeningWindow(_ url: URL) {
    guard !mainWindow.hasPendingPiPEntry, mainWindow.pipStatus == .notInPIP else { return }
    mainWindow.window?.title = Preference.bool(for: .showExtensions)
      ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
    if mainWindow.window?.isVisible != true { mainWindow.showWindow(self) }
#if DEBUG
    recordMediaOpeningStage("window shown")
#endif
    publishPlaybackActivity()
    mainWindow.pendingShow = false
    requestedOpeningFullscreen = Preference.bool(for: .fullScreenWhenOpen)
    if requestedOpeningFullscreen, case .windowed = mainWindow.fsState {
      mainWindow.toggleWindowFullScreen()
    }
  }

  /// For supporting mpv `--shuffle` arg, to shuffle playlist when launching from command line
  @Atomic private var shufflePending = false

  // test seeking
  var triedUsingExactSeekForCurrentFile: Bool = false
  var useExactSeekForCurrentFile: Bool = true

  private var abLoopAValue: Double = 0
  private var abLoopBValue: Double = 0
  private var abLoopCount: String?

  private static func optionString(_ value: Any?) -> String? {
    if let string = value as? String { return string }
    if let int = value as? Int64 { return String(int) }
    return nil
  }

  private static func optionDouble(_ value: Any?) -> Double {
    if let double = value as? Double { return double }
    if let int = value as? Int64 { return Double(int) }
    return (value as? String).flatMap(Double.init) ?? 0
  }

  func abLoopPropertyChanged(_ name: String, value: String?) {
    switch name {
    case MPVOption.PlaybackControl.abLoopA: abLoopAValue = Self.optionDouble(value)
    case MPVOption.PlaybackControl.abLoopB: abLoopBValue = Self.optionDouble(value)
    default: abLoopCount = value
    }
    syncAbLoop()
  }

  /// The A loop point established by the [mpv](https://mpv.io/manual/stable/) A-B loop command.
  var abLoopA: Double {
    /// Returns the value of the A loop point, a timestamp in seconds if set, otherwise returns zero.
    /// - Note: The value of the A loop point is not required by mpv to be before the B loop point.
    /// - Returns:value of the mpv option `ab-loop-a`
    get { abLoopAValue }
    /// Sets the value of the A loop point as an absolute timestamp in seconds.
    ///
    /// The loop points of the mpv A-B loop command can be adjusted at runtime. This method updates the A loop point. Setting a
    /// loop point to zero disables looping, so this method will adjust the value so it is not equal to zero in order to require use of the
    /// A-B command to disable looping.
    /// - Precondition: The A loop point must have already been established using the A-B loop command otherwise the attempt
    ///     to change the loop point will be ignored.
    /// - Note: The value of the A loop point is not required by mpv to be before the B loop point.
    set {
      guard info.abLoopStatus == .aSet || info.abLoopStatus == .bSet else { return }
      mpv.setAsync(MPVOption.PlaybackControl.abLoopA,
                   .double(max(Self.minLoopPointTime, newValue)), coalescing: true)
    }
  }

  /// The B loop point established by the [mpv](https://mpv.io/manual/stable/) A-B loop command.
  var abLoopB: Double {
    /// Returns the value of the B loop point, a timestamp in seconds if set, otherwise returns zero.
    /// - Note: The value of the B loop point is not required by mpv to be after the A loop point.
    /// - Returns:value of the mpv option `ab-loop-b`
    get { abLoopBValue }
    /// Sets the value of the B loop point as an absolute timestamp in seconds.
    ///
    /// The loop points of the mpv A-B loop command can be adjusted at runtime. This method updates the B loop point. Setting a
    /// loop point to zero disables looping, so this method will adjust the value so it is not equal to zero in order to require use of the
    /// A-B command to disable looping.
    /// - Precondition: The B loop point must have already been established using the A-B loop command otherwise the attempt
    ///     to change the loop point will be ignored.
    /// - Note: The value of the B loop point is not required by mpv to be after the A loop point.
    set {
      guard info.abLoopStatus == .bSet else { return }
      mpv.setAsync(MPVOption.PlaybackControl.abLoopB,
                   .double(max(Self.minLoopPointTime, newValue)), coalescing: true)
    }
  }

  var isABLoopActive: Bool {
    abLoopA != 0 && abLoopB != 0 && abLoopCount != "0"
  }

  /// Whether to only use the URL's filename when calculating the mpv
  /// [Watch Later](https://mpv.io/manual/stable/#watch-later) MD5 sum.
  ///
  /// This supports the mpv
  /// [ignore-path-in-watch-later-config](https://mpv.io/manual/stable/#options-ignore-path-in-watch-later-config)
  /// option. As this option is only used by advanced users there is intentionally no support in YINA's UI for this option. This is also an
  /// option that you would set and not change as changing it means existing watch later files will no longer be found. For this reason
  /// YINA does not support dynamic changes to this option. The value of this option is obtained and cached. Setting this option
  /// requires YINA to be restarted.
  @Atomic private var ignorePathInWatchLaterConfig: Bool?
  private var cachedGeometry: GeometryDef?

  /// Whether to auto load files when opening the URL given in `pendingUrl`.
  private var pendingAutoLoad = false

  /// URL to open once an outstanding mpv stop command completes.
  private var pendingUrl: URL?
  private var pendingKnownRemoteFile: Bool?
  private var renamedResume: (url: URL, position: Double)?

  /// Media waiting for the initial player window to finish creating its render context
  /// and controls. Loading starts after that setup so callbacks see initialized views.

#if DEBUG
  private static let mediaOpeningLog = OSLog(subsystem: "tsmc.yina", category: "MediaOpening")
  private var mediaOpeningStartedAt: CFTimeInterval?

  /// Stage timings remain available in system logs even when session logging is off.
  /// Only stage names and durations are recorded, never media paths or URLs.
  func recordMediaOpeningStage(_ stage: String) {
    guard let startedAt = mediaOpeningStartedAt, CACurrentMediaTime() - startedAt < 15 else { return }
    os_log("player=%{public}d stage=%{public}@ elapsed_ms=%{public}.1f",
           log: Self.mediaOpeningLog, type: .default,
           playerNumber, stage, (CACurrentMediaTime() - startedAt) * 1000)
  }
#endif

  let playerNumber: Int

  static var keyBindings: [String: KeyMapping] = [:]

  override init() {
    playerNumber = PlayerCore.playerCoreCounter
    backgroundQueue = DispatchQueue(label: "YINAPlayerCoreTask\(playerNumber)", qos: .background)
    playlistQueue = DispatchQueue(label: "YINAPlaylistTask\(playerNumber)", qos: .utility)
    thumbnailQueue = DispatchQueue(label: "YINAPlayerCoreThumbnailTask\(playerNumber)", qos: .utility)
    super.init()
    self.mpv = MPVController(playerCore: self)
    self.mainWindow = MainWindowController(playerCore: self)
    self.initialWindow = InitialWindowController(playerCore: self)
  }

  func observe(_ name: Notification.Name, block: @escaping (Notification) -> Void) {
    observers.append(NotificationCenter.default.addObserver(
      forName: name, object: self, queue: .main, using: block))
  }

  deinit {
    observers.forEach {
      NotificationCenter.default.removeObserver($0)
    }
  }

  // MARK: - Plugins

  static func reloadPluginForAll(_ plugin: JavascriptPlugin, forced: Bool = false) {
    playerCores.forEach { $0.reloadPlugin(plugin, forced: forced) }
    AppDelegate.shared.menuController?.updatePluginMenu()
  }

  func clearPlugins() {
    pluginMap.removeAll()
    plugins.removeAll()
  }

  func loadPlugins() {
    guard IINA_ENABLE_PLUGIN_SYSTEM else { return }
    pluginMap.removeAll()
    plugins = JavascriptPlugin.plugins.compactMap { plugin in
      guard plugin.enabled else { return nil }
      let instance = JavascriptPluginInstance(player: self, plugin: plugin)
      pluginMap[plugin.identifier] = instance
      return instance
    }
  }

  func reloadPlugin(_ plugin: JavascriptPlugin, forced: Bool = false) {
    guard IINA_ENABLE_PLUGIN_SYSTEM else { return }
    let id = plugin.identifier
    if let _ = pluginMap[id] {
      if plugin.enabled {
        // no need to reload, unless forced
        guard forced else { return }
        pluginMap[id] = JavascriptPluginInstance(player: self, plugin: plugin)
      } else {
        pluginMap.removeValue(forKey: id)
      }
    } else {
      guard plugin.enabled else { return }
      pluginMap[id] = JavascriptPluginInstance(player: self, plugin: plugin)
    }

    plugins = JavascriptPlugin.plugins.compactMap { pluginMap[$0.identifier] }
    mainWindow.sidebars.pluginView.updatePluginTabs()
  }

  // MARK: - Control

  private func open(_ url: URL?, shouldAutoLoad: Bool = false, knownRemoteFile: Bool? = nil) {
    guard let url else {
      log("empty file path or url", level: .error)
      return
    }
    cancelRemotePlaybackRecovery()
    guard !Utility.supportedFileExt[.audio]!.contains(url.pathExtension.lowercased()) else { return }
    guard info.state != .stopping else {
      // The mpv core is currently processing an asynchronous stop command. To avoid the complexity
      // of coordinating two mpv commands executing at the same time, wait until the stop command
      // finishes and the core becomes idle before sending the loadfile command. The stop command
      // normally does not take long to complete, so this should not be noticeable to the user.
      log("Waiting for stop command to finish before opening: \(url.absoluteString)")
      pendingAutoLoad = shouldAutoLoad
      pendingUrl = url
      pendingKnownRemoteFile = knownRemoteFile
      return
    }
    let isNetwork = !url.isFileURL || url.pathExtension.starts(with: "m3u")
    let isRemoteFile = knownRemoteFile ?? (url.isFileURL &&
      (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false)
    log("Open URL: \(url.absoluteString)")
    if shouldAutoLoad {
      info.shouldAutoLoadFiles = true
    }
    info.hdrEnabled = Preference.bool(for: .enableHdrSupport)
    let path = url.isFileURL ? url.path : url.absoluteString
    openMainWindow(path: path, url: url, isNetwork: isNetwork,
                   isRemoteFile: isRemoteFile)
  }

  /**
   Open the first playable URL. Local media gets its playlist from the containing folder.

   - Returns: `nil` if no further action is needed, like opened a BD Folder; otherwise the
   count of playable files.
   */
  @discardableResult
  func openURLs(_ urls: [URL], shouldAutoLoad autoLoad: Bool = true) -> Int? {
    guard !urls.isEmpty else { return 0 }
    mainWindow.cancelPendingPiPEntry()
    sharedShowLocalMediaChangeRequested()
    invalidateMediaPreparation()
    let urls = Utility.resolveURLs(urls)

    // Handle folder URL (to support mpv shuffle, etc), BD folders and m3u / m3u8 files first.
    // For these cases, mpv will load/build the playlist and notify YINA when it can be retrieved.
    if urls.count == 1 {
      let url = urls[0]

      if isBDFolder(url)
          || Utility.playlistFileExt.contains(url.absoluteString.lowercasedPathExtension) {
        info.shouldAutoLoadFiles = false
        open(url)
        return nil
      }
    }

    let playableFiles = getPlayableFiles(in: urls)
    let count = playableFiles.count

    // check playable files count
    if count == 0 {
      return 0
    }

    info.shouldAutoLoadFiles = autoLoad
    open(playableFiles[0])
    postNotification(.yinaPlaylistChanged)
    return 1
  }

  private static let mediaPreparationQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "tsmc.yina.media-preparation"
    queue.qualityOfService = .userInitiated
    queue.maxConcurrentOperationCount = 4
    return queue
  }()
  private var mediaPreparationGeneration: UInt64 = 0
  private var mediaPreparationPending = false
  private var preparingURL: URL?

  /// Every entry point reserves the same player's next open before doing I/O.
  /// A later welcome or direct request invalidates the earlier result.
  func beginMediaPreparation(_ url: URL?) -> UInt64 {
    precondition(Thread.isMainThread)
    mainWindow.cancelPendingPiPEntry()
    cancelRemotePlaybackRecovery()
    mediaPreparationGeneration &+= 1
    mediaPreparationPending = true
    preparingURL = url
    idleRetirement?.cancel()
    idleRetirement = nil
#if DEBUG
    mediaOpeningStartedAt = CACurrentMediaTime()
#endif
    let generation = mediaPreparationGeneration
    // CLI and URL-scheme callers may request PiP in the same main-loop turn.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.mediaPreparationPending, self.mediaPreparationGeneration == generation,
            let url,
            !Utility.supportedFileExt[.audio]!.contains(url.pathExtension.lowercased()),
            !self.mainWindow.hasPendingPiPEntry, self.mainWindow.pipStatus == .notInPIP else { return }
      self.presentedPreparation = generation
      self.presentOpeningWindow(url)
    }
    return generation
  }

  @discardableResult
  func completeMediaPreparation(_ generation: UInt64) -> Bool {
    precondition(Thread.isMainThread)
    guard mediaPreparationGeneration == generation, mediaPreparationPending,
          info.state != .shutDown, info.state != .shuttingDown else { return false }
    mediaPreparationPending = false
    preparingURL = nil
    return true
  }

  func abandonMediaPreparation(_ generation: UInt64) {
    precondition(Thread.isMainThread)
    guard mediaPreparationGeneration == generation, mediaPreparationPending else { return }
    mediaPreparationPending = false
    preparingURL = nil
    publishPlaybackActivity()
    let presented = presentedPreparation == generation
    presentedPreparation = nil
    if info.state == .idle {
      if presented { mainWindow.close() }
      scheduleIdleRetirement()
    }
  }

  private func invalidateMediaPreparation() {
    mediaPreparationGeneration &+= 1
    mediaPreparationPending = false
    preparingURL = nil
  }

  /// Cancel only the still-pending Watch Together open owned by this session.
  /// A newer local open has a different URL and keeps its own preparation.
  func cancelSharedShowMediaPreparation(for expectedURL: URL) {
    precondition(Thread.isMainThread)
    guard mediaPreparationPending, preparingURL == expectedURL else { return }
    invalidateMediaPreparation()
  }

  func cancelSharedShowCommandOpen(for expectedURL: URL) {
    precondition(Thread.isMainThread)
    guard info.currentURL == expectedURL, transport.isOpening else { return }
    transport.beginStop()
    publishTransport()
    runTransport()
  }

  static func openURLsAsync(_ urls: [URL], completion: ((Int?) -> Void)? = nil) {
    precondition(Thread.isMainThread)
    guard !urls.isEmpty else { completion?(0); return }
    if !Preference.bool(for: .alwaysOpenInNewWindow) {
      activeOrNew.openURLsAsync(urls, completion: completion)
    } else if urls.count > 1 && Preference.bool(for: .groupSimultaneousOpensInPlaylist) {
      newPlayerCore.openURLsAsync(urls, completion: completion)
    } else {
      var remaining = urls.count
      var total: Int?
      func finished(_ count: Int?) {
        if let count { total = (total ?? 0) + count }
        remaining -= 1
        if remaining == 0 { completion?(total) }
      }
      for url in urls {
        if !Preference.bool(for: .allowDuplicatePlayers), let existing = playerCores.first(where: {
          ($0.info.state != .idle && $0.info.currentURL == url) || $0.preparingURL == url
        }) {
          existing.currentController.window?.makeKeyAndOrderFront(nil)
          finished(nil)
        } else {
          newPlayerCore.openURLsAsync([url], completion: finished)
        }
      }
    }
  }

  func openURLsAsync(_ original: [URL], shouldAutoLoad: Bool = true, historyEntry: PlaybackHistory? = nil,
                     completion: ((Int?) -> Void)? = nil) {
    precondition(Thread.isMainThread)
    guard !original.isEmpty else { completion?(0); return }
    sharedShowLocalMediaChangeRequested()
    let generation = beginMediaPreparation(original.first)
#if DEBUG
    let preparationStarted = CACurrentMediaTime()
#endif
    Self.mediaPreparationQueue.addOperation { [weak self] in
      guard let self else {
        DispatchQueue.main.async { completion?(nil) }
        return
      }
#if DEBUG
      os_log("player=%{public}d stage=preparation worker started elapsed_ms=%{public}.1f",
             log: Self.mediaOpeningLog, type: .default, self.playerNumber,
             (CACurrentMediaTime() - preparationStarted) * 1000)
#endif
      // Resolve the detached Finder bookmark on this worker. A rename also
      // changes mpv's path hash, so retain the previous file's checkpoint.
      let resolved = historyEntry?.resolvedURL()
      let urls = Utility.resolveURLs(resolved.map { [$0] } ?? original)
      let renamedPosition: Double? = {
        guard let resolved, resolved.isFileURL, let old = original.first,
              resolved.standardizedFileURL != old.standardizedFileURL else { return nil }
        if let position = historyEntry?.mpvProgress?.second { return position }
        guard Preference.url(for: .iinaLastPlayedFilePath)?.standardizedFileURL == old.standardizedFileURL else { return nil }
        return Preference.double(for: .iinaLastPlayedFilePosition)
      }()
      let container = urls.count == 1 && (Utility.playlistFileExt.contains(urls[0].pathExtension.lowercased()) ||
        (urls[0].hasDirectoryPath && self.isBDFolder(urls[0])))
      let playable = container ? urls : self.getPlayableFiles(in: urls)
      let first = playable.first
      let remote = first.map { $0.isFileURL &&
        (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false } ?? false
      DispatchQueue.main.async { [weak self] in
        guard let self, self.mediaPreparationGeneration == generation, self.mediaPreparationPending else { completion?(nil); return }
        guard let first else { self.abandonMediaPreparation(generation); completion?(0); return }
        guard self.completeMediaPreparation(generation) else { completion?(nil); return }
#if DEBUG
        os_log("player=%{public}d stage=preparation complete elapsed_ms=%{public}.1f",
               log: Self.mediaOpeningLog, type: .default, self.playerNumber,
               (CACurrentMediaTime() - preparationStarted) * 1000)
#endif
        self.info.shouldAutoLoadFiles = shouldAutoLoad && !container
        self.renamedResume = first == resolved ? renamedPosition.map { (first, $0) } : nil
        self.open(first, knownRemoteFile: remote)
        self.postNotification(.yinaPlaylistChanged)
        completion?(container ? nil : 1)
      }
    }
  }

  struct PreparedWelcomeMedia {
    let urls: [URL]
    let autoLoad: Bool
    let isRemoteFile: Bool
  }

  /// Alias resolution, directory scans and volume metadata can block on SMB.
  /// The welcome window calls this only on its I/O queue, before touching player UI.
  func prepareWelcomeMedia(_ original: URL) -> PreparedWelcomeMedia? {
    precondition(!Thread.isMainThread)
    guard let url = Utility.resolveURLs([original]).first else { return nil }
    let isContainer = Utility.playlistFileExt.contains(url.pathExtension.lowercased()) ||
      (url.hasDirectoryPath && isBDFolder(url))
    let urls = isContainer ? [url] : getPlayableFiles(in: [url])
    guard let first = urls.first else { return nil }
    let remote = first.isFileURL &&
      (try? first.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
    return PreparedWelcomeMedia(urls: Array(urls.prefix(1)), autoLoad: !isContainer,
                                isRemoteFile: remote)
  }

  func openPreparedWelcomeMedia(_ media: PreparedWelcomeMedia) {
    precondition(Thread.isMainThread)
    mainWindow.cancelPendingPiPEntry()
    sharedShowLocalMediaChangeRequested()
    info.shouldAutoLoadFiles = media.autoLoad
    open(media.urls[0], knownRemoteFile: media.isRemoteFile)
    postNotification(.yinaPlaylistChanged)
  }

  func openURL(_ url: URL, shouldAutoLoad: Bool = true) {
    openURLsAsync([url], shouldAutoLoad: shouldAutoLoad)
  }

  func openURLString(_ str: String) {
    if str == "-" {
      mainWindow.cancelPendingPiPEntry()
      sharedShowLocalMediaChangeRequested()
      invalidateMediaPreparation()
      openMainWindow(path: str, url: URL(string: "stdin")!, isNetwork: false, isRemoteFile: false)
      return
    }
    if str.first == "/" {
      openURL(URL(fileURLWithPath: str))
    } else {
      guard let url = URL(string: str) else {
        log("Cannot parse url for \(str)", level: .error)
        return
      }
      openURL(url)
    }
  }

  /// Open the given media in the main window.
  /// - Important: This method will ensure playback is paused before running the load command. If playback is not paused, audio
  ///     can start playing before video is shown. This is most noticeable with high resolution videos encoded with newer high
  ///     compression codecs (such as AV1), when running on older Macs that lack support for hardware decoding of the codec
  ///     used. Playback will be started once the video has been loaded and the size of the video is known (unless the "Pause"
  ///     setting is enabled under "When media is opened"). Playback is only paused before loading when media is manually opened
  ///     by the user in order to not disrupt gapless audio.
  /// - Parameters:
  ///   - path: Path to the media to open.
  ///   - url: URL of the media to open.
  ///   - isNetwork: Whether the media must be streamed over the network.
  ///   - isRemoteFile: Whether the file lives on a mounted remote volume.
  private func openMainWindow(path: String, url: URL, isNetwork: Bool, isRemoteFile: Bool) {
    cancelRemotePlaybackRecovery()
    idleRetirement?.cancel()
    idleRetirement = nil
    guard transport.beginOpen(path: path, pauseWhenOpen: Preference.bool(for: .pauseWhenOpen)) else { return }
    publishTransport()
    mpv.resetPlaybackObservation()
    subtitleText = ""
    secondarySubtitleText = ""
    postNotification(.yinaSubtitleTextChanged)
    cachedRemaining = nil
    cachedScaledRemaining = nil
#if DEBUG
    if presentedPreparation != mediaPreparationGeneration { mediaOpeningStartedAt = CACurrentMediaTime() }
#endif
    log("Opening \(path) in main window")
    info.currentURL = url
    info.mpvMd5 = nil
    info.isNetworkResource = isNetwork
    info.isRemoteFile = url.isFileURL && isRemoteFile
    publishPlaybackActivity()
    info.audioTracks = []
    info.chapters = []
    postNotification(.yinaChapterListChanged)
    info.playlist = []
    info.isShuffled = false
    info.subTracks = []
    info.thumbnails = []
    info.thumbnailsReady = false
    info.videoDuration = nil
    info.videoHeight = nil
    info.videoPosition = nil
    info.videoTracks = []
    info.videoWidth = nil
    mainWindow.pendingShow = true
    info.justOpenedFile = true
    keepCurrentFileWindowed = false

    let generation = transport.generation
    let _ = mainWindow.window
#if DEBUG && IINA_ENABLE_METAL_RENDERER
    mainWindow.videoView.videoLayer.traceNextOpeningFrame(playerNumber: playerNumber)
#endif
    if presentedPreparation == mediaPreparationGeneration {
      mainWindow.pendingShow = false
    } else {
      requestedOpeningFullscreen = false
      presentOpeningWindow(url)
    }
    presentedPreparation = nil
    initialWindow.close()
    mpv.whenRenderingReady { [weak self] ready in
      guard let self, self.transport.generation == generation else { return }
      guard ready, let ignorePath = self.ignorePathInWatchLaterConfig else {
        self.stop()
        return
      }
#if DEBUG
      self.recordMediaOpeningStage("render context ready")
#endif
      self.info.mpvMd5 = Utility.mpvWatchLaterMd5(url, ignorePath)
      self.prepareWindowLoad(generation: generation)
    }
  }

  private func prepareWindowLoad(generation: UInt64) {
    // Reset the previous file's ICC state before libmpv configures the new VO.
    // A leftover automatic ICC profile can crash mpv's OSD (IINA #5727).
    var options: [MPVAsyncClient.Action] = [
      .set(MPVOption.GPURendererOptions.iccProfileAuto, .flag(false)),
      // Keep packet read-ahead in memory under the configured demuxer limits.
      .set(MPVOption.Cache.cacheOnDisk, .flag(false)),
      .set(MPVOption.Window.forceWindow, .string("immediate"))
    ]
    if let readAhead = mpv.readAheadAction() { options.append(readAhead) }
    if Preference.bool(for: .autoRepeat) {
      let loopMode = Preference.DefaultRepeatMode(rawValue: Preference.integer(for: .defaultRepeatMode))
      options.append(contentsOf: loopModeActions(loopMode == .file ? .file : .playlist))
    }
    mpv.performOrdered(options) { [weak self] error in
      guard let self, self.transport.generation == generation else { return }
      if error < 0 { self.log("Unable to apply all file-open options: \(error)", level: .warning) }
      self.mpv.getPropertiesAsync([MPVOption.Window.geometry]) { [weak self] values in
        guard let self, self.transport.generation == generation else { return }
        self.cachedGeometry = GeometryDef.parse(values[MPVOption.Window.geometry] as? String ?? "")
#if DEBUG
        self.recordMediaOpeningStage("load requested")
#endif
        self.transport.submitOpen()
        self.runTransport()
      }
    }
  }

  static func loadKeyBindings() {
    Logger.log("Loading key bindings")
    let userConfigs = KeyBindingConfiguration.userConfigs
    let yinaDefaultConfPath = KeyBindingConfiguration.defaultConfigs["IINA Default"]!
    var inputConfPath = yinaDefaultConfPath
    if let confFromUd = Preference.string(for: .currentInputConfigName) {
      if let currentConfigFilePath = Utility.getFilePath(Configs: userConfigs, forConfig: confFromUd, showAlert: false) {
        inputConfPath = currentConfigFilePath
      }
    }
    setKeyBindings(KeyMapping.parseInputConf(at: inputConfPath) ?? KeyMapping.parseInputConf(at: yinaDefaultConfPath)!)
  }

  static func setKeyBindings(_ keyMappings: [KeyMapping]) {
    Logger.log("Set key bindings (\(keyMappings.count) mappings)")
    // If multiple bindings map to the same key, choose the last one
    var keyBindingsDict: [String: KeyMapping] = [:]
    var orderedKeyList: [String] = []
    keyMappings.forEach {
      if $0.rawKey == "default-bindings" && $0.action.count == 1 && $0.action[0] == "start" {
        Logger.log("Skipping line: \"default-bindings start\"", level: .verbose)
      } else if let kb = filterSectionBindings($0) {
        let key = kb.normalizedMpvKey
        if keyBindingsDict[key] == nil {
          orderedKeyList.append(key)
        }
        keyBindingsDict[key] = kb
      }
    }
    PlayerCore.keyBindings = keyBindingsDict

    // For menu item bindings, filter duplicate keys as above, but preserve order
    var kbUniqueOrderedList: [KeyMapping] = []
    for key in orderedKeyList {
      kbUniqueOrderedList.append(keyBindingsDict[key]!)
    }

    AppDelegate.shared.menuController.updateKeyEquivalentsFrom(kbUniqueOrderedList)

    NotificationCenter.default.post(Notification(name: .yinaGlobalKeyBindingsChanged, object: kbUniqueOrderedList))
  }

  static private func filterSectionBindings(_ kb: KeyMapping) -> KeyMapping? {
    if kb.isYINACommand && ["toggle-music-mode", "video-panel", "audio-panel", "sub-panel"].contains(kb.action.first ?? "") {
      return nil
    }
    guard let section = kb.section else {
      return kb
    }

    if section == "default" {
      // Drop "{default}" because it is unnecessary and will get in the way of libmpv command execution
      let newRawAction = Array(kb.action.dropFirst()).joined(separator: " ")
      return KeyMapping(rawKey: kb.rawKey, rawAction: newRawAction, isYINACommand: kb.isYINACommand, comment: kb.comment)
    } else {
      Logger.log("Skipping binding from section \"\(section)\": \(kb.rawKey)", level: .verbose)
      return nil
    }
  }

  func startMPV() {
#if DEBUG
    let startedAt = CACurrentMediaTime()
#endif
    // set path for youtube-dl
    let oldPath = String(cString: getenv("PATH")!)
    var path = Utility.exeDirURL.path + ":" + oldPath
    if let customYtdlPath = Preference.string(for: .ytdlSearchPath), !customYtdlPath.isEmpty {
      path = customYtdlPath + ":" + path
    }
    setenv("PATH", path, 1)
    log("Set path to \(path)")

    // set http proxy
    if let proxy = Preference.string(for: .httpProxy), !proxy.isEmpty {
      setenv("http_proxy", "http://" + proxy, 1)
      log("Set http_proxy to \(proxy)")
    }

    mpv.whenReady { [weak self] ready in
      guard ready, let self else { return }
      self.ignorePathInWatchLaterConfig = self.mpv.initialIgnorePathInWatchLaterConfig
      if self.ignorePathInWatchLaterConfig == true {
        self.log("Will use filename instead of path when calculating watch later MD5 sum")
      }
      self.addRemotePlaybackRecoveryHooks()
      self.events.emit(.mpvInitialized)
      self.refreshAudioDeviceSnapshot(reconcile: true)
#if DEBUG
      os_log("player=%{public}d stage=mpv initialized elapsed_ms=%{public}.1f",
             log: Self.mediaOpeningLog, type: .default,
             self.playerNumber, (CACurrentMediaTime() - startedAt) * 1000)
#endif
    }
    mpv.mpvInit()
  }

  func initVideo() {
    mpv.mpvInitRendering()
    mpv.whenRenderingReady { [weak self] ready in
      guard ready, let self else { return }
      self.mainWindow.videoView.startDisplayLink()
      self.log("Initialized rendering")
      MemoryUsage.shared.logUsage("after rendering initialized")
    }
  }

  // Unload the video view and wait for the render context and core to be destroyed.
  private func uninitVideo(completion: @escaping () -> Void) {
    if mainWindow.loaded { mainWindow.videoView.uninit(completion: completion) }
    else { mpv.mpvUninitRendering(completion: completion) }
  }

  private var stopSavePending = false
  private var shutdownSavePending = false
  private var shutdownSubmitted = false

  /// Initiate shutdown and wait for the active file's final checkpoint.
  func shutdown() {
    guard info.state != .shutDown, !shutdownSubmitted else { return }
    resetAutoGain(restore: false)
    if info.state != .shuttingDown {
      shutdownSavePending = true
      savePlaybackPosition { [weak self] in
        guard let self else { return }
        self.shutdownSavePending = false
        self.finishShutdownPreparation()
      }
      cancelRemotePlaybackRecovery()
      mediaPreparationGeneration &+= 1
      mediaPreparationPending = false
      preparingURL = nil
      transport.shutDown(complete: false)
      publishTransport()
      refreshSyncUITimer()
    }
    if backgroundTaskInUse { stopBackgroundTask() }
    finishShutdownPreparation()
  }

  private func finishShutdownPreparation() {
    guard info.state == .shuttingDown, !shutdownSubmitted, !backgroundTaskInUse,
          !shutdownSavePending, !stopSavePending else { return }
    shutdownSubmitted = true
    log("Shutting down")
    mpv.mpvQuit()
  }

  /// Notify the task running in the background queue it should stop.
  ///
  /// The background queue will be instructed to stop by invalidating the ticket it owns. The background task polls the current ticket
  /// and eventually will notice it has changed and will abandon its work.
  private func stopBackgroundTask() {
    log("Stopping background task")
    $backgroundQueueTicket.withLock { $0 += 1 }
  }

  /// Respond to the mpv core shutting down.
  /// - Important: Normally shutdown of the mpv core occurs after YINA has sent a `quit` command to the mpv core and that
  ///     asynchronous command completes. _However_ this can also occur when the user uses mpv's IPC interface to send a quit
  ///     command directly to mpv. Accessing a mpv core after it has shutdown is not permitted by mpv and can trigger a crash.
  ///     When YINA is in control of the termination sequence it is able to prevent access to the mpv core. For example, observers are
  ///     removed before sending the `quit` command. But when shutdown is initiated by mpv the actions YINA takes before
  ///     shutting down mpv are bypassed. This means a mpv initiated shutdown can't be made fully deterministic as there are inherit
  ///     windows of vulnerability that can not be fully closed. YINA has no choice but to support a mpv initiated shutdown as best it
  ///     can.
  func mpvHasShutdown() {
    cancelRemotePlaybackRecovery()
    subtitleDissolve.abandon()
    let isMPVInitiated = info.state != .shuttingDown
    if isMPVInitiated {
      transport.shutDown(complete: false)
      publishTransport()
      // The user must have used mpv's IPC interface to send a quit command directly to mpv. Must
      // perform the actions that were skipped when YINA's normal shutdown process was bypassed.
      if backgroundTaskInUse {
        stopBackgroundTask()
      }
      mpv.removeObservers()
      savePlaybackPosition()
      refreshSyncUITimer()
    }
    uninitVideo { [self] in finishShutdown(isMPVInitiated: isMPVInitiated) }
  }

  private func finishShutdown(isMPVInitiated: Bool) {
    let suffix = isMPVInitiated ? " (initiated by mpv)" : ""
    log("Player has shutdown\(suffix)")
    transport.shutDown(complete: true)
    publishTransport()
    postNotification(.yinaPlayerShutdown)
    if AppEnvironment.sharedShowEnabled {
      if isRetiring { MainActor.assumeIsolated { sharedShow?.shutdown() } }
      else { DispatchQueue.main.async { [weak self] in self?.sharedShow?.stop() } }
    }
    mainWindow.retireWindow()
    if isRetiring {
      idleRetirement?.cancel()
      idleRetirement = nil
      observers.forEach(NotificationCenter.default.removeObserver)
      observers.removeAll()
      pluginMap.removeAll()
      plugins.removeAll()
      Self.playerCores.removeAll { $0 === self }
      if Self._lastActive === self { Self._lastActive = nil }
    }
    if isMPVInitiated {
      // Initiate application termination. AppKit requires this be done from the main thread,
      // however the main dispatch queue must not be used to avoid blocking the queue as per
      // instructions from Apple.
      RunLoop.main.perform(inModes: [.common]) {
        NSApp.terminate(nil)
      }
    }
  }

  // MARK: - MPV commands

  private var transport = PlaybackTransport()
  let playbackControls = PlaybackControls()
  private var publishedEffectivePause: Bool?
  var isPreparingMedia: Bool { mediaPreparationPending || pendingUrl != nil || transport.isOpening }
  private(set) var subtitleText = ""
  private(set) var secondarySubtitleText = ""

  func updateSubtitleText(_ text: String, secondary: Bool) {
    if secondary { secondarySubtitleText = text }
    else { subtitleText = text }
    postNotification(.yinaSubtitleTextChanged)
  }
  private var cachedSavePositionOnQuit = true
  private var playbackCheckpoint = PlaybackPositionCheckpoint()
  private var remoteRecovery = RemotePlaybackRecovery()
  private var remoteRecoveryRetry: DispatchWorkItem?
  private var playbackResumeWait = PlaybackResumeWait()
  private var playbackResumeIndicator: DispatchWorkItem?
  var isWaitingForRemoteMedia: Bool { remoteRecovery.waiting }
  var isWaitingForPlayback: Bool { playbackResumeWait.visible(now: ProcessInfo.processInfo.systemUptime) }
  private var cachedRemaining: Double?
  private var cachedScaledRemaining: Double?
  var effectivePaused: Bool { transport.effectivePaused }

#if DEBUG
  @Atomic var playbackTrace: PiPTransitionTrace? = nil

  /// Preserve the first attempt and subsequent clicks in one twelve-second capture.
  private func tracePlaybackControl(_ action: String) {
    guard mainWindow.loaded else { return }
    if playbackTrace == nil {
      let trace = PiPTransitionTrace(source: mainWindow.window, video: mainWindow.videoView,
        overlayVisible: { [weak self] in self?.mainWindow.pipPlaceholderState.isVisible ?? false },
        kind: "resume", duration: 12)
      playbackTrace = trace
#if IINA_ENABLE_METAL_RENDERER
      mainWindow.videoView.videoLayer.resumeTrace = trace
#endif
      trace.onFinish = { [weak self] in
        self?.playbackTrace = nil
#if IINA_ENABLE_METAL_RENDERER
        self?.mainWindow.videoView.videoLayer.resumeTrace = nil
#endif
      }
      var queryPending = false
      trace.onSample = { [weak self, weak trace] in
        guard let self, let trace, trace.isActive else { return }
        trace.record("transport-state", self.playbackTraceState)
        guard !queryPending, self.info.state.active else { return }
        queryPending = true
        trace.record("mpv-state-query")
        self.mpv.asyncClient.get(["pause", "paused-for-cache", "core-idle", "idle-active",
          "eof-reached", "time-pos", "speed", "cache-buffering-state", "vo-configured"], strings: true) { values in
          queryPending = false
          trace.record("mpv-state-reply", values.keys.sorted().map {
            "\($0)=\(values[$0]!)"
          }.joined(separator: " "))
        }
      }
    }
    playbackTrace?.record(action, playbackTraceState)
  }

  private var playbackTraceState: String {
    "state=\(info.state) requestedPause=\(String(describing: transport.requestedPause)) effectivePaused=\(effectivePaused) generation=\(transport.generation) eof=\(transport.eof) remoteWait=\(isWaitingForRemoteMedia) seeking=\(info.isSeeking) cachePaused=\(info.pausedForCache) position=\(info.videoPosition?.second ?? -1)"
  }
#endif

  func togglePause(_ set: Bool? = nil, source: String = "toggle") {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.togglePause(set, source: source) }
      return
    }
#if DEBUG
    tracePlaybackControl("input:\(source) explicit=\(String(describing: set))")
#endif
    let paused = set ?? !effectivePaused
    paused ? pause() : resume()
  }

  func pause() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.pause() }
      return
    }
#if DEBUG
    tracePlaybackControl("pause-called")
#endif
    cancelPlaybackResumeWait()
    guard info.state.active, !isWaitingForRemoteMedia else { return }
    sharedPlaybackControlChanged(.pause(true))
    transport.setPaused(true)
    runTransport()
  }

  func setScrubbing(_ hold: PlaybackTransport.Hold, active: Bool) {
    guard transport.isReady else { return }
    if active { sharedPlaybackControlChanged() }
    transport.setHold(hold, active: active)
    runTransport()
  }

  private static let resumeTimingLog = OSLog(subsystem: "tsmc.yina", category: "PlaybackResume")

  /// Keep begin/end records even when session file logging is disabled. No media paths are logged.
  private func measureResumeStage<T>(_ stage: StaticString, _ operation: () -> T) -> T {
#if DEBUG
    let started = ProcessInfo.processInfo.systemUptime
    os_log("Begin %{public}@", log: Self.resumeTimingLog, type: .default, String(describing: stage))
    defer {
      os_log("End %{public}@: %.1f ms", log: Self.resumeTimingLog, type: .default,
             String(describing: stage), (ProcessInfo.processInfo.systemUptime - started) * 1000)
    }
#endif
    return operation()
  }

  /// Resume playback.
  /// - Important: Although primary responsibility for ensuring the display link is running when playback is in progress belongs to
  ///     the `pauseChanged` method, this method calls `displayActive` to provide more time for the display link to start up.
  func resume() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.resume() }
      return
    }
#if DEBUG
    tracePlaybackControl("resume-called")
#endif
    guard info.state.active else { return }
    if isWaitingForRemoteMedia {
      remoteRecoveryRetry?.cancel()
      remoteRecoveryRetry = nil
      retryRemotePlayback()
      return
    }
    sharedPlaybackControlChanged(.pause(false))
    if MainActor.assumeIsolated({ sharedShow?.shouldDeferLocalResume == true }) { return }
    transport.setPaused(false)
    startPlaybackResumeWait(generation: transport.generation)
    measureResumeStage("displayActive") { mainWindow.videoView.displayActive() }
    runTransport()
  }

  private func publishTransport() {
    dispatchPrecondition(condition: .onQueue(.main))
    let previous = info.state
    let state = transport.state
    let pauseChanged = (previous == .playing || previous == .paused) &&
      (state == .playing || state == .paused) && previous != state
    if pauseChanged { syncUITime() }
    info.updateTransportState(state, seeking: transport.isSeeking)
    publishPlaybackActivity()
    if pauseChanged { handlePlaybackPauseChange(state == .paused) }
  }

  private func publishPlaybackActivity() {
    let active = transport.state.active
    let buffering = mediaPreparationPending || (active && (isWaitingForRemoteMedia ||
      (!transport.eof && (transport.isOpening || isWaitingForPlayback))))
    let cache = active && !transport.eof && !transport.isOpening && info.pausedForCache
    let wasBusy = playbackControls.button.showsActivity
    playbackControls.update(from: transport, buffering: buffering, cache: cache)
    if wasBusy != playbackControls.button.showsActivity, mainWindow.loaded {
      mainWindow.seekStateDidChange()
    }
  }

  /// mpv consumes its watch-later file on open. The final close position
  /// remains available if another open happens before the next checkpoint.
  private func loadWithResumeFallback(_ path: String, generation: UInt64,
                                      completion: @escaping (Int32) -> Void) {
    let load = ["loadfile", path]
    let renamed = renamedResume
    renamedResume = nil
    let previous = Preference.url(for: .iinaLastPlayedFilePath)?.standardizedFileURL
    let position = renamed?.url == info.currentURL ? renamed?.position : nil
    guard let url = info.currentURL, url.isFileURL,
          let position = position ?? (previous == url.standardizedFileURL ? Preference.double(for: .iinaLastPlayedFilePosition) : nil),
          position.isFinite, position > 0, let key = info.mpvMd5 else {
      mpv.asyncClient.command(load, completion: completion)
      return
    }

    let names = ["resume-playback", "start", "watch-later-directory", "watch-later-options"]
    mpv.getStringsAsync(names) { [weak self] options in
      guard let self, self.transport.generation == generation, self.info.currentURL == url else {
        completion(MPV_ERROR_COMMAND.rawValue)
        return
      }
      var arguments = load
      if options["resume-playback"] == "yes", options["start"] == "none",
         options["watch-later-options"]?.split(separator: ",").contains("start") == true,
         let directory = options["watch-later-directory"], directory.hasPrefix("/"),
         Utility.playbackProgressFromWatchLater(key, in: URL(fileURLWithPath: directory)) == nil {
        arguments += ["replace", "-1", "start=\(position)"]
      }
      self.mpv.asyncClient.command(arguments, completion: completion)
    }
  }

  private func runTransport() {
    publishTransport()
    if mainWindow.loaded, info.state.active, publishedEffectivePause != effectivePaused {
      publishedEffectivePause = effectivePaused
      syncUI(.playbackState)
    } else if !info.state.active {
      publishedEffectivePause = nil
    }
    guard let request = transport.nextRequest() else { return }
    let complete: (Int32) -> Void = { [weak self] error in
      self?.completeTransport(request, error: error)
    }
    switch request.command {
    case .pause(let paused):
#if DEBUG
      playbackTrace?.record("pause-submit", "paused=\(paused) generation=\(request.generation)")
#endif
      mpv.asyncClient.set(MPVOption.PlaybackControl.pause, .flag(paused), completion: complete)
    case .load(let path):
      loadWithResumeFallback(path, generation: request.generation, completion: complete)
    case .playlist(let arguments):
      mpv.asyncClient.command(arguments, completion: complete)
    case .seek(let arguments, _):
      finishSubtitleDissolve()
      mainWindow.videoView.displayActive()
      invalidateSyncedDisplayPosition()
      mpv.asyncClient.command(arguments, completion: complete)
    case .frameStep(let backwards):
      mainWindow.videoView.displayActive()
      mpv.asyncClient.command([backwards ? "frame-back-step" : "frame-step"], completion: complete)
    case .stop:
      mpv.asyncClient.command(["stop"], completion: complete)
    }
  }

  private func completeTransport(_ request: PlaybackTransport.Request, error: Int32) {
#if DEBUG
    if case .pause(let paused) = request.command {
      playbackTrace?.record("pause-reply", "paused=\(paused) generation=\(request.generation) error=\(error)")
    }
#endif
    let result = transport.complete(request, success: error >= 0)
    switch result {
    case .loadFailed:
      cancelPlaybackResumeWait()
      mainWindow.cancelPendingPiPEntry()
      currentController.pendingShow = false
      publishTransport()
      if AppDelegate.shared.openURLWindow.window?.isVisible == true {
        MainActor.assumeIsolated { AppDelegate.shared.openURLWindow.failedToLoadURL() }
      } else {
        Utility.showAlert("error_open")
      }
      currentController.close()
    case .pauseFailed, .seekFailed:
      cancelPlaybackResumeWait()
      log("Playback command failed (\(error))", level: .warning)
    case .playlistFailed:
      log("Playlist step rejected (\(error))", level: .verbose)
    case .accepted:
#if DEBUG
      if case .load = request.command { recordMediaOpeningStage("load command returned") }
#endif
      if case .stop = request.command {
        mpv.getPropertiesAsync([MPVProperty.idleActive]) { [weak self] values in
          guard let self, self.transport.generation == request.generation,
                self.info.state == .stopping else { return }
          if values[MPVProperty.idleActive] as? Bool == true { self.idleActiveChanged() }
        }
      }
    case .obsolete:
      break
    }
    runTransport()
  }

  /// Stop playback and unload the media.
  ///
  /// This method is called when a window closes. The player may be:
  /// - In one of the "active" states
  /// - In the `idle` state
  /// - In the `shutdown` state
  ///
  /// The player will be in one of the active states if the user closes the window or quits YINA while the video is playing or paused. If the
  /// end of the video is reached then the mpv core will go into the `idle` state. In this case the `stop` command must not be sent
  /// to mpv as the core is already stopped. The player will be in the `shutdown` state if quitting was initiated through mpv. When this
  /// happens the `mpvHasShutdown` method handles tasks required to stop the player. In this case this method has nothing to do.
  /// - Note: If playback is stopped right after starting to play the video then the background task may still be running and loading
  ///     files into the playlist and adding subtitles. If that is the case then the background task must be stopped before sending a
  ///     `stop` command to mpv. This happens asynchronously. This method will invalidate the ticket that the background task
  ///     periodically checks to get the task to end early. When the background task ends it will notice that stopping was in progress
  ///     and call this method again to continue the process of stopping. It is important to stop the background task as if it is still
  ///     running when the mpv core is shutdown it may call into mpv triggering a crash.
  func stop() {
    resetAutoGain(restore: true)
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.stop() }
      return
    }
    guard info.state != .shuttingDown, info.state != .shutDown else { return }
    if info.state != .stopping {
      if pendingUrl == nil { mainWindow.cancelPendingPiPEntry() }
      sharedShowLocalMediaChangeRequested()
      MainActor.assumeIsolated { sharedShow?.localStopRequested() }
      mediaPreparationGeneration &+= 1
      mediaPreparationPending = false
      preparingURL = nil
#if DEBUG
      mediaOpeningStartedAt = nil
#endif

      stopSavePending = true
      savePlaybackPosition { [weak self] in
        guard let self else { return }
        self.stopSavePending = false
        self.finishStopping()
        self.finishShutdownPreparation()
      }
      cancelRemotePlaybackRecovery()
      lastSyncedDisplayPosition = nil
      transport.beginStop()
      publishTransport()
    }

    if backgroundTaskInUse { stopBackgroundTask() }
    finishStopping()
  }

  private func finishStopping() {
    guard !stopSavePending, !backgroundTaskInUse, info.state == .stopping else { return }
    log("Stopping playback")
    mainWindow.videoView.stopDisplayLink()
    info.$matchedSubs.withLock { $0.removeAll() }
    refreshSyncUITimer()
    transport.submitStop()
    runTransport()
  }

  func toggleMute(_ set: Bool? = nil) {
    if let set { mpv.setAsync(MPVOption.Audio.mute, .flag(set)) }
    else { mpv.performOrdered([.command(["cycle", MPVOption.Audio.mute])]) }
  }

  func seek(percent: Double, forceExact: Bool = false) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.seek(percent: percent, forceExact: forceExact) }
      return
    }
    var percent = percent
    // mpv will play next file automatically when seek to EOF.
    // We clamp to a Range to ensure that we don't try to seek to 100%.
    // however, it still won't work for videos with large keyframe interval.
    if let duration = info.videoDuration?.second,
      duration > 0 {
      percent = percent.clamped(to: 0..<100)
      let target = duration * percent / 100
      if submitSharedSeek(to: target, source: .slider) { return }
      sharedPlaybackControlChanged(.seek(target))
    } else {
      sharedPlaybackControlChanged()
    }
    let useExact = forceExact || MainActor.assumeIsolated { sharedShow?.requiresExactSharedShowSeek == true } ||
      Preference.bool(for: .useExactSeek)
    let seekMode = useExact ? "absolute-percent+exact" : "absolute-percent"
    submitSeek(["seek", String(percent), seekMode], source: .slider)
  }

  func seek(relativeSecond: Double, option: Preference.SeekOption) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.seek(relativeSecond: relativeSecond, option: option) }
      return
    }
    if let position = info.videoPosition?.second {
      let target = position + relativeSecond
      if submitSharedSeek(to: target) { return }
      sharedPlaybackControlChanged(.seek(target))
    } else { sharedPlaybackControlChanged() }
    if MainActor.assumeIsolated({ sharedShow?.requiresExactSharedShowSeek == true }) {
      submitSeek(["seek", String(relativeSecond), "relative+exact"])
      return
    }
    switch option {

    case .relative:
      submitSeek(["seek", String(relativeSecond), "relative"])

    case .exact:
      submitSeek(["seek", String(relativeSecond), "relative+exact"])

    case .auto:
      // for each file , try use exact and record interval first
      if !triedUsingExactSeekForCurrentFile {
        mpv.recordedSeekTimeListener = { [unowned self] interval in
          // if seek time < 0.05, then can use exact
          self.useExactSeekForCurrentFile = interval < 0.05
        }
        mpv.needRecordSeekTime = true
        triedUsingExactSeekForCurrentFile = true
      }
      let seekMode = useExactSeekForCurrentFile ? "relative+exact" : "relative"
      submitSeek(["seek", String(relativeSecond), seekMode])

    }
  }

  func seek(absoluteSecond: Double) {
    seekFromInput(["seek", String(absoluteSecond), "absolute+exact"])
  }

  func seekFromInput(_ arguments: [String]) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.seekFromInput(arguments) }
      return
    }
    var target: Double?
    if arguments.count >= 2, arguments[0] == "seek", let value = Double(arguments[1]) {
      let mode = arguments.count >= 3 ? arguments[2] : "relative"
      if mode.hasPrefix("absolute-percent"), let duration = info.videoDuration?.second {
        target = duration * value / 100
      } else if mode.hasPrefix("absolute") {
        target = value
      } else if mode.hasPrefix("relative"), let position = info.videoPosition?.second {
        target = position + value
      }
    }
    if let target {
      if submitSharedSeek(to: target) { return }
      sharedPlaybackControlChanged(.seek(target))
    } else {
      sharedPlaybackControlChanged()
    }
    if arguments.count >= 3, arguments[0] == "seek",
       MainActor.assumeIsolated({ sharedShow?.requiresExactSharedShowSeek == true }),
       !arguments[2].contains("exact") {
      var exactArguments = arguments
      exactArguments[2] += "+exact"
      submitSeek(exactArguments)
    } else { submitSeek(arguments) }
  }

  private func submitSharedSeek(to position: Double, source: PlaybackTransport.SeekSource = .input) -> Bool {
    guard let target = MainActor.assumeIsolated({ sharedShow?.boundedLANSeekPosition(position) }) else { return false }
    sharedPlaybackControlChanged(.seek(target))
    submitSeek(["seek", String(target), "absolute+exact"], source: source)
    return true
  }

  private func submitSeek(_ arguments: [String], source: PlaybackTransport.SeekSource = .input) {
    transport.seek(arguments, source: source)
    runTransport()
  }

  func frameStep(backwards: Bool) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.frameStep(backwards: backwards) }
      return
    }
    sharedPlaybackControlChanged()
    transport.frameStep(backwards: backwards)
    runTransport()
  }

  /// Takes a screenshot, attempting to augment mpv's `screenshot` command with additional functionality & control, for example
  /// the ability to save to clipboard instead of or in addition to file, and displaying the screenshot's thumbnail via the OSD.
  /// Returns `true` if a command was sent to mpv; `false` if no command was sent.
  ///
  /// If the prefs for `Preference.Key.screenshotSaveToFile` and `Preference.Key.screenshotCopyToClipboard` are both `false`,
  /// this function does nothing and returns `false`.
  ///
  /// ## Determining screenshot flags
  /// If `keyBinding` is present, it should contain an mpv `screenshot` command. If its action includes any flags, they will be
  /// used. If `keyBinding` is not present or its command has no flags, the value for `Preference.Key.screenshotIncludeSubtitle` will
  /// be used to determine the flags:
  /// - If `true`, the command `screenshot subtitles` will be sent to mpv.
  /// - If `false`, the command `screenshot video` will be sent to mpv.
  ///
  /// Note: YINA overrides mpv's behavior in some ways:
  /// 1. As noted above, if the stored values for `Preference.Key.screenshotSaveToFile` and `Preference.Key.screenshotCopyToClipboard` are
  /// set to false, all screenshot commands will be ignored.
  /// 2. When no flags are given with `screenshot`: instead of defaulting to `subtitles` as mpv does, YINA will use the value for
  /// `Preference.Key.screenshotIncludeSubtitle` to decide between `subtitles` or `video`.
  @discardableResult
  func screenshot(fromKeyBinding keyBinding: KeyMapping? = nil) -> Bool {
    let saveToFile = Preference.bool(for: .screenshotSaveToFile)
    let saveToClipboard = Preference.bool(for: .screenshotCopyToClipboard)
    guard saveToFile || saveToClipboard else {
      log("Ignoring screenshot request: all forms of screenshots are disabled in prefs", level: .warning)
      return false
    }

    guard let vid = info.vid, vid > 0 else {
      log("Ignoring screenshot request: no video stream is being played", level: .warning)
      return false
    }

    log("Screenshot requested by user\(keyBinding == nil ? "" : " (rawAction: \(keyBinding!.rawAction))")")

    var commandFlags: [String] = []

    if let keyBinding {
      var canUseYINAScreenshot = true

      guard let commandName = keyBinding.action.first, commandName == MPVCommand.screenshot.rawValue else {
        log("Cannot take screenshot: unexpected first token in key binding action: \(keyBinding.rawAction)", level: .error)
        return false
      }
      if keyBinding.action.count > 1 {
        commandFlags = keyBinding.action[1].split(separator: "+").map{String($0)}

        for flag in commandFlags {
          switch flag {
          case "window", "subtitles", "video":
            // These are supported
            break
          case "each-frame":
            // Option is not currently supported by YINA's screenshot command
            canUseYINAScreenshot = false
          default:
            // Unexpected flag. Let mpv decide how to handle
            log("Unrecognized flag for mpv 'screenshot' command: '\(flag)'", level: .warning)
            canUseYINAScreenshot = false
          }
        }
      }

      if !canUseYINAScreenshot {
        mpv.performOrdered([.command(keyBinding.action)]) { [weak self] error in
          if error < 0 { self?.log("Screenshot command failed (\(error))", level: .error) }
        }
        return true
      }
    }

    if commandFlags.isEmpty {
      let includeSubtitles = Preference.bool(for: .screenshotIncludeSubtitle)
      commandFlags.append(includeSubtitles ? "subtitles" : "video")
    }

    mpv.asyncCommand(.screenshot, args: commandFlags, replyUserdata: MPVController.UserData.screenshot)
    return true
  }

  /// Initializes and returns an image object with the contents of the specified URL.
  ///
  /// At this time, the normal [NSImage](https://developer.apple.com/documentation/appkit/nsimage/1519907-init)
  /// initializer will fail to create an image object if the image file was encoded in [JPEG XL](https://jpeg.org/jpegxl/) format.
  /// In older versions of macOS this will also occur if the image file was encoded in [WebP](https://en.wikipedia.org/wiki/WebP/)
  /// format. As these are supported formats for screenshots this method will fall back to using FFmpeg to create the `NSImage` if
  /// the normal initializer fails to return an object.
  /// - Parameter url: The URL identifying the image.
  /// - Returns: An initialized `NSImage` object or `nil` if the method cannot create an image representation from the contents
  ///       of the specified URL.
  private func createImage(_ url: URL) -> NSImage? {
    if let image = NSImage(contentsOf: url) {
      return image
    }
    // The following internal property was added to provide a way to disable the FFmpeg image
    // decoder should a problem be discovered by users running old versions of macOS.
    guard Preference.bool(for: .enableFFmpegImageDecoder) else { return nil }
    Logger.log("Using FFmpeg to decode screenshot: \(url)")
    return FFmpegController.createNSImage(withContentsOf: url)
  }

  func screenshotCallback() {
    let saveToFile = Preference.bool(for: .screenshotSaveToFile)
    let saveToClipboard = Preference.bool(for: .screenshotCopyToClipboard)
    guard saveToFile || saveToClipboard else { return }
    log("Screenshot done: saveToFile=\(saveToFile), saveToClipboard=\(saveToClipboard)", level: .verbose)

    mpv.getPropertiesAsync([MPVOption.Screenshot.screenshotDir]) { [weak self] values in
      guard let self, let folder = values[MPVOption.Screenshot.screenshotDir] as? String else { return }
      self.processScreenshot(in: folder, saveToFile: saveToFile, saveToClipboard: saveToClipboard)
    }
  }

  private func processScreenshot(in imageFolder: String, saveToFile: Bool, saveToClipboard: Bool) {
    guard let lastScreenshotURL = Utility.getLatestScreenshot(from: imageFolder) else { return }
    if saveToClipboard, let image = createImage(lastScreenshotURL) {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.writeObjects([image])
    }
    if !saveToFile {
      try? FileManager.default.removeItem(at: lastScreenshotURL)
    }
  }

  /// Invoke the [mpv](https://mpv.io/manual/stable/) A-B loop command.
  ///
  /// The A-B loop command cycles mpv through these states:
  /// - Cleared (looping disabled)
  /// - A loop point set
  /// - B loop point set (looping enabled)
  ///
  /// When the command is first invoked it sets the A loop point to the timestamp of the current frame. When the command is invoked
  /// a second time it sets the B loop point to the timestamp of the current frame, activating looping and causing mpv to seek back to
  /// the A loop point. When the command is invoked again both loop points are cleared (set to zero) and looping stops.
  func abLoop() {
    guard let identity = transport.media else { return }
    mpv.performOrdered([.command(["ab-loop"])]) { [weak self] error in
      guard let self, error >= 0, self.transport.media == identity else { return }
      let options = [MPVOption.PlaybackControl.abLoopA, MPVOption.PlaybackControl.abLoopB]
      self.mpv.getPropertiesAsync(options, forMedia: identity) { [weak self] values in
        guard let self, self.transport.media == identity, !values.isEmpty else { return }
        self.abLoopAValue = Self.optionDouble(values[MPVOption.PlaybackControl.abLoopA])
        self.abLoopBValue = Self.optionDouble(values[MPVOption.PlaybackControl.abLoopB])
        self.syncAbLoop()
      }
    }
  }

  /// Synchronize YINA with the state of the [mpv](https://mpv.io/manual/stable/) A-B loop command.
  func syncAbLoop() {
    // Obtain the values of the ab-loop-a and ab-loop-b options representing the A & B loop points.
    let a = abLoopA
    let b = abLoopB
    if a == 0 {
      if b == 0 {
        // Neither point is set, the feature is disabled.
        info.abLoopStatus = .cleared
      } else {
        // The B loop point is set without the A loop point having been set. This is allowed by mpv
        // but YINA is not supposed to allow mpv to get into this state, so something has gone
        // wrong. This is an internal error. Log it and pretend that just the A loop point is set.
        log("Unexpected A-B loop state, ab-loop-a is \(a) ab-loop-b is \(b)", level: .error)
        info.abLoopStatus = .aSet
      }
    } else {
      // A loop point has been set. B loop point must be set as well to activate looping.
      info.abLoopStatus = b == 0 ? .aSet : .bSet
    }
    log("Synchronized info.abLoopStatus \(info.abLoopStatus)")

    // If window is not loaded the play slider knobs can't be synchronized.
    guard mainWindow.loaded, info.state.active else { return }
    // The play slider has knobs representing the loop points, make insure the slider is in sync.
    mainWindow.syncSlider()
  }

  func togglePlaylistLoop() {
    loopModeBeforeShortFileAutoLoop = nil
    let loopMode = getLoopMode()
    if loopMode == .playlist {
      setLoopMode(.off)
    } else {
      setLoopMode(.playlist)
    }
  }

  func toggleFileLoop() {
    loopModeBeforeShortFileAutoLoop = nil
    let loopMode = getLoopMode()
    if loopMode == .file {
      setLoopMode(.off)
    } else {
      setLoopMode(.file)
    }
  }

  private var loopFileStatus: String?
  private var loopPlaylistStatus: String?

  func getLoopMode() -> LoopMode {
    if loopFileStatus == "inf" || loopFileStatus.flatMap(Int.init).map({ $0 != 0 }) == true {
      return .file
    }
    if loopPlaylistStatus == "inf" || loopPlaylistStatus == "force" ||
        loopPlaylistStatus.flatMap(Int.init).map({ $0 != 0 }) == true {
      return .playlist
    }
    return .off
  }

  func loopModesChanged(_ name: String, value: String?) {
    if name == MPVOption.PlaybackControl.loopFile { loopFileStatus = value }
    else { loopPlaylistStatus = value }
    postNotification(.yinaLoopStatusChanged)
  }

  private func loopModeActions(_ newMode: LoopMode) -> [MPVAsyncClient.Action] {
    switch newMode {
    case .playlist:
      return [.set(MPVOption.PlaybackControl.loopPlaylist, .string("inf")),
              .set(MPVOption.PlaybackControl.loopFile, .string("no"))]
    case .file:
      return [.set(MPVOption.PlaybackControl.loopFile, .string("inf"))]
    case .off:
      return [.set(MPVOption.PlaybackControl.loopPlaylist, .string("no")),
              .set(MPVOption.PlaybackControl.loopFile, .string("no"))]
    }
  }

  func setLoopMode(_ newMode: LoopMode) {
    mpv.performOrdered(loopModeActions(newMode))
  }

  func nextLoopMode() {
    setLoopMode(getLoopMode().next())
  }

  func toggleShuffle() {
    mutatePlaylist({ [weak self] _ in
      guard let self else { return [] }
      return [.command([self.info.isShuffled ? "playlist-unshuffle" : "playlist-shuffle"])]
    }, completion: { [weak self] success in if success { self?.info.isShuffled.toggle() } })
  }

  func setVolume(_ volume: Double) {
    let isLocked = Preference.bool(for: .lockVolumeAt100)
    let constrainedVolume = isLocked ? 100 : volume.clamped(to: Self.minimumVolume...Self.maximumVolume)
    guard !isLocked || info.volume != constrainedVolume else { return }
    info.volume = constrainedVolume
    mpv.setAsync(MPVOption.Audio.volume, .double(constrainedVolume), coalescing: true)
    Preference.set(constrainedVolume, for: .softVolume)
  }

  func setTrack(_ index: Int, forType: MPVTrack.TrackType, automatic: Bool = false) {
    guard index >= 0 else { return }
    if forType == .secondSub {
      guard index == 0 || (info.subTracks.contains { $0.id == index } &&
                          TrackSelectionPolicy.canSelectSubtitle(index, otherSelected: info.sid)) else { return }
      // A selected secondary track should be visible immediately; off is a
      // real selection state, including when no subtitle track remains.
      if !automatic { toggleSecondSubVisibility(index > 0) }
    } else if forType == .sub, index > 0, index == info.secondSid {
      setTrack(0, forType: .secondSub, automatic: true)
    }
    if forType == .sub {
      if automatic { pendingAutomaticSubtitleID = index }
      else { rememberSubtitleSelection(index) }
    }
#if DEBUG
    if forType == .video {
      os_log("player=%{public}d requested_video_track=%{public}d",
             log: Self.mediaOpeningLog, type: .default, playerNumber, index)
    }
#endif
    finishSubtitleDissolve()
    let name: String
    switch forType {
    case .audio:
      name = MPVOption.TrackSelection.aid
    case .video:
      name = MPVOption.TrackSelection.vid
    case .sub:
      name = MPVOption.TrackSelection.sid
    case .secondSub:
      name = MPVOption.Subtitles.secondarySid
    }
    // Track observers apply the confirmed selection and any language pairing.
    mpv.setAsync(name, .integer(Int64(index)))
  }

  func setSpeed(_ speed: Double) {
    let speed = max(AppData.mpvMinPlaybackSpeed, speed)
    sharedShowCorrectionRate = nil
    sharedPlaybackControlChanged(.rate(speed))
    mpv.setAsync(MPVOption.PlaybackControl.speed, .double(speed), coalescing: true)
  }

  private var sharedShowCorrectionRate: Double?

  func setSharedShowCorrectionRate(_ rate: Double) {
    sharedShowCorrectionRate = rate
    mpv.setAsync(MPVOption.PlaybackControl.speed, .double(rate), coalescing: true)
  }

  func setVideoAspect(_ aspect: String) {
    if Regex.aspect.matches(aspect) {
      mpv.setAsync(MPVOption.Video.videoAspectOverride, .string(aspect))
      info.unsureAspect = aspect
    } else {
      mpv.setAsync(MPVOption.Video.videoAspectOverride, .string("-1"))
      // if not a aspect string, set aspect to default, and also the info string.
      info.unsureAspect = "Default"
    }
  }

  func setVideoRotate(_ degree: Int) {
    guard AppData.rotations.contains(degree) else { return }
    mpv.setAsync(MPVOption.Video.videoRotate, .integer(Int64(degree)))
  }

  func setFlip(_ enable: Bool) {
    if enable, info.flipFilter == nil {
      let filter = MPVFilter.flip()
      filter.label = Constants.FilterName.flip
      addFilter(filter.stringFormat, to: MPVProperty.vf)
    } else if !enable, let filter = info.flipFilter {
      removeFilter(filter, from: MPVProperty.vf)
    }
  }

  func setMirror(_ enable: Bool) {
    if enable, info.mirrorFilter == nil {
      let filter = MPVFilter.mirror()
      filter.label = Constants.FilterName.mirror
      addFilter(filter.stringFormat, to: MPVProperty.vf)
    } else if !enable, let filter = info.mirrorFilter {
      removeFilter(filter, from: MPVProperty.vf)
    }
  }

  func toggleDeinterlace(_ enable: Bool) {
    mpv.setAsync(MPVOption.Video.deinterlace, .flag(enable))
  }

  func toggleHardwareDecoding(_ enable: Bool) {
    let value = String(describing: Preference.enum(for: .hardwareDecoder) as
                       Preference.HardwareDecoderOption)
    mpv.setAsync(MPVOption.Video.hwdec, .string(enable ? value : "no"))
  }

  enum VideoEqualizerType {
    case brightness, contrast, saturation, gamma, hue
  }

  func setVideoEqualizer(forOption option: VideoEqualizerType, value: Int) {
    let optionName: String
    switch option {
    case .brightness:
      optionName = MPVOption.Equalizer.brightness
    case .contrast:
      optionName = MPVOption.Equalizer.contrast
    case .saturation:
      optionName = MPVOption.Equalizer.saturation
    case .gamma:
      optionName = MPVOption.Equalizer.gamma
    case .hue:
      optionName = MPVOption.Equalizer.hue
    }
    mpv.setAsync(optionName, .integer(Int64(value)), coalescing: true)
  }

  func loadExternalVideoFile(_ url: URL) {
    mpv.performOrdered([.command(["video-add", url.path])]) { code in
      if code < 0 {
        self.log("Unsupported video: \(url.path)", level: .error)
        DispatchQueue.main.async {
          Utility.showAlert("unsupported_video")
        }
      }
    }
  }

  func loadExternalAudioFile(_ url: URL) {
    mpv.performOrdered([.command(["audio-add", url.path])]) { code in
      if code < 0 {
        self.log("Unsupported audio: \(url.path)", level: .error)
        DispatchQueue.main.async {
          Utility.showAlert("unsupported_audio")
        }
      }
    }
  }

  /// Shows the Font Chooser window to select a new font for the player
  func chooseSubFont() {
    guard info.state.active else { return }
    let subFont = Preference.string(for: .subTextFont)
    Utility.quickFontPickerWindow(selecting: subFont) { [self] result in
      if let result {
        setSubFont(result)
      }
    }
  }

  func toggleSubVisibility(_ set: Bool? = nil) {
    guard info.state.active || info.state == .idle else { return }
    // The initial mpv visibility event can arrive before playback becomes active. Never base
    // a toggle on a stale UI cache; during a dissolve, use its logical destination instead.
    let currentState = subtitleDissolve.targetVisibility ?? info.isSubVisible
    let newState = set ?? !currentState
    requestSubtitleVisibility(newState)
    Preference.set(newState, for: .subVisibility)
  }

  /// Shared by the keyboard, menu, Quick Settings and preference observer.
  func requestSubtitleVisibility(_ visible: Bool) {
    assert(Thread.isMainThread)
    if info.state == .idle {
      // Keep mpv's next-file default in sync even when no playback window is open.
      mpv.setAsync(MPVOption.Subtitles.subVisibility, .flag(visible))
      info.isSubVisible = visible
      return
    }
    guard info.state.active else { return }
    if subtitleDissolve.targetVisibility == visible { return }
    if mpv.primarySubtitlePresentationSuppressed {
      subVisibilityChanged(visible)
      mpv.setAsync(MPVOption.Subtitles.subVisibility, .flag(visible))
      return
    }
    if subtitleDissolve.targetVisibility == nil,
       info.isSubVisible == visible {
      subVisibilityChanged(visible)
      return
    }

    let codec = info.currentTrack(.sub)?.codec ?? ""
    let plainText = ["subrip", "srt", "text", "webvtt", "mov_text"].contains(codec)
    let styledText = ["ass", "ssa"].contains(codec)
    let hasVisibleSecondary = (info.secondSid ?? 0) > 0 && info.isSecondSubVisible
    let canAnimate = info.state.loaded && (plainText || styledText) && !hasVisibleSecondary &&
      !Preference.bool(for: .disableAnimations) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion &&
      !subtitleText.isEmpty

    subVisibilityChanged(visible)
    if canAnimate, subtitleDissolve.animate(to: visible, requiresStyleOverride: styledText) { return }
    finishSubtitleDissolve()
    mpv.setAsync(MPVOption.Subtitles.subVisibility, .flag(visible))
  }

  func subtitleVisibilityReportedByMPV(_ visible: Bool) {
    guard subtitleDissolve.targetVisibility == nil, info.state.active || info.state == .idle else { return }
    // A queued animation observation can arrive after its exact final write.
    // Confirm without holding AppKit up on the engine.
    mpv.getPropertiesAsync([MPVOption.Subtitles.subVisibility]) { [weak self] values in
      guard let self, self.subtitleDissolve.targetVisibility == nil,
            !self.mpv.primarySubtitlePresentationSuppressed,
            self.info.state.active || self.info.state == .idle,
            values[MPVOption.Subtitles.subVisibility] as? Bool == visible else { return }
      self.subVisibilityChanged(visible)
    }
  }

  func toggleSecondSubVisibility(_ set: Bool? = nil) {
    finishSubtitleDissolve()
    let newState = set ?? !info.isSecondSubVisible
    Preference.set(newState, for: .secondarySubVisibility)
    secondSubVisibilityChanged(newState)
    mpv.setAsync(MPVOption.Subtitles.secondarySubVisibility, .flag(newState))
  }

  func loadExternalSubFile(_ url: URL, delay: Bool = false, suppressError: Bool = false) {
    var track: MPVTrack?
    info.$subTracks.withLock { track = $0.first(where: { $0.externalFilename == url.path }) }
    if let track {
      mpv.performOrdered([.command(["sub-reload", String(track.id)])])
      return
    }

    mpv.performOrdered([.command(["sub-add", url.path])]) { code in
      if code < 0 {
        self.log("Unsupported sub: \(url.path)", level: .error)
        // only show alert when the subtitle is added manually
        guard !suppressError else { return }
        // if another modal panel is shown, popping up an alert now will cause some infinite loop.
        if delay {
          DispatchQueue.main.asyncAfter(deadline: DispatchTime.now() + 0.5) {
            Utility.showAlert("unsupported_sub")
          }
        } else {
          DispatchQueue.main.async {
            Utility.showAlert("unsupported_sub")
          }
        }
      }
    }
  }

  func reloadAllSubs() {
    let currentSubName = info.currentTrack(.sub)?.externalFilename
    let actions: [MPVAsyncClient.Action] = info.subTracks.map { .command(["sub-reload", String($0.id)]) }
    let identity = transport.media
    mpv.performOrdered(actions) { [weak self] error in
      guard let self, self.transport.media == identity else { return }
      if error < 0 { self.log("Failed reloading subtitles: error code \(error)", level: .error) }
      self.trackListChanged { [weak self] in
        guard let self,
              let currentSub = self.info.subTracks.first(where: { $0.externalFilename == currentSubName }) else { return }
        self.setTrack(currentSub.id, forType: .sub)
      }
    }
  }

  func setAudioDelay(_ delay: Double) {
    mpv.setAsync(MPVOption.Audio.audioDelay, .double(delay), coalescing: true)
  }

  func setSubDelay(_ delay: Double, forPrimary: Bool = true) {
    guard delay.isFinite else { return }
    if !Thread.isMainThread {
      DispatchQueue.main.async { self.setSubDelay(delay, forPrimary: forPrimary) }
      return
    }
    let option = forPrimary ? MPVOption.Subtitles.subDelay : MPVOption.Subtitles.secondarySubDelay
    let request = subtitleTimingContext(forPrimary: forPrimary).map {
      subtitleTimingSession.edit(delay, context: $0, slot: forPrimary ? .primary : .secondary)
    }
    if let request { saveSubtitleTiming(delay, request: request) }
    if forPrimary { info.subDelay = delay } else { info.secondarySubDelay = delay }
    postNotification(.yinaSubDelayChanged)
    mpv.setAsync(option, .double(delay), coalescing: true)
    if let request { confirmSubtitleTiming(delay, request: request, option: option) }
  }

  private struct PlaylistMutation {
    let generation: UInt64
    let actions: ([[String: Any]]) -> [MPVAsyncClient.Action]?
    let completion: ((Bool) -> Void)?
  }

  private var playlistMutations: [PlaylistMutation] = []
  private var playlistMutationActive = false

  private func mutatePlaylist(_ actions: @escaping ([[String: Any]]) -> [MPVAsyncClient.Action]?,
                              completion: ((Bool) -> Void)? = nil) {
    guard info.state.active else { completion?(false); return }
    playlistMutations.append(PlaylistMutation(generation: transport.generation, actions: actions,
                                              completion: completion))
    runPlaylistMutation()
  }

  private func runPlaylistMutation() {
    guard !playlistMutationActive, !playlistMutations.isEmpty else { return }
    let mutation = playlistMutations.removeFirst()
    guard transport.generation == mutation.generation, info.state.active else {
      mutation.completion?(false)
      runPlaylistMutation()
      return
    }
    playlistMutationActive = true
    mpv.getPropertiesAsync([MPVProperty.playlist]) { [weak self] values in
      guard let self else { return }
      guard self.transport.generation == mutation.generation, self.info.state.active,
            let playlist = values[MPVProperty.playlist] as? [[String: Any]],
            let actions = mutation.actions(playlist) else {
        mutation.completion?(false)
        self.finishPlaylistMutation()
        return
      }
      self.performPlaylistActions(actions[...], mutation: mutation)
    }
  }

  private func performPlaylistActions(_ actions: ArraySlice<MPVAsyncClient.Action>, mutation: PlaylistMutation) {
    guard transport.generation == mutation.generation, info.state.active else {
      mutation.completion?(false)
      finishPlaylistMutation()
      return
    }
    guard let action = actions.first else {
      mutation.completion?(true)
      finishPlaylistMutation()
      return
    }
    mpv.performOrdered([action]) { [weak self] error in
      guard let self else { return }
      if error >= 0, actions.count == 1 {
        mutation.completion?(true)
        self.finishPlaylistMutation()
      } else if error >= 0 {
        self.performPlaylistActions(actions.dropFirst(), mutation: mutation)
      } else {
        self.log("Playlist mutation failed (\(error))", level: .warning)
        mutation.completion?(false)
        self.finishPlaylistMutation()
      }
    }
  }

  private func finishPlaylistMutation() {
    playlistMutationActive = false
    if info.state.active {
      getPlaylist { [weak self] in self?.postNotification(.yinaPlaylistChanged) }
    }
    runPlaylistMutation()
  }

  private func playlistAppend(_ path: String) -> MPVAsyncClient.Action {
    .command(["loadfile", path, "append"])
  }

  private func playlistMoveAction(_ from: Int, to: Int) -> MPVAsyncClient.Action {
    .command(["playlist-move", String(from), String(to)])
  }

  func addFolderFilesToPlaylist(_ paths: [String], currentPath: String, ticket: Int) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.backgroundQueueTicket == ticket,
            self.info.currentURL?.path == currentPath else { return }
      self.mutatePlaylist { [weak self] playlist in
        guard let self, self.backgroundQueueTicket == ticket,
              let current = playlist.firstIndex(where: { $0["current"] as? Bool == true }) else { return [] }
        let split = paths.firstIndex(of: currentPath) ?? paths.endIndex
        var actions: [MPVAsyncClient.Action] = []
        for (offset, path) in paths[..<split].enumerated() {
          actions.append(self.playlistAppend(path))
          actions.append(self.playlistMoveAction(playlist.count + offset, to: current + offset))
        }
        if split < paths.endIndex {
          actions.append(contentsOf: paths.dropFirst(split + 1).map(self.playlistAppend))
        }
        return actions
      }
    }
  }

  func playlistMove(_ from: Int, to: Int) {
    sharedShowLocalMediaChangeRequested()
    mutatePlaylist({ [weak self] _ in
      self.map { [$0.playlistMoveAction(from, to: to)] } ?? []
    }, completion: { [weak self] success in if success { self?.info.isShuffled = false } })
  }

  func playlistReorder(newPlaylist: [MPVPlaylistItem]) {
    let previous = info.playlist
    guard Set(previous) == Set(newPlaylist), previous != newPlaylist else { return }
    let desired = newPlaylist.compactMap { item in previous.firstIndex { $0 === item } }
    guard desired.count == previous.count else { return }
    sharedShowLocalMediaChangeRequested()
    mutatePlaylist({ [weak self] playlist in
      guard let self, playlist.compactMap({ $0["filename"] as? String }) == previous.map(\.filename) else { return [] }
      var positions = Array(previous.indices)
      var actions: [MPVAsyncClient.Action] = []
      for (destination, original) in desired.enumerated() {
        guard let source = positions.firstIndex(of: original), source != destination else { continue }
        actions.append(self.playlistMoveAction(source, to: destination))
        positions.insert(positions.remove(at: source), at: destination)
      }
      return actions
    }, completion: { [weak self] success in if success { self?.info.isShuffled = false } })
  }

  func addToPlaylist(paths: [String], at index: Int = -1) {
    guard !paths.isEmpty else { return }
    sharedShowLocalMediaChangeRequested()
    mutatePlaylist({ [weak self] playlist in
      guard let self else { return [] }
      var actions = paths.map(self.playlistAppend)
      if index >= 0 && index < playlist.count {
        actions += paths.indices.map { self.playlistMoveAction(playlist.count + $0, to: index + $0) }
      }
      return actions
    }, completion: { [weak self] success in if success { self?.info.isShuffled = false } })
  }

  func playlistRemove(_ index: Int) {
    guard index >= 0 else { return }
    playlistRemove(IndexSet(integer: index))
  }

  func playlistRemove(_ indexSet: IndexSet) {
    guard !indexSet.isEmpty else { return }
    sharedShowLocalMediaChangeRequested()
    mutatePlaylist({ playlist in
      indexSet.reversed().filter { $0 < playlist.count }.map { .command(["playlist-remove", String($0)]) }
    }, completion: { [weak self] success in if success { self?.info.isShuffled = false } })
  }

  func removeCurrentPlaylistEntry(completion: @escaping (Bool) -> Void) {
    sharedShowLocalMediaChangeRequested()
    let identity = transport.media
    mutatePlaylist({ [weak self] playlist in
      guard let self, self.transport.media == identity,
            let index = playlist.firstIndex(where: { $0["current"] as? Bool == true }) else { return nil }
      return [.command(["playlist-remove", String(index)])]
    }, completion: completion)
  }

  func clearPlaylist() {
    sharedShowLocalMediaChangeRequested()
    mutatePlaylist({ _ in [.command(["playlist-clear"])] },
                   completion: { [weak self] success in if success { self?.info.isShuffled = false } })
  }

  func playFileInPlaylist(_ pos: Int) {
    stepPlaylist(["playlist-play-index", String(pos)])
  }

  func navigateInPlaylist(nextMedia: Bool) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.navigateInPlaylist(nextMedia: nextMedia) }
      return
    }
    guard !mainWindow.interactiveMode.isActive else { return }
    if !nextMedia && info.$playlist.withLock({ $0.first?.isPlaying == true }) {
      cancelRemotePlaybackRecovery()
      sharedShowLocalMediaChangeRequested()
      seek(absoluteSecond: 0)
    } else {
      stepPlaylist([nextMedia ? "playlist-next" : "playlist-prev"])
    }
  }

  func stepPlaylist(_ arguments: [String]) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.stepPlaylist(arguments) }
      return
    }
    guard info.state.active, !mainWindow.interactiveMode.isActive else { return }
    cancelRemotePlaybackRecovery()
    sharedShowLocalMediaChangeRequested()
    mainWindow.videoView.displayActive()
    transport.step(arguments)
    runTransport()
  }

  @discardableResult
  func playChapter(_ pos: Int) -> MPVChapter? {
    log("Seeking to chapter \(pos)", level: .verbose)
    let chapters = info.chapters
    guard pos < chapters.count else {
      return nil
    }
    let chapter = chapters[pos]
    submitSeek(["seek", String(chapter.time.second), "absolute"])
    resume()
    // need to update time pos
    syncUITime()
    return chapter
  }

  func setCrop(fromString str: String) {
    guard let width = info.videoWidth, let height = info.videoHeight else { return }
    guard let aspect = Aspect(string: str) else { removeCropFilter(); return }
    let cropped = NSMakeSize(CGFloat(width), CGFloat(height)).crop(withAspect: aspect)
    let filter = MPVFilter.crop(w: Int(cropped.width), h: Int(cropped.height), x: nil, y: nil)
    setCrop(fromFilter: filter) { [weak self] success in
      if success { self?.info.unsureCrop = str }
    }
  }

  func setCrop(fromFilter filter: MPVFilter, completion: @escaping (Bool) -> Void = { _ in }) {
    filter.label = Constants.FilterName.crop
    addFilter(filter.stringFormat, to: MPVProperty.vf, completion: completion)
  }

  /// Remove the crop filter managed by YINA.
  func removeCropFilter() {
    guard let filter = info.cropFilter else { return }
    removeFilter(filter, from: MPVProperty.vf) { [weak self] success in
      if success { self?.info.unsureCrop = "None" }
    }
  }

  private(set) var autoGainState = PlaybackAutoGainState.off {
    didSet { if oldValue != autoGainState { postNotification(.yinaAutoGainChanged) } }
  }
  private var gainScan: BlockOperation?
  private var measuredGains: [Int: Double] = [:]
  private var gainBeforeAdjustment: Double?

  private func resetAutoGain(restore: Bool) {
    gainScan?.cancel()
    gainScan = nil
    if restore, let original = gainBeforeAdjustment {
      mpv.performOrdered([.set("file-local-options/volume-gain", .double(original))])
    }
    gainBeforeAdjustment = nil
    autoGainState = .off
  }

  func toggleAutoGain() {
    if autoGainState != .off && autoGainState != .unavailable {
      resetAutoGain(restore: true)
      return
    }
    guard let media = transport.media, info.state.loaded, let track = info.currentTrack(.audio),
          let url = info.currentURL else { return }
    let scan = BlockOperation()
    gainScan = scan
    autoGainState = .measuring(0)
    let path = track.externalFilename ?? (url.isFileURL ? url.path : nil)
    let aid = track.isExternal ? 1 : track.id
    let gainKey = MPVProperty.currentTracksAudioReplaygainTrackGain
    let peakKey = MPVProperty.currentTracksAudioReplaygainTrackPeak
    mpv.getStringsAsync(["volume-gain", "replaygain", gainKey, peakKey]) { [weak self] values in
      guard let self, self.gainScan === scan, self.transport.media == media else { return }
      guard let original = values["volume-gain"].flatMap(Double.init) else {
        self.autoGainState = .unavailable
        return
      }
      let apply: (Double) -> Void = { [weak self, weak scan] measured in
        guard let self, let scan, self.gainScan === scan, self.transport.media == media, self.info.aid == track.id else { return }
        guard measured.isFinite else { self.autoGainState = .unavailable; return }
        let target = max(original, measured)
        self.gainBeforeAdjustment = original
        self.mpv.performOrdered([.set("file-local-options/volume-gain", .double(target))]) { [weak self] status in
          guard let self, self.gainScan === scan else { return }
          self.gainScan = nil
          if status < 0 { self.gainBeforeAdjustment = nil }
          self.autoGainState = status >= 0 ? .applied(target - original) : .unavailable
        }
      }
      if let gain = values[gainKey].flatMap(Double.init), let peak = values[peakKey].flatMap(Double.init),
         gain.isFinite, peak.isFinite, peak > 0 {
        apply(values["replaygain"] == "no" ? max(0, min(12, gain, -1 - 20 * log10(peak))) : original)
        return
      }
      if let cached = self.measuredGains[track.id] { apply(cached); return }
      guard let path else { self.autoGainState = .unavailable; return }
      scan.addExecutionBlock { [weak self, weak scan] in
        let gain = YINAMeasureAudioGain(path, Int64(aid), { scan?.isCancelled != false }) { percent in
          DispatchQueue.main.async { [weak self, weak scan] in
            guard let self, let scan, self.gainScan === scan else { return }
            self.autoGainState = .measuring(Int(percent))
          }
        }
        DispatchQueue.main.async { [weak self, weak scan] in
          guard let self, let scan, self.gainScan === scan else { return }
          if gain.isFinite { self.measuredGains[track.id] = gain }
          apply(gain)
        }
      }
      DispatchQueue.global(qos: .utility).async { scan.start() }
    }
  }

  func setAudioEq(fromGains gains: [Double]) {
    let freqList = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    guard gains.count == freqList.count, gains.allSatisfy({ $0.isFinite }) else { return }
    enqueueFilterOperation(key: "audio-equalizer") { player, identity, done in
      // Only construct filters that survive pending-operation coalescing.
      let paramString = freqList.enumerated().map { (index, freq) in
        "equalizer=f=\(freq):t=h:width=\(Double(freq) / 1.224744871):g=\(gains[index])"
      }.joined(separator: ",")
      let filter = MPVFilter(name: "lavfi", label: Constants.FilterName.audioEq, paramString: "[\(paramString)]")
      player.performFilterMutation([.command(["af", "add", filter.stringFormat])], identity: identity, completion: done)
    }
  }

  private struct FilterOperation {
    let identity: PlaybackTransport.Media
    let key: String?
    let apply: (PlayerCore, PlaybackTransport.Media, @escaping (Bool) -> Void) -> Void
    let completion: (Bool) -> Void
  }

  private var filterOperations: [FilterOperation] = []
  private var filterOperationActive = false

  private func enqueueFilterOperation(key: String? = nil, completion: @escaping (Bool) -> Void = { _ in },
                                      apply: @escaping (PlayerCore, PlaybackTransport.Media, @escaping (Bool) -> Void) -> Void) {
    guard info.state.loaded, let identity = transport.media else { completion(false); return }
    let operation = FilterOperation(identity: identity, key: key, apply: apply, completion: completion)
    if let key, filterOperations.last?.identity == identity, filterOperations.last?.key == key {
      filterOperations[filterOperations.count - 1] = operation
    } else {
      filterOperations.append(operation)
    }
    runFilterOperation()
  }

  private func runFilterOperation() {
    guard !filterOperationActive, !filterOperations.isEmpty else { return }
    let operation = filterOperations.removeFirst()
    guard info.state.loaded, transport.media == operation.identity else {
      operation.completion(false)
      runFilterOperation()
      return
    }
    filterOperationActive = true
    operation.apply(self, operation.identity) { [weak self] success in
      guard let self else { operation.completion(false); return }
      self.filterOperationActive = false
      operation.completion(success)
      self.runFilterOperation()
    }
  }

  func addFilter(_ filter: String, to property: String, completion: @escaping (Bool) -> Void = { _ in }) {
    enqueueFilterOperation(completion: completion) { player, identity, done in
      player.addFilter(filter, to: property, identity: identity, completion: done)
    }
  }

  private func addFilter(_ filter: String, to property: String, identity: PlaybackTransport.Media,
                         completion: @escaping (Bool) -> Void) {
    let add: MPVAsyncClient.Action = .command([property, "add", filter])
    if property != MPVProperty.vf {
      performFilterMutation([add], identity: identity, completion: completion)
      return
    }

    mpv.getPropertiesAsync([MPVProperty.hwdec], forMedia: identity) { [weak self] values in
      guard let self, self.transport.media == identity, !values.isEmpty else { completion(false); return }
      var actions: [MPVAsyncClient.Action] = []
      if values[MPVProperty.hwdec] as? String == "auto" {
        guard let decoder = self.chooseCompatibleFilterDecoder(),
              self.transport.media == identity else { completion(false); return }
        actions.append(.set(MPVProperty.hwdec, .string(decoder.description)))
        Preference.set(decoder.rawValue, for: .hardwareDecoder)
      }
      actions.append(add)
      self.performFilterMutation(actions, identity: identity, completion: completion)
    }
  }

  private func chooseCompatibleFilterDecoder() -> Preference.HardwareDecoderOption? {
    let panel = NSAlert()
    panel.messageText = NSLocalizedString("alert.title_warning", comment: "Warning")
    panel.informativeText = NSLocalizedString("alert.filter_hwdec.message", comment: "")
    panel.addButton(withTitle: NSLocalizedString("alert.filter_hwdec.turn_off", comment: "Turn off hardware decoding"))
    panel.addButton(withTitle: NSLocalizedString("alert.filter_hwdec.use_copy", comment: "Switch to Auto(Copy)"))
    panel.addButton(withTitle: NSLocalizedString("alert.filter_hwdec.abort", comment: "Abort"))
    switch panel.runModal() {
    case .alertFirstButtonReturn: return .disabled
    case .alertSecondButtonReturn: return .autoCopy
    default: return nil
    }
  }

  func removeFilter(_ filter: MPVFilter, from property: String, at index: Int? = nil,
                    completion: @escaping (Bool) -> Void = { _ in }) {
    if let index {
      enqueueFilterOperation(completion: completion) { player, identity, done in
        player.removeFilter(filter, from: property, at: index, identity: identity, completion: done)
      }
    } else {
      removeFilter(filter.label.map { "@" + $0 } ?? filter.stringFormat, from: property, completion: completion)
    }
  }

  private func removeFilter(_ filter: MPVFilter, from property: String, at index: Int,
                            identity: PlaybackTransport.Media, completion: @escaping (Bool) -> Void) {
    mpv.removeFilter(property, index, expected: filter, forMedia: identity) { [weak self] success in
      guard let self, self.transport.media == identity else { completion(false); return }
      self.refreshFilterSnapshot { completion(success) }
    }
  }

  func removeFilter(_ filter: String, from property: String, completion: @escaping (Bool) -> Void = { _ in }) {
    enqueueFilterOperation(completion: completion) { player, identity, done in
      player.performFilterMutation([.command([property, "remove", filter])], identity: identity, completion: done)
    }
  }

  func toggleFilter(_ filter: MPVFilter, in property: String, completion: @escaping (Bool) -> Void) {
    enqueueFilterOperation(completion: completion) { player, identity, done in
      player.refreshFilterSnapshot { [weak player] in
        guard let player, player.transport.media == identity else { done(false); return }
        let filters = player.filters(for: property)
        if let index = filters.firstIndex(of: filter) {
          player.removeFilter(filters[index], from: property, at: index, identity: identity, completion: done)
        } else {
          player.addFilter(filter.stringFormat, to: property, identity: identity, completion: done)
        }
      }
    }
  }

  func replaceFilter(_ previous: MPVFilter, with replacement: MPVFilter, in property: String, at index: Int,
                     completion: @escaping (Bool) -> Void) {
    enqueueFilterOperation(completion: completion) { player, identity, done in
      player.refreshFilterSnapshot { [weak player] in
        guard let player, player.transport.media == identity else { done(false); return }
        var filters = player.filters(for: property)
        guard filters.indices.contains(index), filters[index] == previous else { done(false); return }
        filters[index] = replacement
        let argument = filters.map(\.stringFormat).joined(separator: ",")
        player.performFilterMutation([.command([property, "set", argument])], identity: identity, completion: done)
      }
    }
  }

  func filters(for property: String) -> [MPVFilter] {
    property == MPVProperty.vf ? cachedVideoFilters : cachedAudioFilters
  }

  private func performFilterMutation(_ actions: [MPVAsyncClient.Action], identity: PlaybackTransport.Media,
                                     completion: @escaping (Bool) -> Void) {
    guard transport.media == identity, info.state.loaded else { completion(false); return }
    mpv.performOrdered(actions) { [weak self] error in
      guard let self, self.transport.media == identity else { completion(false); return }
      if error < 0 { self.log("Filter operation failed (\(error))", level: .warning) }
      self.refreshFilterSnapshot { completion(error >= 0) }
    }
  }

  /// Return the list of audio devices.
  ///
  /// This function obtains the list of audio devices from mpv using the
  /// [audio-device-list](https://mpv.io/manual/stable/#command-interface-audio-device-list) property. It then
  /// filters out audio devices that are not applicable based on the current YINA audio output driver setting
  /// (`audioDriverEnableAVFoundation`) and returns the results as a list of `MPVAudioDevice` objects.
  ///
  /// A mpv audio device is tied to a specific audio output driver (with the exception of the `auto` pseudo device). Thus an individual
  /// audio device appears twice in the list, once for the `coreaudio` driver and once for the `avfoundation` driver. This allows
  /// you to select both an audio device and a driver at the same time when setting the
  /// [--audio-device](https://mpv.io/manual/stable/#options-audio-device) mpv option. The documentation for
  /// [--audio-device](https://mpv.io/manual/stable/#options-audio-device) contains this caution:
  /// ```
  /// However, the --ao option will strictly force a specific AO. To avoid confusion, don't use --ao
  /// and --audio-device together.
  /// ```
  /// What the manual means by confusion is that if [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao)
  /// has been set to a specific audio output driver and
  /// [--audio-device](https://mpv.io/manual/stable/#options-audio-device) is then set to an audio device for a
  /// driver that is not contained in the list of drivers specified by
  /// [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao) then mpv will not be able to use that audio
  /// device and will fall back to the default audio device.
  ///
  /// YINA sets [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao) to either `coreaudio` or
  /// `avfoundation` based on the YINA `audioDriverEnableAVFoundation` setting. This is intentional as the
  /// `avfoundation` driver is experimental and has some problems that still need to be resolved. We want the user to explicitly
  /// choose to use the `avfoundation` driver, not accidentally choose it when selecting an audio output device.
  ///
  /// The [audio-device-list](https://mpv.io/manual/stable/#command-interface-audio-device-list) property
  /// returns the full list of audio devices regardless of the
  /// [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao) setting. Thus YINA must filter the list and
  /// remove audio devices tied to an audio output device that is not configured in
  /// [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao).
  /// - Returns: An array of `MPVAudioDevice` objects  that identify the available audio devices.
  private(set) var cachedAudioDevices: [MPVAudioDevice] = []
  private(set) var cachedAudioDevice = "auto"
  private var audioDeviceRequestActive = false
  private var audioDeviceRefreshRequested = false
  private var audioDeviceReconcileRequested = false
  private var pendingAudioDevice: String?
  private var audioDeviceCompletions: [() -> Void] = []

  func refreshAudioDeviceSnapshot(reconcile: Bool = false, completion: (() -> Void)? = nil) {
    if let completion { audioDeviceCompletions.append(completion) }
    audioDeviceRefreshRequested = true
    audioDeviceReconcileRequested = audioDeviceReconcileRequested || reconcile
    runAudioDeviceRequest()
  }

  func setAudioDevice(_ name: String, completion: (() -> Void)? = nil) {
    if let completion { audioDeviceCompletions.append(completion) }
    pendingAudioDevice = name
    audioDeviceRefreshRequested = true
    runAudioDeviceRequest()
  }

  private func runAudioDeviceRequest() {
    guard !audioDeviceRequestActive else { return }
    guard info.state != .shuttingDown, info.state != .shutDown else {
      pendingAudioDevice = nil
      finishAudioDeviceRequests()
      return
    }
    if let name = pendingAudioDevice {
      pendingAudioDevice = nil
      audioDeviceRequestActive = true
      mpv.performOrdered([.set(MPVProperty.audioDevice, .string(name))]) { [weak self] error in
        guard let self else { return }
        self.audioDeviceRequestActive = false
        if error < 0 { self.log("Could not select audio device \(name) (\(error))", level: .warning) }
        self.runAudioDeviceRequest()
      }
      return
    }
    guard audioDeviceRefreshRequested else { finishAudioDeviceRequests(); return }

    let reconcile = audioDeviceReconcileRequested
    audioDeviceRefreshRequested = false
    audioDeviceReconcileRequested = false
    audioDeviceRequestActive = true
    mpv.getPropertiesAsync([MPVProperty.audioDeviceList, MPVProperty.audioDevice, MPVProperty.currentAo]) { [weak self] values in
      guard let self else { return }
      self.audioDeviceRequestActive = false
      // If a selection arrived while reading, settle it before publishing the list.
      if self.pendingAudioDevice == nil, self.info.state != .shuttingDown, self.info.state != .shutDown {
        self.applyAudioDeviceSnapshot(values, reconcile: reconcile)
      }
      self.runAudioDeviceRequest()
    }
  }

  private func applyAudioDeviceSnapshot(_ values: [String: Any], reconcile: Bool) {
    let listedDevices = values[MPVProperty.audioDeviceList] as? [[String: String]]
    let avFoundation = Preference.bool(for: .audioDriverEnableAVFoundation)
    let ignoredDriver = avFoundation ? "coreaudio" : "avfoundation"
    if let listedDevices {
      cachedAudioDevices = listedDevices.compactMap { entry in
        guard let name = entry["name"] else { return nil }
        let device = MPVAudioDevice(desc: entry["description"] ?? "", name: name)
        return device.driver == ignoredDriver ? nil : device
      }
    }
    guard let selected = values[MPVProperty.audioDevice] as? String else { return }
    cachedAudioDevice = selected
    guard reconcile, selected != "auto", listedDevices != nil,
          !cachedAudioDevices.contains(where: { $0.name == selected }) else { return }

    let device = MPVAudioDevice(desc: "", name: selected)
    let driver = values[MPVProperty.currentAo] as? String ?? (avFoundation ? "avfoundation" : "coreaudio")
    let replacement = MPVAudioDevice(device, driver).name
    pendingAudioDevice = cachedAudioDevices.contains { $0.name == replacement } ? replacement : "auto"
    audioDeviceRefreshRequested = true
  }

  private func finishAudioDeviceRequests() {
    let completions = audioDeviceCompletions
    audioDeviceCompletions.removeAll()
    completions.forEach { $0() }
  }

  /// Applies a transient subtitle scale preview to this player only.
  func previewSubScale(_ scale: Double) {
    mpv.setAsync(MPVOption.Subtitles.subScale, .double(scale.clamped(to: SubtitleScale.range)), coalescing: true)
  }

  func setSubScale(_ scale: Double) {
    let value = scale.clamped(to: SubtitleScale.range)
    info.subScale = value
    Preference.set(Float(value), for: .subScale)
  }

  /// Applies a transient subtitle position preview to this player only.
  func previewSubPos(_ pos: Int, forPrimary: Bool = true) {
    let option = forPrimary ? MPVOption.Subtitles.subPos : MPVOption.Subtitles.secondarySubPos
    mpv.setAsync(option, .integer(Int64(pos.clamped(to: 0...150))), coalescing: true)
  }

  func setSubPos(_ pos: Int, forPrimary: Bool = true) {
    let key: Preference.Key = forPrimary ? .subPos : .secondarySubPos
    Preference.set(Float(pos.clamped(to: 0...150)), for: key)
  }

  func setSubTextColor(_ colorString: String) {
    Preference.set(colorString, for: .subTextColorString)
  }

  func setSubTextSize(_ size: Double) {
    Preference.set(size, for: .subTextSize)
  }

  func setSubTextBold(_ bold: Bool) {
    Preference.set(bold, for: .subBold)
  }

  func setSubTextBorderColor(_ colorString: String) {
    Preference.set(colorString, for: .subBorderColorString)
  }

  func setSubTextBorderSize(_ size: Double) {
    Preference.set(size, for: .subBorderSize)
  }

  func setSubTextBgColor(_ colorString: String) {
    Preference.set(colorString, for: .subShadowColorString)
  }

  func setSubEncoding(_ encoding: String) {
    mpv.setAsync(MPVOption.Subtitles.subCodepage, .string(encoding))
    info.subEncoding = encoding
  }

  func setSubFont(_ font: String) {
    Preference.set(font, for: .subTextFont)
  }

  /// mpv consumes the previous watch-later file when resuming. Keep replacing it
  /// during playback so a crash never depends on the normal stop/quit path.
  func checkpointPlaybackPosition(force: Bool = false) {
    guard !isWaitingForRemoteMedia, cachedSavePositionOnQuit, info.state.loaded, !info.justStartedFile,
          !info.isSeeking, info.currentURL != nil else { return }
    if transport.eof {
      clearCompletedPlaybackCheckpoint()
      return
    }
    guard let position = info.videoPosition?.second,
          let token = playbackCheckpoint.begin(position: position,
            now: ProcessInfo.processInfo.systemUptime, force: force) else { return }
    mpv.asyncClient.command(["write-watch-later-config"]) { [weak self] error in
      guard let self, self.playbackCheckpoint.generation == token else { return }
      let pending = self.playbackCheckpoint.finish(token: token, success: error >= 0)
      if error < 0 {
        self.log("Playback position checkpoint failed (\(error))", level: .warning)
        if self.playbackCheckpoint.failures <= 2 {
          DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.playbackCheckpoint.generation == token,
                  self.playbackCheckpoint.failures > 0 else { return }
            self.checkpointPlaybackPosition(force: true)
          }
        }
      }
      if pending { self.checkpointPlaybackPosition(force: true) }
    }
  }

  func clearCompletedPlaybackCheckpoint() {
    guard cachedSavePositionOnQuit, info.state != .shuttingDown, info.state != .shutDown,
          let url = info.currentURL, playbackCheckpoint.finishMedia() else { return }
    if Preference.url(for: .iinaLastPlayedFilePath)?.standardizedFileURL == url.standardizedFileURL {
      Preference.set(0.0, for: .iinaLastPlayedFilePosition)
    }
    // Use the explicit path: the engine may already be advancing the playlist.
    let path = url.isFileURL ? url.path : url.absoluteString
    mpv.asyncClient.command(["delete-watch-later-config", path])
  }

  private func savePlaybackPosition(completion: @escaping () -> Void = {}) {
    finishSubtitleDissolve()
    let sharedMedia = info.currentURL
    let sharedPosition = info.videoPosition?.second
    let sharedDuration = info.videoDuration?.second
    // A stalled mpv read can outlive the application's termination timeout.
    // Publish the observed frame while the closing file still owns its identity.
    let bookmarkKey = info.mpvMd5
    let bookmarkDirectory = mpv.closingProgressDirectory
    func preservePosition(_ seconds: Double) {
      guard sharedMedia?.isFileURL == true, seconds.isFinite, seconds >= 0,
            let key = bookmarkKey, let directory = bookmarkDirectory else { return }
      do { try Utility.saveClosingProgress(seconds, key: key, directory: directory) }
      catch { log("Unable to preserve the closing playback position: \(error)", level: .warning) }
    }
    if cachedSavePositionOnQuit, info.state.loaded, !info.justStartedFile, !transport.eof,
       let seconds = sharedPosition {
      preservePosition(seconds)
    }
    let sharedGeneration = MainActor.assumeIsolated { sharedShow?.generationToken }
    let checkpointGeneration = playbackCheckpoint.generation
    let saveShared: (Double?, Double?) -> Void = { [weak self] position, duration in
      guard let sharedGeneration else { return }
      DispatchQueue.main.async { [weak self] in
        self?.sharedShow?.saveFinal(media: sharedMedia, position: position,
                                   duration: duration, sourceGeneration: sharedGeneration)
      }
    }
    guard cachedSavePositionOnQuit, info.state.loaded, !transport.eof,
          !isWaitingForRemoteMedia, let identity = transport.media else {
      // A disconnected remote session has no live engine position. Its
      // recovery target is the last confirmed playback position instead.
      if cachedSavePositionOnQuit, isWaitingForRemoteMedia, let url = sharedMedia,
         let position = sharedPosition, position.isFinite, position >= 0 {
        Preference.set(url, for: .iinaLastPlayedFilePath)
        Preference.set(position, for: .iinaLastPlayedFilePosition)
        info.setCachedVideoDurationAndProgress(url.path, (duration: sharedDuration, progress: position))
      }
      saveShared(sharedPosition, sharedDuration)
      DispatchQueue.main.async(execute: completion)
      return
    }

    // The UI's last observation may precede a pending seek. Read the engine
    // only after accepted mutations have completed, before stopping the file.
    mpv.asyncClient.flushLatest { [weak self] error in
      guard let self else { completion(); return }
      if error < 0 { self.log("Unable to flush playback settings (\(error))", level: .warning) }
      self.mpv.getPropertiesAsync([MPVProperty.path, MPVProperty.timePos, MPVProperty.duration],
                                  forMedia: identity) { [weak self] values in
        guard let self, self.playbackCheckpoint.generation == checkpointGeneration,
              self.info.currentURL == sharedMedia, values[MPVProperty.path] != nil else {
          completion()
          return
        }
        let position = (values[MPVProperty.timePos] as? Double).flatMap {
          $0.isFinite && $0 >= 0 ? $0 : nil
        }
        let duration = (values[MPVProperty.duration] as? Double).flatMap {
          $0.isFinite && $0 >= 0 ? $0 : nil
        } ?? sharedDuration
        if let url = sharedMedia, let position {
          Preference.set(url, for: .iinaLastPlayedFilePath)
          Preference.set(position, for: .iinaLastPlayedFilePosition)
          self.info.setCachedVideoDurationAndProgress(url.path, (duration: duration, progress: position))
        }
        saveShared(position ?? sharedPosition, duration)
        guard let position else { completion(); return }
        self.mpv.asyncClient.command(["write-watch-later-config"]) { [weak self] error in
          // mpv can successfully save track options without a start entry.
          if let self, self.playbackCheckpoint.generation == checkpointGeneration,
             self.info.currentURL == sharedMedia, let key = bookmarkKey, let directory = bookmarkDirectory,
             Utility.playbackProgressFromWatchLater(key, in: directory) == nil {
            preservePosition(position)
          }
          if error < 0 { self?.log("Unable to save the final playback position (\(error))", level: .warning) }
          completion()
        }
      }
    }
  }

  func getGeometry() -> GeometryDef? {
    cachedGeometry
  }

  /// Uses an mpv `on_before_start_file` hook to honor mpv's `shuffle` command via YINA CLI.
  ///
  /// There is currently no way to remove an mpv hook once it has been added, so to minimize potential impact and/or side effects
  /// when not in use:
  /// 1. Only add the mpv hook if `--mpv-shuffle` (or equivalent) is specified. Because this decision only happens at launch,
  /// there is no risk of adding the hook more than once per player.
  /// 2. Use `shufflePending` to decide if it needs to run again. Set to `false` after use, and check its value as early as possible.
  func addShufflePlaylistHook() {
    $shufflePending.withLock{ $0 = true }

    func callback(next: @escaping () -> Void) {
      var mustShuffle = false
      $shufflePending.withLock{ shufflePending in
        if shufflePending {
          mustShuffle = true
          shufflePending = false
        }
      }

      guard mustShuffle else {
        log("Triggered on_before_start_file hook, but no shuffle needed", level: .verbose)
        next()
        return
      }

      DispatchQueue.main.async { [self] in
        log("Running on_before_start_file hook: shuffling playlist")
        mpv.performOrdered([.command(["playlist-shuffle"])]) { [weak self] error in
          guard let self, error >= 0 else { next(); return }
          self.info.isShuffled = true
          // Submit the replacement then release the hook so mpv can start it.
          self.mpv.asyncClient.command(["playlist-play-index", "0"])
          next()
        }
      }
    }

    mpv.addHook(MPVHook.onBeforeStartFile, hook: MPVHookValue(withBlock: callback))
  }

  // MARK: - Listeners

  // IMPORTANT!
  // The listener methods expect to be called from MPVController on the main thread. Much of the
  // data used by these methods is read by the UI using the main thread. Standardizing on using the
  // main thread avoids thread data races without the need for locks. Also a few of the methods call
  // AppKit methods that require use of the main thread.

  /// A [MPV_EVENT_START_FILE](https://mpv.io/manual/stable/#command-interface-mpv-event-start-file)
  /// was received.
  /// - Important: The event may be received after YINA has started to stop and shutdown the core. The event must be ignored if
  ///         the player is no longer active.
  func fileStarted(path: String, identity: PlaybackTransport.Media) -> Bool {
    guard transport.fileStarted(identity, pauseWhenOpen: Preference.bool(for: .pauseWhenOpen)) else { return false }
    resetAutoGain(restore: false)
    measuredGains.removeAll()
    publishTransport()
    if mainWindow.loaded { mainWindow.videoView.resetEdrForNewFile() }
    mpv.needRecordSeekTime = false
    mpv.recordedSeekTimeListener = nil
    ffmpegController.cancelThumbnailGeneration()
    subtitleTimingSession.reset()
    let url = path.contains("://") ?
      URL(string: path.addingPercentEncoding(withAllowedCharacters: .urlAllowed) ?? path) :
      URL(fileURLWithPath: path)
    if let target = remoteRecovery.target, target.url != url { cancelRemotePlaybackRecovery() }
    let previousURL = info.currentURL
    let wasRemoteFile = info.isRemoteFile
    let wasRemotePlayback = info.isRemotePlayback
    playbackCheckpoint.reset()
    info.pausedForCache = false
    cachedRemaining = nil
    cachedScaledRemaining = nil
    applyMusicMetadata([:])
    subtitleText = ""
    secondarySubtitleText = ""
    postNotification(.yinaSubtitleTextChanged)
    lastPairedAudioID = nil
    explicitlySelectedSubtitleID = nil
    pendingAutomaticSubtitleID = nil
    finishSubtitleDissolve()
    log("File started")

    Task { @MainActor in
      mainWindow.liveText.clearAnalysis()
    }

    MemoryUsage.shared.logUsage("after file started")
    info.justStartedFile = true
    info.disableOSDForFileLoading = true

    info.currentURL = url
    if let url = info.currentURL {
      info.mpvMd5 = ignorePathInWatchLaterConfig.map { Utility.mpvWatchLaterMd5(url, $0) }
    }
    info.isNetworkResource = info.currentURL?.isFileURL == false
    if previousURL != info.currentURL {
      info.isRemoteFile = wasRemoteFile && previousURL?.deletingLastPathComponent() == url?.deletingLastPathComponent()
      if !info.isRemoteFile, let url = info.currentURL, url.isFileURL {
        DispatchQueue.global(qos: .utility).async { [weak self] in
          let remote = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
          DispatchQueue.main.async {
            guard let self, self.transport.media == identity, self.info.currentURL == url, self.info.state.active,
                  !self.isWaitingForRemoteMedia else { return }
            self.info.isRemoteFile = remote
            if remote { self.mpv.refreshReadAhead() }
            self.refreshSyncUITimer()
          }
        }
      }
    }

    // Playlist advances can bypass prepareWindowLoad and cross storage types.
    if wasRemotePlayback != info.isRemotePlayback { mpv.refreshReadAhead() }

    // Invalidate the previous folder scan immediately when playback switches files.
    $backgroundQueueTicket.withLock { $0 += 1 }
    events.emit(.fileStarted)
    runTransport()
    return true
  }

  private func loadPlaybackExtras(for identity: PlaybackTransport.Media, url: URL) {
    NowPlayingInfoManager.shared.updateInfo(withTitle: true)
    let shouldAutoLoadFiles = info.shouldAutoLoadFiles
    let currentTicket = backgroundQueueTicket
    outstandingBackgroundTasks += 1
    backgroundQueue.async { [self] in
      do {
        // add files in same folder
        if shouldAutoLoadFiles {
          log("Started auto load")
          try autoLoadFilesInCurrentFolder(ticket: currentTicket)
        }
        let matched = self.info.getMatchedSubs(url.mpvStr) ?? []
        // Restore the previous downloaded selection without contacting a provider.
        let downloaded = OnlineSubtitle.cache.subtitles(for: url)
        try checkTicket(currentTicket)
        DispatchQueue.main.async { [weak self] in
          guard let self, self.transport.media == identity, self.backgroundQueueTicket == currentTicket else { return }
          self.applyAutoLoadedSubtitles(matched, downloaded: downloaded, identity: identity)
        }
        autoSearchOnlineSub()
      } catch TicketExpiredError.ticketExpired {
        log("Background task stopping due to ticket expiration")
      } catch let err {
        log("Background task stopping due to error \(err.localizedDescription)", level: .error)
      }
      // This code must be queued to the main thread to avoid thread data races.
      DispatchQueue.main.async { [self] in
        outstandingBackgroundTasks -= 1
        log("Background task has stopped")
        // If the player is stopping then that process has been waiting for this background task to
        // finish. Call stop again to continue with the process of stopping this player. Stop must
        // also be called if mpv itself stopped the core (idle state). If YINA is quitting then the
        // shutdown process has been waiting for the task to end and shutdown must be called to
        // continue the process.
        if info.state == .stopping || info.state == .idle {
          stop()
        } else if info.state == .shuttingDown {
          shutdown()
        }
      }
    }
  }

  private func applyAutoLoadedSubtitles(_ matched: [URL], downloaded: [URL], identity: PlaybackTransport.Media) {
    var seen: Set<URL> = []
    var actions = matched.filter { seen.insert($0).inserted }
      .map { MPVAsyncClient.Action.command(["sub-add", $0.path]) }
    if !matched.isEmpty { actions.append(.set(MPVOption.TrackSelection.sid, .integer(1))) }
    actions.append(contentsOf: downloaded.filter { seen.insert($0).inserted }
      .map { .command(["sub-add", $0.path]) })

    // A bad sidecar must not prevent the next one from being tried.
    func apply(_ pending: ArraySlice<MPVAsyncClient.Action>) {
      guard transport.media == identity, let action = pending.first else { return }
      mpv.performOrdered([action]) { [weak self] error in
        guard self?.transport.media == identity else { return }
        if error < 0 { self?.log("Auto-loading a subtitle failed (\(error))", level: .warning) }
        apply(pending.dropFirst())
      }
    }
    apply(actions[...])
  }

  /// A [MPV_EVENT_FILE_LOADED](https://mpv.io/manual/stable/#command-interface-mpv-event-file-loaded)
  /// was received.
  ///
  /// This function is called right after the file is loaded. Should load all meta info here.
  /// - Important: The event may be received after YINA has started to stop and shutdown the core. The event must be ignored if
  ///         the player is no longer active.
  func fileLoaded(_ identity: PlaybackTransport.Media) {
    guard transport.media == identity, info.state == .starting else { return }
    mpv.restoreGlobalSubtitlePreferences { [weak self] error in
      guard let self, self.transport.media == identity, self.info.state == .starting else { return }
      if error < 0 { self.log("Unable to restore all subtitle preferences: \(error)", level: .warning) }
      self.mpv.getPropertiesAsync(Self.fileLoadedProperties, forMedia: identity) { [weak self] values in
        guard let self, !values.isEmpty, self.transport.fileLoaded(identity) else { return }
        self.applyLoadedFile(values, identity: identity)
      }
    }
  }

  private static let trackProperties = [
    MPVProperty.trackList, MPVOption.TrackSelection.aid, MPVOption.TrackSelection.vid,
    MPVOption.TrackSelection.sid, MPVOption.Subtitles.secondarySid
  ]

  private static let musicMetadataProperties = [
    MPVProperty.mediaTitle, "metadata/by-key/album", "metadata/by-key/artist",
    "chapter-metadata/by-key/performer"
  ]

  private static let fileLoadedProperties = trackProperties + musicMetadataProperties + [
    MPVProperty.width, MPVProperty.height, MPVProperty.dwidth, MPVProperty.dheight,
    MPVProperty.duration, MPVProperty.timePos, MPVProperty.pausedForCache, MPVProperty.timeRemainingFull,
    MPVProperty.playtimeRemainingFull, MPVProperty.path, MPVProperty.playlist,
    MPVProperty.chapter, MPVProperty.chapterList, MPVProperty.voConfigured,
    MPVProperty.videoParamsRotate, MPVOption.Video.videoRotate,
    MPVOption.Window.fullscreen, MPVOption.Window.ontop,
    MPVOption.PlaybackControl.loopFile, MPVOption.PlaybackControl.loopPlaylist,
    MPVOption.PlaybackControl.abLoopA, MPVOption.PlaybackControl.abLoopB,
    MPVOption.PlaybackControl.abLoopCount
  ]

  private func applyLoadedFile(_ values: [String: Any], identity: PlaybackTransport.Media) {
    if let paused = values[MPVProperty.pausedForCache] as? Bool { info.pausedForCache = paused }
    publishTransport()
    applyTrackInfo(values)
    guard info.audioTracks.isEmpty || info.videoTracks.contains(where: { !$0.isAlbumart }) else {
      stop()
      return
    }
#if DEBUG
    recordMediaOpeningStage("file loaded")
#endif
    log("File loaded")
    applyMusicMetadata(values)
    info.chapter = Int(values[MPVProperty.chapter] as? Int64 ?? -1)
    mainWindow.rotation = Int(values[MPVProperty.videoParamsRotate] as? Int64 ?? 0)
    info.rotation = Int(values[MPVOption.Video.videoRotate] as? Int64 ?? 0)
    loopFileStatus = Self.optionString(values[MPVOption.PlaybackControl.loopFile])
    loopPlaylistStatus = Self.optionString(values[MPVOption.PlaybackControl.loopPlaylist])
    abLoopAValue = Self.optionDouble(values[MPVOption.PlaybackControl.abLoopA])
    abLoopBValue = Self.optionDouble(values[MPVOption.PlaybackControl.abLoopB])
    abLoopCount = Self.optionString(values[MPVOption.PlaybackControl.abLoopCount])

    // Must force drawing to cover the case where this player was previously used to play a video
    // and is now playing an audio file without an album cover.
    // See issue #5403.
    mainWindow.forceDraw("file loaded", always: true)

    // Get video size and set the initial window size
    let width = Int(values[MPVProperty.width] as? Int64 ?? 0)
    let height = Int(values[MPVProperty.height] as? Int64 ?? 0)
    let duration = values[MPVProperty.duration] as? Double ?? 0
    let isManuallyOpenedShortFile = info.justOpenedFile && duration.isFinite && duration > 0 &&
      duration < Self.shortFileLoopThreshold
    if !remoteRecovery.retrying {
      keepCurrentFileWindowed = isManuallyOpenedShortFile && !requestedOpeningFullscreen
      configureLoopModeForLoadedFile(shouldLoop: isManuallyOpenedShortFile)
    }
    let pos = values[MPVProperty.timePos] as? Double ?? 0
    let remaining = Preference.bool(for: .scaleRemainingTime) ?
      (values[MPVProperty.playtimeRemainingFull] as? Double ?? 0) :
      (values[MPVProperty.timeRemainingFull] as? Double ?? 0)
    info.videoHeight = height
    info.videoWidth = width
    info.displayWidth = 0
    info.displayHeight = 0
    info.videoDuration = VideoTime(duration)
    if let filename = values[MPVProperty.path] as? String {
      info.setCachedVideoDuration(filename, duration)
    }
    info.videoPosition = VideoTime(pos)
    info.videoRemaining = VideoTime(remaining)
    triedUsingExactSeekForCurrentFile = false
    checkUnsyncedWindowOptions(fullscreen: values[MPVOption.Window.fullscreen] as? Bool ?? false,
                               ontop: values[MPVOption.Window.ontop] as? Bool ?? false)
    // generate thumbnails if window has loaded video
    if mainWindow.isVideoLoaded {
      generateThumbnails()
    }
    updateTrackSelection()
    applyPlaylist(values[MPVProperty.playlist])
    applyChapters(values[MPVProperty.chapterList])
    syncAbLoop()
    refreshSyncUITimer()
    // Ported from IINA #6472, commit 4eedabb364bb12509547bbf1ba48d5bdf55445d0.
    // Workaround mpv issue #18581 / IINA issue #6378. Newer iPhones can generate video files with
    // two audio tracks, one encoded with the Apple Positional Audio Codec to support spatial audio
    // and one stereo track. FFmpeg 9.0.2 does not support APAC (FFmpeg is adding support). If the
    // APAC encoded track happens to be the first audio track, mpv will select it, fail to decode it
    // and continue playback with no sound. Select the second track if this has occurred.
    if info.aid == 0, info.audioTracks.count >= 2, info.audioTracks[0].codec == "apple_apac" {
      log("""
        Audio track 1 uses Apple Positional Audio Codec, switching to audio track 2:
        \(info.audioTracks.compactMap { String(describing: $0) }.joined(separator: "\n"))
        """, level: .warning)
      setTrack(2, forType: .audio)
    }

    if info.aid == 0 {
      mainWindow.muteButton.isHidden = true
      mainWindow.volumeSlider.isHidden = true
    }

    if info.vid == 0 {
      notifyWindowVideoSizeChanged()
    } else {
      if values[MPVProperty.voConfigured] as? Bool == true { applyVideoGeometry(values) }
      // Reconfiguration can happen while the initial snapshot is in flight.
      // Recheck once after publishing .loaded, when subsequent events can apply normally.
      if info.displayWidth == 0 || info.displayHeight == 0 {
        refreshVideoGeometry(for: identity, requireConfiguredOutput: true)
      }
    }


    // add to history
    if let url = info.currentURL, let ignorePathInWatchLaterConfig {
      let duration = info.videoDuration ?? .zero
      let mediaTitle = cachedMediaTitle
      // Unfortunately the mpv media-title property returns the filename when there isn't a title.
      // Don't store a title unless the media actually has one.
      let titleToUse: String? = {
        guard let mediaTitle else { return nil }
        guard mediaTitle != url.lastPathComponent else { return nil }
        return mediaTitle
      }()
      HistoryController.shared.add(url, duration: duration.second, title: titleToUse,
                                   ignorePathInWatchLaterConfig)
      if Preference.bool(for: .recordRecentFiles) && Preference.bool(for: .trackAllFilesInRecentOpenMenu) {
        AppDelegate.shared.noteNewRecentDocumentURL(url)
      }
    }
    refreshEdrMode()
    postNotification(.yinaFileLoaded)
    if AppEnvironment.sharedShowEnabled {
      DispatchQueue.main.async { [weak self] in self?.sharedShow?.start() }
    }
    events.emit(.fileLoaded, data: info.currentURL?.absoluteString ?? "")

    Task { @MainActor in
      mainWindow.liveText.requestAnalysis()
    }
    if remoteRecovery.retrying { finishRemotePlaybackRecovery() }
    else if let url = info.currentURL {
      remoteRecovery.record(url: url, position: info.videoPosition?.second,
                            duration: info.videoDuration?.second, eof: false)
    }
  }

  private func configureLoopModeForLoadedFile(shouldLoop: Bool) {
    if let loopModeBeforeShortFileAutoLoop {
      setLoopMode(loopModeBeforeShortFileAutoLoop)
      self.loopModeBeforeShortFileAutoLoop = nil
    }

    guard shouldLoop else { return }

    let currentLoopMode = getLoopMode()
    if currentLoopMode != .file {
      loopModeBeforeShortFileAutoLoop = currentLoopMode
      setLoopMode(.file)
    }
  }

  func fileEnded(_ dueToStopCommand: Bool, completed: Bool = false,
                 failed: Bool = false, playlistEntryID: Int64 = 0,
                 identity: PlaybackTransport.Media? = nil) {
    if !dueToStopCommand, let identity, transport.media != identity { return }
    if let media = transport.media, playlistEntryID != 0, media.playlistEntry != playlistEntryID { return }
    if !dueToStopCommand,
       beginRemotePlaybackRecovery(failed: failed, completed: completed, playlistEntryID: playlistEntryID) {
      return
    }
    if isWaitingForRemoteMedia { return }
    let replacingMedia = info.state == .loading || info.state == .starting
    if completed && !replacingMedia {
      transport.observeEOF(true)
      clearCompletedPlaybackCheckpoint()
    }
    MainActor.assumeIsolated {
      sharedShow?.fileEnded(dueToStopCommand: dueToStopCommand && !replacingMedia)
    }
    finishSubtitleDissolve()
    // if receive end-file when loading file, might be error
    // wait for idle
    if info.state == .loading || info.state == .starting {
      if !dueToStopCommand {
        receivedEndFileWhileLoading = true
      }
    } else {
      info.shouldAutoLoadFiles = false
    }
    MemoryUsage.shared.logUsage("after file ended")
  }

  func afChanged() {
    guard info.state.active else { return }
    refreshFilterSnapshot { [weak self] in self?.postNotification(.yinaAFChanged) }
  }

  private func rememberSubtitleSelection(_ index: Int) {
    pendingAutomaticSubtitleID = nil
    explicitlySelectedSubtitleID = index
    guard let audio = SubtitleLanguagePairing.language(info.currentTrack(.audio)?.lang) else { return }
    var pairs = Preference.dictionary(for: .subtitleLanguagePairs) as? [String: String] ?? [:]
    if index == 0 { pairs[audio] = "off" }
    else if let language = SubtitleLanguagePairing.language(info.subTracks.first { $0.id == index }?.lang) {
      pairs[audio] = language
    }
    Preference.set(pairs, for: .subtitleLanguagePairs)
  }

  private func pairSubtitlesWithAudio() {
    guard info.state.active else { return }
    let changedAudio = lastPairedAudioID != info.aid
    if changedAudio { explicitlySelectedSubtitleID = nil }
    lastPairedAudioID = info.aid
    guard explicitlySelectedSubtitleID == nil else { return }
    let candidates = info.subTracks.filter { $0.id != info.secondSid }.map {
      SubtitleLanguagePairing.Candidate(id: $0.id, language: $0.lang,
                                        isDefault: $0.isDefault, isForced: $0.isForced)
    }
    let pairs = Preference.dictionary(for: .subtitleLanguagePairs) as? [String: String] ?? [:]
    guard let selection = SubtitleLanguagePairing.selection(audioLanguage: info.currentTrack(.audio)?.lang,
                                                           overrides: pairs, candidates: candidates),
          selection != info.sid else { return }
    setTrack(selection, forType: .sub, automatic: true)
  }

  func aidChanged(_ selectedID: Int) {
    guard info.state.active else { return }
    if info.aid != selectedID { resetAutoGain(restore: true) }
    info.aid = selectedID
    pairSubtitlesWithAudio()
    guard mainWindow.loaded else { return }
    mainWindow?.muteButton.isHidden = (info.aid == 0)
    mainWindow?.volumeSlider.isHidden = (info.aid == 0)
    postNotification(.yinaAIDChanged)
  }

  /// The mpv [audio-device-list](https://mpv.io/manual/stable/#command-interface-audio-device-list)
  /// property changed.
  /// - Important: The mpv [audio-device](https://mpv.io/manual/stable/#command-interface-audio-device)
  ///     property value is not guaranteed to reflect the audio device that is actually in use. When a selected device is removed the
  ///     value of this property continues to reflect the device that is no longer present even though `libmpv` has switched to
  ///     another audio device. This will cause the YINA `Audio Device` menu to malfunction. To handle the problematic behavior
  ///     of the `audio-device` property, whenever the device list changes this method checks if the device returned by
  ///     `audio-device` is present in the new list of audio devices. If the audio device cannot be found the `audio-device`
  ///     property is set to `auto` so that both YINA and mpv are in agreement on the selected audio device. For more information
  ///     see issue [#6034](https://github.com/iina/iina/issues/6034).
  func audioDeviceListChanged() {
    refreshAudioDeviceSnapshot(reconcile: true)
  }

  func audioDeviceChanged() {
    refreshAudioDeviceSnapshot()
  }

  func chapterChanged(_ chapter: Int) {
    guard info.state.active else { return }
    info.chapter = chapter
    syncUI(.time)
    postNotification(.yinaChapterListChanged)
    refreshMusicMetadata()
  }

  /// The mpv [current-ao](https://mpv.io/manual/stable/#command-interface-current-ao) property changed.
  ///
  /// When the audio output driver changes it may cause the currently selected audio device to be invalid because a mpv audio device
  /// is tied to a specific audio output driver. Attempt to find and configure the same audio device with the current audio output driver.
  func currentAoChanged() {
    refreshAudioDeviceSnapshot(reconcile: true)
  }

  func fullscreenChanged(_ fs: Bool) {
    guard mainWindow.loaded, info.state.active else { return }
    if case .animating = mainWindow.fsState { return }
    if requestedOpeningFullscreen && transport.isOpening && !fs { return }
    if fs != mainWindow.fsState.isFullscreen {
      mainWindow.toggleWindowFullScreen()
    }
  }

  func idleActiveChanged(_ identity: PlaybackTransport.Media? = nil) {
    if isWaitingForRemoteMedia {
      receivedEndFileWhileLoading = false
      scheduleRemoteRecoveryRetry()
      return
    }
    if let identity, info.state.active, transport.media != identity { return }
    if receivedEndFileWhileLoading && info.state == .starting {
      mainWindow.cancelPendingPiPEntry()
      DispatchQueue.main.async { [unowned self] in
        currentController.close()
        if AppDelegate.shared.openURLWindow.window?.isVisible == true {
          AppDelegate.shared.openURLWindow.failedToLoadURL()
        } else {
          Utility.showAlert("error_open")
        }
      }
      info.currentURL = nil
      info.isNetworkResource = false
    }
    receivedEndFileWhileLoading = false
    // close the window if stopped
    if info.state.loaded ||  // stopped by mpv
        (info.state == .stopping && (currentWindow?.isVisible ?? false)) {  // user sent stop command
      DispatchQueue.main.async {
        self.currentController.close()
      }
    }
    if info.state != .loading {
      log("Playback has stopped")
      guard transport.becameIdle() else { return }
      publishTransport()
      scheduleIdleRetirement()
      postNotification(.yinaPlayerStopped)
      if AppEnvironment.sharedShowEnabled {
        DispatchQueue.main.async { [weak self] in self?.sharedShow?.stop() }
      }
      if let pendingUrl {
        self.pendingUrl = nil
        log("Processing pending open")
        let knownRemoteFile = pendingKnownRemoteFile
        pendingKnownRemoteFile = nil
        open(pendingUrl, shouldAutoLoad: pendingAutoLoad, knownRemoteFile: knownRemoteFile)
      }
    }
  }

  func mediaTitleChanged(_ title: String?) {
    guard info.state.active else { return }
    cachedMediaTitle = title
    postNotification(.yinaMediaTitleChanged)
    refreshMusicMetadata()
  }

  func ontopChanged(_ ontop: Bool) {
    guard mainWindow.loaded, info.state.active else { return }
    if ontop != mainWindow.isOntop {
      mainWindow.setWindowFloatingOnTop(ontop)
    }
  }

  func pauseChanged(_ paused: Bool, identity: PlaybackTransport.Media?) {
#if DEBUG
    playbackTrace?.record("pause-observer-main", "paused=\(paused) \(playbackTraceState)")
#endif
    transport.observePause(paused, media: identity)
    MainActor.assumeIsolated { sharedShow?.playbackPauseObserved(paused) }
    if paused && transport.requestedPause != false { cancelPlaybackResumeWait() }
    runTransport()
  }

  private func handlePlaybackPauseChange(_ paused: Bool) {
    guard mainWindow.loaded else { return }
    refreshSyncUITimer()
    if paused && !info.isSeeking {
      mainWindow.videoView.displayIdle()
    } else {
      mainWindow.videoView.displayActive()
    }
    if paused { checkpointPlaybackPosition(force: true) }
    if Preference.bool(for: .alwaysFloatOnTop) {
      mainWindow.setWindowFloatingOnTop(!paused)
    }
    syncUI(.playbackState)

    Task { @MainActor in
      if paused {
        mainWindow.liveText.requestAnalysis()
      } else {
        mainWindow.liveText.clearAnalysis()
      }
    }
  }

  func playbackSeeking(_ identity: PlaybackTransport.Media?) -> Bool {
    guard transport.observeSeek(identity) else { return false }
    publishTransport()
    MainActor.assumeIsolated { sharedShow?.playbackSeekingObserved() }
    return true
  }

  func playbackRestarted(_ identity: PlaybackTransport.Media?) -> Bool {
    guard transport.observeRestart(identity) else { return false }
    publishTransport()
    MainActor.assumeIsolated { sharedShow?.playbackRestartObserved() }
#if DEBUG
    playbackTrace?.record("playback-restarted", playbackTraceState)
#endif
    log("Playback restarted")

    // Important to synchronize the time as mpv may slightly alter the playback position during a
    // restart even while paused. See issue #5337.
    syncUI(.time)
    reloadSavedYINAfilters()

    // The new video's size is guaranteed to be available. Reset the flags used for window resizing.
    // We can't put this in MPV_EVENT_VIDEO_RECONFIG because it can be emitted with the old video's size
    // after switching to a new video.
    // We should keep these flags until a MPV_EVENT_VIDEO_RECONFIG with the new video's size.
    info.justOpenedFile = false
    info.justStartedFile = false
    checkpointPlaybackPosition(force: true)

    NowPlayingInfoManager.shared.updateInfo()

    Task { @MainActor in
      mainWindow.liveText.clearAnalysis()
      mainWindow.liveText.requestAnalysis()
    }

    let generation = transport.generation
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
      guard let self, self.transport.generation == generation else { return }
      self.info.disableOSDForFileLoading = false
    }
    return true
  }

  func refreshEdrMode() {
    guard mainWindow.loaded else { return }
    // No need to refresh if playback is being stopped. Must not attempt to refresh if mpv is
    // terminating as accessing mpv once shutdown has been initiated can trigger a crash.
    guard info.state.active else { return }
    mainWindow.videoView.refreshEdrMode()
  }

  func secondarySubDelayChanged(_ delay: Double) {
    let observation = subtitleTimingSession.observe(delay, slot: .secondary)
    guard observation.accepted else { return }
    if let request = observation.save { saveSubtitleTiming(delay, request: request) }
    info.secondarySubDelay = delay
    postNotification(.yinaSubDelayChanged)
  }

  func secondarySubPosChanged(_ position: Double) {
    postNotification(.yinaSubPositionChanged)
  }

  func secondarySidChanged(_ selectedID: Int) {
    finishSubtitleDissolve()
    guard info.state.active else { return }
    if selectedID > 0 && (!Preference.bool(for: .secondarySubVisibility) ||
                          !TrackSelectionPolicy.canSelectSubtitle(selectedID, otherSelected: info.sid) ||
                          (info.state.loaded && !info.subTracks.contains { $0.id == selectedID })) {
      mpv.setAsync(MPVOption.Subtitles.secondarySid, .integer(0))
      info.secondSid = 0
      postNotification(.yinaSIDChanged)
      return
    }
    info.secondSid = selectedID
    restoreSubtitleTiming(forPrimary: false)
    postNotification(.yinaSIDChanged)
  }

  func secondSubVisibilityChanged(_ visible: Bool) {
    guard info.isSecondSubVisible != visible else { return }
    info.isSecondSubVisible = visible
    postNotification(.yinaSubVisibilityChanged)
  }

  func sidChanged(_ selectedID: Int) {
    finishSubtitleDissolve()
    guard info.state.active else { return }
    let previous = info.sid
    info.sid = selectedID
    if selectedID > 0 && selectedID == info.secondSid {
      setTrack(0, forType: .secondSub, automatic: true)
      info.secondSid = 0
    }
    if pendingAutomaticSubtitleID == info.sid {
      pendingAutomaticSubtitleID = nil
    } else if pendingAutomaticSubtitleID == nil, previous != info.sid,
              !info.justOpenedFile, !info.justStartedFile, lastPairedAudioID == info.aid {
      rememberSubtitleSelection(info.sid ?? 0)
    }
    restoreSubtitleTiming(forPrimary: true)
    postNotification(.yinaSIDChanged)
    Task { @MainActor in
      mainWindow.liveText.clearAnalysis()
      mainWindow.liveText.requestAnalysis()
    }
  }

  func subScaleChanged(_ scale: Double) {
    guard scale.isFinite, scale > 0 else { return }
    info.subScale = scale
    postNotification(.yinaSubScaleChanged)
  }

  func speedChanged(_ speed: Double) {
    guard info.state.active else { return }
    info.playSpeed = speed
    if let correction = sharedShowCorrectionRate, abs(speed - correction) < 0.0005 { return }
    mainWindow.updateSpeedLabel(speed: speed)
    postNotification(.yinaSpeedChanged)
    NowPlayingInfoManager.shared.updateInfo()
  }

  func subDelayChanged(_ delay: Double) {
    let observation = subtitleTimingSession.observe(delay, slot: .primary)
    guard observation.accepted else { return }
    if let request = observation.save { saveSubtitleTiming(delay, request: request) }
    info.subDelay = delay
    postNotification(.yinaSubDelayChanged)
  }

  func subPosChanged(_ position: Double) {
    postNotification(.yinaSubPositionChanged)
  }

  func subVisibilityChanged(_ visible: Bool) {
    guard info.isSubVisible != visible else { return }
    info.isSubVisible = visible
    postNotification(.yinaSubVisibilityChanged)
  }

  func trackListChanged(completion: (() -> Void)? = nil) {
    guard info.state.loaded, let identity = transport.media else { return }
    mpv.getPropertiesAsync(Self.trackProperties, forMedia: identity) { [weak self] values in
      guard let self, self.transport.media == identity, !values.isEmpty else { return }
      self.applyTrackInfo(values)
      self.updateTrackSelection()
      completion?()
    }
  }

  private func updateTrackSelection() {
    restoreSubtitleTiming(forPrimary: true)
    restoreSubtitleTiming(forPrimary: false)
    // File load and later track-list changes share this guard: a secondary
    // stream is opt-in, must still exist, and must differ from the primary.
    if (info.secondSid ?? 0) > 0,
       (!Preference.bool(for: .secondarySubVisibility) ||
        TrackSelectionPolicy.validSecondaryID(info.secondSid, primary: info.sid,
          available: Set(info.subTracks.map(\.id))) == 0) {
      setTrack(0, forType: .secondSub, automatic: true)
      info.secondSid = 0
    }
    guard info.isAudio != .isAudio else { stop(); return }
    pairSubtitlesWithAudio()


    postNotification(.yinaTracklistChanged)
  }

  func onVideoReconfig(_ identity: PlaybackTransport.Media?) {
    guard info.state.loaded, let identity, transport.media == identity else { return }
    refreshVideoGeometry(for: identity)
  }

  private func refreshVideoGeometry(for identity: PlaybackTransport.Media, requireConfiguredOutput: Bool = false) {
    var properties = [MPVProperty.dwidth, MPVProperty.dheight]
    if requireConfiguredOutput { properties.append(MPVProperty.voConfigured) }
    mpv.getPropertiesAsync(properties, forMedia: identity) { [weak self] values in
      guard let self, self.transport.media == identity, self.info.state.loaded,
            !requireConfiguredOutput || values[MPVProperty.voConfigured] as? Bool == true else { return }
      self.applyVideoGeometry(values)
    }
  }

  private func applyVideoGeometry(_ values: [String: Any]) {
    guard let width = values[MPVProperty.dwidth] as? Int64,
          let height = values[MPVProperty.dheight] as? Int64 else { return }
    var dwidth = Int(width)
    var dheight = Int(height)
    if info.rotation == 90 || info.rotation == 270 {
      swap(&dwidth, &dheight)
    }
    if dwidth != info.displayWidth || dheight != info.displayHeight {
      // Empty geometry during loading or teardown cannot release the startup hold.
      guard dwidth > 0, dheight > 0 else { return }
      // video size changed
      info.displayWidth = dwidth
      info.displayHeight = dheight
      notifyWindowVideoSizeChanged()
    }
  }

  func vfChanged() {
    guard info.state.active else { return }
    refreshFilterSnapshot { [weak self] in self?.postNotification(.yinaVFChanged) }
  }

  func vidChanged(_ selectedID: Int) {
    guard info.state.active else { return }
    info.vid = selectedID
    postNotification(.yinaVIDChanged)

  }

  func windowScaleChanged(_ windowScale: Double) {
    guard mainWindow.loaded, info.state.active else { return }
    if fabs(windowScale - info.cachedWindowScale) > 10e-10 {
      mainWindow.setWindowScale(windowScale)
    }
  }

  private func autoSearchOnlineSub() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
      if Preference.bool(for: .autoSearchOnlineSub) && !info.isNetworkResource &&
        (info.videoDuration?.second ?? 0.0) >= Preference.double(for: .autoSearchThreshold) * 60 {
        info.$subTracks.withLock {
          if $0.isEmpty {
            mainWindow.menuActionHandler.menuFindOnlineSub(.dummy)
          }
        }
      }
    }
  }
  /**
   Add files in the same folder to playlist.
   It basically follows the following steps:
   - Get all files in current folder. Group and sort videos and audios, and add them to playlist.
   - Scan subtitles from search paths, combined with subs got in previous step.
   - Try match videos and subs by series and filename.
   - For unmatched videos and subs, perform fuzzy (but slow, O(n^2)) match for them.

   **Remark**:

   This method is expected to be executed in `backgroundQueue` (see `backgroundQueueTicket`).
   Therefore accesses to `self.info` and mpv playlist must be guarded.
   */
  private func autoLoadFilesInCurrentFolder(ticket: Int) throws {
    try AutoFileMatcher(player: self, ticket: ticket).startMatching()
  }

  /**
   Checks unsynchronized window options, such as those set via mpv before window loaded.

   These options currently include fullscreen and ontop.
   */
  private func checkUnsyncedWindowOptions(fullscreen fs: Bool, ontop: Bool) {
    guard mainWindow.loaded else { return }
    if keepCurrentFileWindowed {
      if mainWindow.fsState.isFullscreen {
        mainWindow.toggleWindowFullScreen()
      }
      if fs {
        mpv.setAsync(MPVOption.Window.fullscreen, .flag(false))
      }
    } else if !requestedOpeningFullscreen && fs != mainWindow.fsState.isFullscreen {
      DispatchQueue.main.async {
        self.mainWindow.toggleWindowFullScreen()
      }
    }

    if ontop != mainWindow.isOntop {
      DispatchQueue.main.async {
        self.mainWindow.setWindowFloatingOnTop(ontop, updateOnTopStatus: false)
      }
    }
  }

  // MARK: - Recoverable remote playback

  private func cancelRemotePlaybackRecovery() {
    cancelPlaybackResumeWait()
    remoteRecoveryRetry?.cancel()
    remoteRecoveryRetry = nil
    let wasWaiting = isWaitingForRemoteMedia
    remoteRecovery.cancel()
    if wasWaiting { transport.cancelRemoteMedia() }
    if wasWaiting { publishPlaybackActivity() }
  }

  private func beginRemotePlaybackRecovery(failed: Bool, completed: Bool,
                                           playlistEntryID: Int64 = 0) -> Bool {
    guard info.state.active, let url = info.currentURL,
          remoteRecovery.begin(url: url, remote: info.isRemotePlayback,
            failed: failed, completed: completed && !info.isSeeking && !info.justStartedFile,
            playlistEntryID: playlistEntryID,
            tracks: ["vid": info.vid, "aid": info.aid, "sid": info.sid,
                     "secondary-sid": info.secondSid].compactMapValues { $0 }) else { return false }
    cancelPlaybackResumeWait()
    remoteRecoveryRetry?.cancel()
    remoteRecoveryRetry = nil
    receivedEndFileWhileLoading = false
    transport.waitForRemoteMedia()
    info.shouldAutoLoadFiles = false
    info.videoPosition = VideoTime(remoteRecovery.target!.position)
    runTransport()
    finishSubtitleDissolve()
    savePlaybackPosition()
    refreshSyncUITimer()
    if mainWindow.loaded {
      mainWindow.videoView.displayIdle()
      if currentWindow?.isVisible != true {
        mainWindow.pendingShow = false
        mainWindow.showWindow(self)
      }
    }
    syncUI([.time, .playbackState])
    log("Remote media unavailable; retaining the paused session")
    return true
  }

  /// Drain end-file before mpv chooses another playlist item. Never hold a hook
  /// across the outage: stop just the engine's playlist cursor, retaining its entries.
  private func addRemotePlaybackRecoveryHooks() {
    mpv.addHook(MPVHook("on_after_end_file"), hook: MPVHookValue(withBlock: { [weak self] next in
      DispatchQueue.main.async {
        guard let self, self.isWaitingForRemoteMedia else { next(); return }
        self.mpv.asyncClient.command(["playlist-play-index", "none"]) { _ in next() }
      }
    }))
    mpv.addHook(.onLoad, hook: MPVHookValue(withBlock: { [weak self] next in
      DispatchQueue.main.async {
        guard let self, self.info.state.active else { next(); return }
        let generation = self.transport.generation
        let pauseThenContinue = { [weak self] in
          guard let self, self.transport.generation == generation else { next(); return }
          self.mpv.asyncClient.set(MPVOption.PlaybackControl.pause, .flag(true)) { [weak self] error in
            if let self, error >= 0, self.transport.generation == generation {
              self.transport.observePause(true, media: self.transport.media)
            }
            next()
          }
        }
        guard self.remoteRecovery.retrying, let target = self.remoteRecovery.target else {
          // mpv holds the next file here even on a natural, gapless advance.
          // Await the pause write before opening any media that should start paused.
          if Preference.bool(for: .pauseWhenOpen) { pauseThenContinue() }
          else { next() }
          return
        }
        // File-local start/track options must settle before resuming the hook.
        let recoveryGeneration = self.remoteRecovery.generation
        let options = target.tracks.mapValues(String.init).merging(["start": String(target.position)]) { _, start in start }
        let writes = DispatchGroup()
        for (name, value) in options {
          writes.enter()
          self.mpv.asyncClient.set("file-local-options/\(name)", .string(value)) { _ in writes.leave() }
        }
        writes.notify(queue: .main) { [weak self] in
          guard let self, self.remoteRecovery.generation == recoveryGeneration else { next(); return }
          pauseThenContinue()
        }
      }
    }))
  }

  private func scheduleRemoteRecoveryRetry() {
    guard isWaitingForRemoteMedia, !remoteRecovery.retrying, remoteRecoveryRetry == nil else { return }
    let generation = remoteRecovery.generation
    let retry = DispatchWorkItem { [weak self] in
      guard let self, self.remoteRecovery.generation == generation else { return }
      self.remoteRecoveryRetry = nil
      self.retryRemotePlayback()
    }
    remoteRecoveryRetry = retry
    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: retry)
  }

  private func retryRemotePlayback() {
    guard info.state.active, let target = remoteRecovery.target,
          let generation = remoteRecovery.beginRetry() else { return }
    mainWindow.videoView.displayActive()
    mpv.getPropertiesAsync([MPVProperty.playlist]) { [weak self] values in
      guard let self, self.remoteRecovery.generation == generation,
            self.info.state.active else { return }
      guard let entries = values[MPVProperty.playlist] as? [[String: Any]] else {
        _ = self.remoteRecovery.begin(url: target.url, remote: true, failed: true,
          completed: false, playlistEntryID: target.playlistEntryID, tracks: target.tracks)
        self.scheduleRemoteRecoveryRetry()
        return
      }
      let index = entries.firstIndex { entry in
        if target.playlistEntryID != 0 {
          return entry["id"] as? Int64 == target.playlistEntryID
        }
        let path = target.url.isFileURL ? target.url.path : target.url.absoluteString
        return entry["filename"] as? String == path
      }
      guard let index else {
        // The user removed/replaced this entry while waiting. Do not resurrect it.
        self.cancelRemotePlaybackRecovery()
        self.idleActiveChanged()
        return
      }
      self.transport.retryRemoteMedia()
      self.publishTransport()
      self.mpv.asyncClient.command(["playlist-play-index", String(index)]) { [weak self] error in
        guard let self, error < 0, self.remoteRecovery.generation == generation else { return }
        _ = self.remoteRecovery.begin(url: target.url, remote: true, failed: true,
          completed: false, playlistEntryID: target.playlistEntryID, tracks: target.tracks)
        self.transport.waitForRemoteMedia()
        self.runTransport()
        self.scheduleRemoteRecoveryRetry()
      }
    }
  }

  private func finishRemotePlaybackRecovery() {
    guard let target = remoteRecovery.target else { return }
    let generation = remoteRecovery.generation
    let duration = info.videoDuration?.second
    let position: Double
    if let duration, duration.isFinite, duration > 0 { position = min(target.position, duration) }
    else { position = target.position }
    // The on-load hook supplies start; seek again to override an older watch-later
    // entry and don't expose a ready state until the engine accepts the position.
    mpv.asyncClient.command(["seek", String(position), "absolute+exact"]) { [weak self] error in
      guard let self, self.remoteRecovery.generation == generation,
            self.info.state.active else { return }
      guard error >= 0 else {
        _ = self.remoteRecovery.begin(url: target.url, remote: true, failed: true,
          completed: false, playlistEntryID: target.playlistEntryID, tracks: target.tracks)
        self.mpv.asyncClient.command(["playlist-play-index", "none"])
        return
      }
      self.remoteRecovery.cancel()
      self.remoteRecovery.record(url: target.url, position: position, duration: duration, eof: false)
      self.info.videoPosition = VideoTime(position)
      self.transport.observeEOF(false)
      self.transport.recoveredRemoteMedia()
      self.runTransport()
      self.refreshEdrMode()
      self.refreshSyncUITimer()
      self.syncUI([.time, .playbackState])
      self.checkpointPlaybackPosition(force: true)
      self.log("Remote media reconnected; ready to resume at the saved position")
    }
  }

  // MARK: - Sync with UI in MainWindow

  private func startPlaybackResumeWait(generation: UInt64) {
    playbackResumeIndicator?.cancel()
    playbackResumeWait.begin(position: info.videoPosition?.second,
                             now: ProcessInfo.processInfo.systemUptime)
    let indicator = DispatchWorkItem { [weak self] in
      guard let self, self.transport.generation == generation, self.playbackResumeWait.pending,
            self.info.state.active else { return }
      self.publishPlaybackActivity()
    }
    playbackResumeIndicator = indicator
    DispatchQueue.main.asyncAfter(deadline: .now() + PlaybackResumeWait.indicatorDelay, execute: indicator)
  }

  private func cancelPlaybackResumeWait() {
    playbackResumeIndicator?.cancel()
    playbackResumeIndicator = nil
    playbackResumeWait.cancel()
    publishPlaybackActivity()
  }

  /// Assess the need for the timer that synchronizes the UI and start or stop it as needed.
  ///
  /// Call this when `syncUITimer` may need to be started, stopped, or needs its interval changed. It will figure out the correct action.
  ///
  /// This method is required to adhere to the best practices in the [Energy Efficiency Guide for Mac Apps](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/UsingEfficientGraphics.html#//apple_ref/doc/uid/TP40013929-CH27-SW1)
  /// that call for an app to avoid needless energy use. [Minimizing Timer Usage](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/Timers.html#//apple_ref/doc/uid/TP40013929-CH5-SW1) is one of the recommended best practices.
  /// - Important: Make sure that any state variables (e.g., `info.isPaused`) are set *before*
  ///     calling this method, not after, so that it makes the correct decisions.
  func refreshSyncUITimer() {
    let useTimer: Bool
    if !info.state.active {
      useTimer = false
    } else if info.state == .paused {
      // Ensure YINA is absolutely idle when the video is paused.
      useTimer = false
    } else {
      // Need if fadeable views or OSD are visible.
      useTimer = mainWindow.isUITimerNeeded()
    }

    let timeInterval = TimeInterval(DurationDisplayTextField.precision >= 2 ? AppData.syncTimePreciseInterval : AppData.syncTimeInterval)

    /// Invalidate existing timer:
    /// - if no longer needed
    /// - if still needed but need to change the `timeInterval`
    var wasTimerRunning = false
    if let existingTimer = self.syncUITimer, existingTimer.isValid {
      if useTimer && timeInterval == existingTimer.timeInterval {
        /// Don't restart the existing timer if not needed, because restarting will ignore any time it has
        /// already spent waiting, and could in theory result in a small visual jump (more so for long intervals).

        // Uncomment for debugging (too many calls)
//        Logger.log("SyncUITimer already running, no change needed", level: .verbose, subsystem: subsystem)
        return
      } else {
        wasTimerRunning = true
        existingTimer.invalidate()
        self.syncUITimer = nil
      }
    }

    if Logger.isEmitting(.verbose) {
      var summary = wasTimerRunning ? (useTimer ? "restarting" : "didStop") : (useTimer ? "starting" : "notNeeded")
      if summary != "notNeeded" {  // too many calls; try not to flood the log
        if useTimer {
          summary += ", timeInterval \(timeInterval)"
        }
        Logger.log("SyncUITimer \(summary). Player={state:\(info.state) network:\(info.isNetworkResource)}",
                   level: .verbose, subsystem: subsystem)
      }
    }

    // When fadeable views are hidden the time can get out of sync. This method will be called when
    // the view becomes visible to sync the time. If the timer was not running the view must be
    // updated now. Playback may be paused. If that is the case then the timer will not be started.
    if !wasTimerRunning {
      syncUITime()
    }

    guard useTimer else { return }

    // Timer will start
    syncUITimer = Timer.scheduledTimerInCommonMode(
      timeInterval: timeInterval,
      target: self,
      selector: #selector(self.syncUITime),
    )
    syncUITimer?.tolerance = timeInterval * 0.1
  }

  func notifyWindowVideoSizeChanged() {
    currentController.handleVideoSizeChange()
    let becameReady = transport.outputReady()
    publishTransport()
    let pipOwnsPresentation = mainWindow.presentPendingPiPIfReady()
    if becameReady && pipOwnsPresentation {
      currentController.pendingShow = false
#if DEBUG
      mediaOpeningStartedAt = nil
#endif
    } else if currentController.pendingShow && !pipOwnsPresentation {
      currentController.pendingShow = false
      currentController.showWindow(self)
#if DEBUG
      recordMediaOpeningStage("window shown")
      let view = mainWindow.videoView
      os_log("player=%{public}d video_width=%{public}.1f video_height=%{public}.1f layer_width=%{public}.1f layer_height=%{public}.1f attached=%{public}d hidden=%{public}d",
             log: Self.mediaOpeningLog, type: .default, playerNumber,
             view.bounds.width, view.bounds.height, view.videoLayer.bounds.width, view.videoLayer.bounds.height,
             view.window == nil ? 0 : 1, view.isHiddenOrHasHiddenAncestor ? 1 : 0)
#endif
    }
    if becameReady {
      AppDelegate.shared.openURLWindow.close()
      if !transport.effectivePaused {
        mainWindow.videoView.displayActive()
      } else {
        mainWindow.videoView.displayIdle()
      }
      refreshSyncUITimer()
      if requestedOpeningFullscreen && !pipOwnsPresentation {
        mpv.setAsync(MPVOption.Window.fullscreen, .flag(mainWindow.fsState.isFullscreen))
      }
      requestedOpeningFullscreen = false
      keepCurrentFileWindowed = false
      runTransport()
      if let media = transport.media, let url = info.currentURL {
        loadPlaybackExtras(for: media, url: url)
      }
    }
  }

  /// Synchronize the video position cached in the `info.videoPosition` property.
  ///
  /// This method updates the `PlaybackInfo.videoPosition` property.  If the video is being streamed `videoDuration` will
  /// also be updated.
  /// - Important: When the end of a video file is reached mpv does not update the value of the property
  ///     [time-pos](https://mpv.io/manual/stable/#command-interface-time-pos), leaving it reflecting the position
  ///     of the last frame of the video. This is especially noticeable if the onscreen controller time labels are configured to show
  ///     milliseconds. Due to this behavior of the `time-pos` property, this method checks to see of the end of the video has been
  ///     reached and if so, sets `videoPosition` to match `videoDuration`.
  /// Engine observations update this cache even when the OSC timer is asleep.
  func updateObservedPlayback(_ values: [String: Any], identity: PlaybackTransport.Media?) {
    guard transport.media == identity else { return }
    if let save = values[MPVOption.WatchLater.savePositionOnQuit] as? Bool { cachedSavePositionOnQuit = save }
    guard info.state.active, !isWaitingForRemoteMedia else { return }
    if let url = info.currentURL {
      remoteRecovery.record(url: url,
        position: values[MPVProperty.timePos] as? Double ?? info.videoPosition?.second,
        duration: values[MPVProperty.duration] as? Double ?? info.videoDuration?.second,
        eof: values[MPVProperty.eofReached] as? Bool ?? transport.eof)
    }
    if values[MPVProperty.eofReached] as? Bool == true, !info.justStartedFile, !info.isSeeking,
       beginRemotePlaybackRecovery(failed: false, completed: true) {
      // keep-open may retain a truncated stream without emitting end-file.
      mpv.asyncClient.command(["playlist-play-index", "none"])
      return
    }
    if let duration = values[MPVProperty.duration] as? Double, duration.isFinite, duration >= 0 {
      info.videoDuration = VideoTime(duration)
    }
    if let eof = values[MPVProperty.eofReached] as? Bool { transport.observeEOF(eof) }
    if let position = values[MPVProperty.timePos] as? Double, position.isFinite {
      info.videoPosition = VideoTime(position)
    }
    if let cachePaused = values[MPVProperty.pausedForCache] as? Bool {
      info.pausedForCache = cachePaused
    }
    MainActor.assumeIsolated {
      sharedShow?.playbackObservation(position: values[MPVProperty.timePos] as? Double,
                                     observedAt: values["shared-show-observed-at"] as? Double,
                                     cachePaused: info.pausedForCache,
                                     seeking: info.isSeeking)
    }
    if playbackResumeWait.observe(position: values[MPVProperty.timePos] as? Double,
                                  playing: info.state == .playing) {
      cancelPlaybackResumeWait()
    }
    publishPlaybackActivity()
    if let value = values[MPVProperty.timeRemainingFull] as? Double, value.isFinite { cachedRemaining = value }
    if let value = values[MPVProperty.playtimeRemainingFull] as? Double, value.isFinite { cachedScaledRemaining = value }
    syncPosition()
    checkpointPlaybackPosition()
    if info.state == .paused { syncUI(.time) }
  }

  private func syncPosition() {
    if transport.eof, let duration = info.videoDuration { info.videoPosition = VideoTime(duration.second) }
    info.constrainVideoPosition()
  }

  /// Synchronize the cached video position if the timer that updates the cache is not running.
  ///
  /// When portions of the UI that need the video position are visible (OSC, OSD), `syncUITimer` keeps the
  /// `info.videoPosition` property synchronized with mpv. Code outside of the UI needs to call this method before accessing
  /// the position to ensure the cache is up to date when the timer is not running..
  func syncPositionIfNeeded() {
    if let syncUITimer, syncUITimer.isValid { return }
    guard info.state.active else { return }
    syncPosition()
  }

  // difficult to use option set
  enum SyncUIOption {
    case time
    case playbackState
    case volume
  }

  @objc func syncUITime() {
    syncUI(.time)
  }

  /// Last rounded position pushed to the time labels, used to skip redundant UI work.
  ///
  /// `syncUITimer` can fire 25 times a second, but the displayed time only changes at the display
  /// precision. Re-reading mpv, re-formatting the labels and re-running the fullscreen info and
  /// buffer updates on every tick is wasted work, so the whole `.time` pass is skipped when the
  /// rounded position has not moved.
  private var lastSyncedDisplayPosition: Double?

  func syncUI(_ options: [SyncUIOption]) {
    for option in options {
      syncUI(option)
    }
  }

  func syncUI(_ option: SyncUIOption) {
    // If window is not loaded or stopping or shutting down, ignore.
    guard mainWindow.loaded, info.state.active else { return }
    // This is too noisy and making verbose logs unreadable. Please uncomment when debugging syncing related issues.
    // log("Syncing UI \(option)", level: .verbose)

    switch option {

    case .time:
      let isNetworkStream = info.isRemotePlayback
      syncPosition()

      // Skip the label/formatting pass when nothing the user can see has changed.
      // Remote buffer statistics have their own timer, independent of these labels.
      guard let position = info.videoPosition else { return }
      let displayPrecision = DurationDisplayTextField.precision
      let bucket = (position.second * pow(10, Double(displayPrecision))).rounded(.down)
      let positionChanged = bucket != lastSyncedDisplayPosition
      lastSyncedDisplayPosition = bucket

      guard positionChanged else { return }

      if let remaining = Preference.bool(for: .scaleRemainingTime) ? cachedScaledRemaining : cachedRemaining {
        info.videoRemaining = VideoTime(remaining)
      }
      DispatchQueue.main.async { [self] in
        currentController.updatePlayTime(withDuration: isNetworkStream, andProgressBar: true)
        if mainWindow.fsState.isFullscreen && mainWindow.displayTimeAndBatteryInFullScreen && !mainWindow.additionalInfoView.isHidden {
          self.mainWindow.additionalInfoView.update()
        }
      }

    case .playbackState:
      DispatchQueue.main.async { [self] in
        measureResumeStage("playbackState") {
          mainWindow.updatePlaybackAccessories(paused: effectivePaused)
        }
      }

    case .volume:
      DispatchQueue.main.async {
        self.currentController.updateVolume()
      }
    }
  }

  /// Refresh the cached network stream statistics shown by the buffer indicator.
  /// Force the next `.time` sync to rebuild the labels.
  ///
  /// Seeking jumps the position outside the sync timer, so without this the coalescing cache would
  /// suppress the update and the labels would keep showing the pre-seek time.
  private func invalidateSyncedDisplayPosition() {
    lastSyncedDisplayPosition = nil
  }

  func generateThumbnails() {
#if IINA_ENABLE_METAL_RENDERER
    // Timeline previews seek on demand through the playback renderer. Never feed
    // an independently decoded HDR image cache into the Metal preview surface.
    return
#else
    log("Getting thumbnails")
    info.thumbnailsReady = false
    info.$thumbnails.withLock { $0.removeAll(keepingCapacity: true) }
    info.thumbnailsProgress = 0
    guard !info.isNetworkResource, let url = info.currentURL else {
      log("...stopped because cannot get file path", level: .warning)
      return
    }
    if !Preference.bool(for: .enableThumbnailForRemoteFiles) {
      if let attrs = try? url.resourceValues(forKeys: Set([.volumeIsLocalKey])), !attrs.volumeIsLocal! {
        log("...stopped because file is on a mounted remote drive", level: .warning)
        return
      }
    }
    if Preference.bool(for: .enableThumbnailPreview) {
      if let cacheName = info.mpvMd5, ThumbnailCache.fileIsCached(forName: cacheName, forVideo: info.currentURL, requireCurrentFormat: true) {
        log("Found thumbnail cache")
        thumbnailQueue.async {
          if let thumbnails = ThumbnailCache.read(forName: cacheName) {
            self.info.thumbnails = thumbnails
            self.info.thumbnailsReady = true
            self.info.thumbnailsProgress = 1
            // OSC thumbnails may be used in Now Playing. Notify the manager thumbnails are now
            // available.
            DispatchQueue.main.async { NowPlayingInfoManager.shared.updateInfo() }
          } else {
            self.log("Cannot read thumbnail from cache", level: .error)
          }
        }
      } else {
        log("Request new thumbnails")
        ffmpegController.generateThumbnail(
          forFile: url.path,
          thumbWidth:Int32(Preference.integer(for: .thumbnailWidth)) * 2
        )
      }
    }
#endif
  }

  // MARK: - Getting info

  private func applyTrackInfo(_ values: [String: Any]) {
    if let entries = values[MPVProperty.trackList] as? [[String: Any]] {
      let tracks = entries.compactMap(MPVTrack.init)
      info.audioTracks = tracks.filter { $0.type == .audio }
      info.videoTracks = tracks.filter { $0.type == .video }
      info.subTracks = tracks.filter { $0.type == .sub }
    }
    info.aid = Int(values[MPVOption.TrackSelection.aid] as? Int64 ?? 0)
    info.vid = Int(values[MPVOption.TrackSelection.vid] as? Int64 ?? 0)
    info.sid = Int(values[MPVOption.TrackSelection.sid] as? Int64 ?? 0)
    info.secondSid = Int(values[MPVOption.Subtitles.secondarySid] as? Int64 ?? 0)
  }

  func playlistChanged() {
    guard !playlistMutationActive else { return }
    getPlaylist()
  }

  func getPlaylist(completion: (() -> Void)? = nil) {
    let generation = transport.generation
    mpv.getPropertiesAsync([MPVProperty.playlist]) { [weak self] values in
      guard let self, self.transport.generation == generation else { return }
      self.applyPlaylist(values[MPVProperty.playlist])
      completion?()
    }
  }

  private func applyPlaylist(_ value: Any?) {
    guard let entries = value as? [[String: Any]] else { return }
    let playlist = entries.compactMap { entry -> MPVPlaylistItem? in
      guard let filename = entry["filename"] as? String else { return nil }
      return MPVPlaylistItem(filename: filename,
                             isCurrent: entry["current"] as? Bool ?? false,
                             isPlaying: entry["playing"] as? Bool ?? false,
                             title: entry["title"] as? String,
                             playlistEntryID: entry["id"] as? Int64)
    }
    guard !zip(info.playlist, playlist).allSatisfy({ first, second in
      first.playlistEntryID == second.playlistEntryID && first.filename == second.filename && first.isCurrent == second.isCurrent &&
        first.isPlaying == second.isPlaying && first.title == second.title
    }) || info.playlist.count != playlist.count else { return }
    info.playlist = playlist
    postNotification(.yinaPlaylistChanged)
    if AppEnvironment.sharedShowEnabled {
      DispatchQueue.main.async { [weak self] in self?.sharedShow?.playlistChanged() }
    }
  }

  func getChapters() {
    guard let identity = transport.media else { return }
    mpv.getPropertiesAsync([MPVProperty.chapterList], forMedia: identity) { [weak self] values in
      guard let self, self.transport.media == identity else { return }
      self.applyChapters(values[MPVProperty.chapterList])
    }
  }

  private func applyChapters(_ value: Any?) {
    guard let entries = value as? [[String: Any]] else { return }
    info.chapters = entries.enumerated().compactMap { index, entry -> MPVChapter? in
      guard let time = entry["time"] as? Double else { return nil }
      return MPVChapter(title: entry["title"] as? String, startTime: time, index: index)
    }
    postNotification(.yinaChapterListChanged)
  }

  // MARK: - Notifications

  func postNotification(_ name: Notification.Name) {
    NotificationCenter.default.post(Notification(name: name, object: self))
  }

  // MARK: - Utils

  func checkTicket(_ ticket: Int) throws {
    if backgroundQueueTicket != ticket {
      throw TicketExpiredError.ticketExpired
    }
  }

  /**
   Non-nil and non-zero width/height value calculated for video window, from current `dwidth`
   and `dheight` while taking pure audio files and video rotations into consideration.
   */
  var videoSizeForDisplay: (Int, Int) {
    get {
      var width: Int
      var height: Int

      if let w = info.displayWidth, let h = info.displayHeight {
        // when width and height == 0 there's no video track
        width = w == 0 ? AppData.widthWhenNoVideo : w
        height = h == 0 ? AppData.heightWhenNoVideo : h
      } else {
        // we cannot get dwidth and dheight, which is unexpected. This block should never be executed
        // but just in case, let's log the error.
        Logger.log("videoSizeForDisplay: Cannot get dwidth and dheight", level: .warning, subsystem: subsystem)
        width = AppData.widthWhenNoVideo
        height = AppData.heightWhenNoVideo
      }

      // if video has rotation
      let netRotate = mainWindow.rotation - info.rotation
      let rotate = netRotate >= 0 ? netRotate : netRotate + 360
      if rotate == 90 || rotate == 270 {
        swap(&width, &height)
      }
      return (width, height)
    }
  }

  var originalVideoSize: (Int, Int) {
    get {
      if let w = info.videoWidth, let h = info.videoHeight {
        let netRotate = mainWindow.rotation - info.rotation
        let rotate = netRotate >= 0 ? netRotate : netRotate + 360
        if rotate == 90 || rotate == 270 {
          return (h, w)
        } else {
          return (w, h)
        }
      } else {
        return (0, 0)
      }
    }
  }

  private var cachedMediaTitle: String?
  private var cachedMusicAlbum: String?
  private var cachedMusicArtist: String?
  private var cachedChapterPerformer: String?

  private func applyMusicMetadata(_ values: [String: Any]) {
    cachedMediaTitle = values[MPVProperty.mediaTitle] as? String
    cachedMusicAlbum = values["metadata/by-key/album"] as? String
    cachedMusicArtist = values["metadata/by-key/artist"] as? String
    cachedChapterPerformer = values["chapter-metadata/by-key/performer"] as? String
  }

  private func refreshMusicMetadata() {
    guard let identity = transport.media else { return }
    mpv.getPropertiesAsync(Self.musicMetadataProperties, forMedia: identity) { [weak self] values in
      guard let self, self.transport.media == identity, !values.isEmpty else { return }
      self.applyMusicMetadata(values)
      self.postNotification(.yinaMediaTitleChanged)
    }
  }

  func getMediaTitle(withExtension: Bool = true) -> String {
    let mediaPath = withExtension ? info.currentURL?.path : info.currentURL?.deletingPathExtension().path
    return cachedMediaTitle ?? mediaPath ?? ""
  }

  func getMusicMetadata() -> (title: String, album: String, artist: String) {
    let chapter = info.chapters.first { $0.index == info.chapter }
    return (chapter?.title ?? cachedMediaTitle ?? "",
            cachedMusicAlbum ?? "",
            (chapter == nil ? nil : cachedChapterPerformer) ?? cachedMusicArtist ?? "")
  }

  /** Check if there are YINA filters saved in watch_later file. */
  private(set) var cachedVideoFilters: [MPVFilter] = []
  private(set) var cachedAudioFilters: [MPVFilter] = []
  private var filterRefreshPending = false
  private var filterRefreshAgain = false
  private var filterCompletions: [() -> Void] = []

  func refreshFilterSnapshot(completion: (() -> Void)? = nil) {
    guard info.state.active else { completion?(); return }
    if let completion { filterCompletions.append(completion) }
    guard !filterRefreshPending else { filterRefreshAgain = true; return }
    filterRefreshPending = true
    let callbacks = filterCompletions
    filterCompletions.removeAll()
    let identity = transport.media
    mpv.getPropertiesAsync([MPVProperty.vf, MPVProperty.af]) { [weak self] values in
      guard let self else { return }
      self.filterRefreshPending = false
      if self.info.state.active, self.transport.media == identity {
        func filters(_ node: Any?) -> [MPVFilter] {
          guard let list = node as? [[String: Any]] else { return [] }
          return list.compactMap(MPVController.decodeFilter)
        }
        if values[MPVProperty.vf] != nil { self.cachedVideoFilters = filters(values[MPVProperty.vf]) }
        if values[MPVProperty.af] != nil { self.cachedAudioFilters = filters(values[MPVProperty.af]) }
        self.applySavedFilterSnapshot()
      }
      callbacks.forEach { $0() }
      if self.filterRefreshAgain {
        self.filterRefreshAgain = false
        self.refreshFilterSnapshot()
      }
    }
  }

  func reloadSavedYINAfilters() { refreshFilterSnapshot() }

  private func applySavedFilterSnapshot() {
    info.cropFilter = nil
    info.flipFilter = nil
    info.mirrorFilter = nil
    info.delogoFilter = nil
    info.audioEqFilter = nil
    // vf
    let videoFilters = cachedVideoFilters
    for filter in videoFilters {
      guard let label = filter.label else { continue }
      switch label {
      case Constants.FilterName.crop:
        info.cropFilter = filter
        info.unsureCrop = ""
      case Constants.FilterName.flip:
        info.flipFilter = filter
      case Constants.FilterName.mirror:
        info.mirrorFilter = filter
      case Constants.FilterName.delogo:
        info.delogoFilter = filter
      default:
        break
      }
    }
    // af
    let audioFilters = cachedAudioFilters
    for filter in audioFilters {
      guard let label = filter.label else { continue }
      if label.hasPrefix(Constants.FilterName.audioEq) {
        info.audioEqFilter = filter
      }
    }
  }

  /**
   Get video duration, playback progress, and metadata, then save it to info.
   It may take some time to run this method, so it should be used in background.
   */
  func refreshCachedVideoInfo(forVideoPath path: String) {
    guard let dict = FFmpegController.probeVideoInfo(forFile: path) else { return }
    let progress: VideoTime? = {
      let url = URL(fileURLWithPath: path)
      guard let ignorePathInWatchLaterConfig else { return nil }
      let mpvMd5 = Utility.mpvWatchLaterMd5(url, ignorePathInWatchLaterConfig)
      return Utility.playbackProgressFromWatchLater(mpvMd5)
    }()
    self.info.setCachedVideoDurationAndProgress(path, (
      duration: dict["@iina_duration"] as? Double,
      progress: progress?.second
    ))
    var result: (title: String?, album: String?, artist: String?)
    dict.forEach { (k, v) in
      guard let key = k as? String else { return }
      switch key.lowercased() {
      case "title":
        result.title = v as? String
      case "album":
        result.album = v as? String
      case "artist":
        result.artist = v as? String
      default:
        break
      }
    }
    self.info.setCachedMetadata(path, result)
  }
}

extension PlayerCore: FFmpegControllerDelegate {

  func didUpdate(_ thumbnails: [FFThumbnail]?, forFile filename: String, withProgress progress: Int) {
    guard let currentFilePath = info.currentURL?.path, currentFilePath == filename else { return }
    log("Got new thumbnails, progress \(progress)")
    if let thumbnails {
      info.$thumbnails.withLock { $0.append(contentsOf: thumbnails) }
      if !thumbnails.isEmpty { info.thumbnailsReady = true }
    }
    info.thumbnailsProgress = Double(progress) / Double(ffmpegController.thumbnailCount)
  }

  func didGenerate(_ thumbnails: [FFThumbnail], forFile filename: String, succeeded: Bool) {
    guard let currentFilePath = info.currentURL?.path, currentFilePath == filename else { return }
    log("Got all thumbnails, succeeded=\(succeeded)")
    if succeeded {
      info.thumbnails = thumbnails
      info.thumbnailsReady = true
      info.thumbnailsProgress = 1
      // OSC thumbnails may be used in Now Playing. Notify the manager thumbnails are now available.
      DispatchQueue.main.async { NowPlayingInfoManager.shared.updateInfo() }
      if let cacheName = info.mpvMd5 {
        backgroundQueue.async {
          ThumbnailCache.write(self.info.thumbnails, forName: cacheName, forVideo: self.info.currentURL)
        }
      }
      events.emit(.thumbnailsReady)
    }
  }
}
