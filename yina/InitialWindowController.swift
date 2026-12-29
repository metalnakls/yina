//
//  InitialWindowController.swift
//  yina
//
//  Created by lhc on 27/6/2017.
//  Copyright © 2017 lhc. All rights reserved.
//

import Cocoa

// The cards provide the window's only visible edges. Keep keyboard navigation
// and the standard close action available on this transparent window.
private final class WelcomeWindow: CommonWindow {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
  override func performClose(_ sender: Any?) { close() }
}

extension ShowFolderSnapshotStore {
  // The same serial writer owns the archive and its compact launch index.
  // Never resolve a bookmark or read watch-later files on this path.
  static func historySaved(_ history: [PlaybackHistory], at url: URL) {
    let recent = history.prefix(limit).compactMap { entry -> ShowFolderHistoryItem? in
      guard entry.url.isFileURL, Utility.playableFileExt.contains(entry.url.pathExtension.lowercased()) else { return nil }
      return ShowFolderHistoryItem(url: entry.url, lastPlayedAt: entry.addedDate, position: 0,
                                   duration: entry.duration.second, thumbnailCacheName: entry.mpvMd5)
    }
    reconcile(recent, historyDate: historyDate(at: url), dismissals: ShowFolderDismissalStore.dismissedAtByFolder())
  }

  static func clearCards() {
    save([ShowFolder]())
  }
}

class InitialWindowController: NSWindowController {

  private static let maximumShowFolderCount = ShowFolderSnapshotStore.limit

  // No playback engine is needed while browsing. Reuse the same reservation
  // for rapid clicks until this presentation of Welcome closes.
  private weak var player: PlayerCore?

  fileprivate func playerForOpen() -> PlayerCore {
    if let player { return player }
    let target = PlayerCore.newPlayerCore
    player = target
    return target
  }

  var loaded = false

  private let mainView = InitialWindowContentView()
  private let emptyState = NSGlassEffectView()
  private let showFolderShelf = ShowFolderShelfView(frame: .zero)
  private var isShowingWelcome = false

  private let observedPrefKeys: [Preference.Key] = [.themeMaterial, .recordPlaybackHistory]
  private let historyQueue = DispatchQueue(label: "YINAWelcomeHistory", qos: .userInitiated)
  private let availabilityQueue = DispatchQueue(label: "YINAInitialWindowAvailability", qos: .utility)
  private let artworkQueue = DispatchQueue(label: "YINAInitialWindowArtwork", qos: .userInitiated)
  private let mediaOpenQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "YINAWelcomeMediaOpen"
    queue.qualityOfService = .userInitiated
    queue.maxConcurrentOperationCount = 2
    return queue
  }()
  private var openRequestGeneration = 0
  private var pendingMediaPreparationToken: UInt64?
  private var openingCardURL: URL?
  private(set) var opensCardDirectly = false
  private let coordinator = WelcomeWindowCoordinator()
  private let folderClassificationCache = WelcomeFolderClassificationCache()
  private var showFolders: [ShowFolder] = []
  private var showFolderGeneration: Int?
  private var episodeHistory: [URL: PlaybackHistory] = [:]
  private var pendingShowFolderResume: String?
  private typealias CachedShowArtwork = (key: String, position: Double, artwork: ShowFolderCardArtwork)
  private var showFolderArtworkCache: [URL: CachedShowArtwork] = [:]
  private var artworkRequests: [String: WelcomeArtworkRequest] = [:]
  private let movieDiscovery = WelcomeMovieDiscovery()

  override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
    guard let keyPath, let change else { return }

    switch keyPath {
    case Preference.Key.recordPlaybackHistory.rawValue, MovieFeedback.exclusionKey:
      historyDidUpdate()

    case Preference.Key.themeMaterial.rawValue:
      if let newValue = change[.newKey] as? Int {
        setMaterial(Preference.Theme(rawValue: newValue))
      }

    default:
      return
    }
  }

  init() {
    let window = WelcomeWindow(contentRect: NSRect(origin: .zero, size: ShowFolderShelfView.preferredSize),
                               styleMask: .borderless, backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.acceptsMouseMovedEvents = true
    window.isMovableByWindowBackground = true
    window.contentView = mainView
    super.init(window: window)
    configureWelcomeWindow()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private static func nonShowContainerPaths() -> Set<String> {
    var paths = ShowFolder.mountedVolumeRootPaths()
    paths.insert(FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path)
    paths.insert(URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).standardizedFileURL.path)
    for directory in [FileManager.SearchPathDirectory.desktopDirectory,
                      .documentDirectory, .downloadsDirectory, .moviesDirectory] {
      if let url = FileManager.default.urls(for: directory, in: .userDomainMask).first {
        paths.insert(url.standardizedFileURL.path)
      }
    }
    return paths
  }

  private func configureWelcomeWindow() {
    loaded = true
    mainView.registerForDraggedTypes([.nsFilenames, .nsURL, .string])
    mainView.wantsLayer = true
    showFolderShelf.frame = mainView.bounds
    showFolderShelf.fitWindow = { [weak self] extent in self?.fitWelcomeWindow(around: extent) }
    showFolderShelf.didFinishLastRemoval = { [weak self] in self?.updateEmptyState(animated: true) }
    showFolderShelf.isHidden = true
    mainView.addSubview(showFolderShelf)
    ShowFolderShelfView.installEmptyCard(emptyState, in: mainView, target: NSApp.delegate,
                                         action: #selector(AppDelegate.openFile(_:)))

    setMaterial(Preference.enum(for: .themeMaterial))

    observedPrefKeys.forEach { key in
      AppEnvironment.defaults.addObserver(self, forKeyPath: key.rawValue, options: .new, context: nil)
    }
    AppEnvironment.defaults.addObserver(self, forKeyPath: MovieFeedback.exclusionKey, options: .new, context: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(historyDidUpdate),
                                           name: .yinaHistoryUpdated, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(updateShelfWindowVisibility),
                                           name: NSWindow.didChangeOcclusionStateNotification, object: window)
    NotificationCenter.default.addObserver(self, selector: #selector(initialWindowWillClose),
                                           name: NSWindow.willCloseNotification, object: window)
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(availabilityDidChange),
                                                      name: NSWorkspace.didMountNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(availabilityDidChange),
                                                      name: NSWorkspace.didUnmountNotification, object: nil)
  }

  override func showWindow(_ sender: Any?) {
    if isShowingWelcome, window?.isVisible == true {
      super.showWindow(sender)
      return
    }
    // A reused window must not expose its previous episode before history loads.
    isShowingWelcome = true
    emptyState.isHidden = true
    showFolderShelf.prepareRenderer()
    centerWelcomeComposition()
    super.showWindow(sender)
    reloadData()
  }

  @objc private func historyDidUpdate() {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isShowingWelcome, self.window?.isVisible == true else { return }
      self.reloadData()
    }
  }

  @objc private func availabilityDidChange() {
    folderClassificationCache.invalidate()
    guard isShowingWelcome, window?.isVisible == true else { return }
    reloadData()
  }

  @objc private func initialWindowWillClose() {
    isShowingWelcome = false
    window?.ignoresMouseEvents = false
    window?.alphaValue = 1
    openingCardURL = nil
    opensCardDirectly = false
    pendingShowFolderResume = nil
    updateShelfWindowVisibility()
    openRequestGeneration &+= 1
    if let token = pendingMediaPreparationToken { player?.abandonMediaPreparation(token) }
    pendingMediaPreparationToken = nil
    player = nil
    mediaOpenQueue.cancelAllOperations()
    coordinator.invalidate()
    cancelArtworkRequests()
    movieDiscovery.reset()
    for movie in showFolders where movie.isMovie { showFolderArtworkCache.removeValue(forKey: movie.resumeURL) }
    showFolders = []
    episodeHistory = [:]
    showFolderGeneration = nil
    showFolderShelf.isHidden = true
    showFolderShelf.reload(shows: [], target: self, openAction: #selector(openShowFolderCard(_:)),
                           dismissAction: #selector(dismissShowFolderCard(_:)))
  }

  override func close() {
    isShowingWelcome = false
    updateShelfWindowVisibility()
    super.close()
  }

  func beginQuitBlur() -> Bool {
    guard isShowingWelcome, let window, window.isVisible, window.occlusionState.contains(.visible),
          !window.isMiniaturized, showFolderShelf.blurForQuit() else { return false }
    window.ignoresMouseEvents = true
    return true
  }

  private func centerWelcomeComposition() {
    guard let window, let screen = window.screen ?? NSScreen.main else { return }
    let rect = screen.visibleFrame
    let size = ShowFolderShelfView.preferredSize
    let fit = min(1, rect.width / size.width, rect.height / size.height)
    window.setFrame(NSRect(x: rect.midX - size.width * fit / 2, y: rect.midY - size.height * fit / 2,
                           width: size.width * fit, height: size.height * fit).integral, display: false)
    showFolderShelf.frame = mainView.bounds
  }

  /// Crop the window around the projected faces, keeping the layout canvas
  /// fixed on screen. Feeding the crop back into the orbit would rescale it.
  private func fitWelcomeWindow(around faces: CGRect) {
    guard let window, isShowingWelcome, !showFolderShelf.isHidden else { return }
    let canvas = showFolderShelf
    // Leave room for the trailing cards while the drag owns the window.
    var crop = faces.insetBy(dx: -35, dy: -30)
    crop.size.height += 22  // contact shadow and progress light
    let visible = canvas.convert(mainView.bounds, from: mainView)
    // Let ambient motion breathe inside the padding. Avoid a synchronous
    // WindowServer resize on every display-link tick.
    guard !visible.contains(crop.insetBy(dx: 9, dy: 9)) ||
          !crop.insetBy(dx: -15, dy: -15).contains(visible) else { return }
    var target = window.convertToScreen(canvas.convert(crop, to: nil)).integral
    if let screen = window.screen {
      target.origin.y -= max(0, target.maxY - screen.visibleFrame.maxY)
    }
    guard target != window.frame else { return }
    window.setFrame(target, display: false)
    canvas.setFrameOrigin(NSPoint(x: -crop.minX, y: crop.maxY - canvas.bounds.height))
  }

  @objc private func updateShelfWindowVisibility() {
    let visible = isShowingWelcome && window?.isVisible == true && (!showFolders.isEmpty || showFolderShelf.hasDepartures)
      && window?.occlusionState.contains(.visible) == true
    showFolderShelf.setPresented(visible)
  }

  private func updateEmptyState(animated: Bool = false) {
    guard isShowingWelcome else { return }
    let empty = showFolders.isEmpty && !showFolderShelf.hasDepartures
    showFolderShelf.isHidden = empty
    guard empty else {
      emptyState.isHidden = true
      return
    }
    guard emptyState.isHidden else { return }
    if !mainView.bounds.contains(emptyState.frame) { centerWelcomeComposition() }
    let fade = animated && !AccessibilityPreferences.motionReductionEnabled
    emptyState.alphaValue = fade ? 0 : 1
    emptyState.isHidden = false
    if fade {
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.18
        emptyState.animator().alphaValue = 1
      }
    }
  }

  private func reloadData() {
    guard !showFolderShelf.openingVideo else { return }
    coordinator.invalidate()
    let generation = coordinator.currentGeneration
    let allowed = showFolders.filter { !$0.isMovie || movieDiscovery.permits($0) }
    if allowed != showFolders { displayShowFolders(allowed) }
    let cachedCards = showFolders.isEmpty ? ShowFolderSnapshotStore.loadCards() : showFolders.filter { !$0.isMovie }
    if cachedCards.isEmpty && showFolders.isEmpty { updateEmptyState() }
    reloadShowFolders(cachedCards: cachedCards)
    movieDiscovery.refresh(excluding: Set(cachedCards.map(\.identityPath))) { [weak self] in
      self?.showFolderShelf.whenSettled { [weak self] in
        guard let self, self.isShowingWelcome, self.coordinator.isCurrent(generation) else { return }
        let shows = self.showFolders.filter { !$0.isMovie }
        let cards = self.combinedCards(shows: shows, movies: self.movieDiscovery.suggestions)
        if cards != self.showFolders { self.displayShowFolders(cards) }
      }
    }
  }

  private func combinedCards(shows: [ShowFolder], movies: [ShowFolder]) -> [ShowFolder] {
    let folders = Set(shows.map(\.identityPath))
    let allowed = movies.filter { !folders.contains($0.folderURL.path) && movieDiscovery.permits($0) }
    return shows + allowed.prefix(max(0, Self.maximumShowFolderCount - shows.count))
  }

  private func reloadShowFolders(cachedCards: [ShowFolder]) {
    let generation = coordinator.currentGeneration
    let firstBatch = showFolders.isEmpty && !cachedCards.isEmpty && Preference.bool(for: .recordPlaybackHistory)
    historyQueue.async { [weak self] in
      guard let self else { return }
      let now = Date()
      let archive = ShowFolderSnapshotStore.historyDate(at: Utility.playbackHistoryURL)
      let dismissals = ShowFolderDismissalStore.dismissedAtByFolder()
      if firstBatch, let archive {
        let current = ShowFolderSnapshotStore.loadCards(now: now, matching: archive).filter {
          $0.lastPlayedAt > (dismissals[$0.identityPath] ?? .distantPast)
        }
        if !current.isEmpty {
          DispatchQueue.main.async { [weak self] in
            guard let self, self.coordinator.isCurrent(generation), self.isShowingWelcome,
                  Preference.bool(for: .recordPlaybackHistory) else { return }
            // Keep the generation pending. A click is reserved immediately
            // and resolved against the latest episode by publishShelf.
            self.displayShowFolders(self.combinedCards(shows: current, movies: self.showFolders.filter(\.isMovie)))
          }
        }
      }
      let cutoffDate = now.addingTimeInterval(-ShowFolder.inactivityInterval)
      let history: [PlaybackHistory] = HistoryController.shared.$history.withLock { entries in
        entries.lazy.filter { $0.addedDate >= cutoffDate }
          .prefix(Self.maximumShowFolderCount).map { $0.detachedCopy() }
      }
      let lastURL = Preference.url(for: .iinaLastPlayedFilePath)
      let lastPosition = Preference.double(for: .iinaLastPlayedFilePosition)
      let cachedFolderPaths = ShowFolderSnapshotStore.load()
      let items: @Sendable (Bool) -> [ShowFolderHistoryItem] = { resolving in
        history.compactMap { entry in
          let url = resolving ? entry.resolvedURL().standardizedFileURL : entry.url
          guard url.isFileURL, Utility.playableFileExt.contains(url.pathExtension.lowercased()) else { return nil }
          let matchesLast = url == lastURL || entry.originalURL == lastURL
          let position = entry.mpvProgress?.second ?? (matchesLast && lastPosition > 0 ? lastPosition : 0)
          return ShowFolderHistoryItem(url: url, lastPlayedAt: entry.addedDate, position: position,
                                       duration: entry.duration.second, thumbnailCacheName: entry.mpvMd5)
        }
      }

      if !cachedCards.isEmpty {
        let early = ShowFolder.restoredCards(cachedCards, history: items(false), dismissals: dismissals)
        // One-time migration for saved cards. The old episode may still
        // supply a useful shape when history already points to a new one.
        let hints = cachedCards.compactMap { show -> (String, ShowCardFraming)? in
          let key = show.framingID
          guard ShowCardFraming.saved[key] == nil,
                let size = ThumbnailCache.cardDimensions(forName: show.artworkCacheName)
            else { return nil }
          return (key, ShowCardFraming(width: size.width, height: size.height))
        }
        let entries = Dictionary(history.map { ($0.url, $0.detachedCopy()) }, uniquingKeysWith: { first, _ in first })
        DispatchQueue.main.async { [weak self] in
          guard let self, self.coordinator.isCurrent(generation) else { return }
          for (key, frame) in hints where ShowCardFraming.saved[key] == nil { ShowCardFraming.saved[key] = frame }
          self.episodeHistory = entries
          self.publishShelf(early, generation: generation, validated: false, historyDate: archive)
        }
      }
      self.availabilityQueue.async { [weak self] in
        guard let self else { return }
        let historyItems = items(true)
        let entries = Dictionary(history.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let excludedContainerPaths = Self.nonShowContainerPaths()
        let historyGroupedPaths = ShowFolder.groupedFolderPaths(from: historyItems,
                                                                volumeRootPaths: excludedContainerPaths)
        let candidateFolders = Set(historyItems.map { $0.url.deletingLastPathComponent() })
          .filter { !excludedContainerPaths.contains($0.path) && !historyGroupedPaths.contains($0.path) }
        let playableExtensions = Set(Utility.playableFileExt)
        var folderPaths = historyGroupedPaths
        for folderURL in candidateFolders {
          switch self.folderClassificationCache.classification(of: folderURL,
                                                                playableExtensions: playableExtensions) {
          case .show:
            folderPaths.insert(folderURL.standardizedFileURL.path)
          case .unavailable where cachedFolderPaths.contains(folderURL.standardizedFileURL.path):
            // A persisted card is proof that this was a real show folder while
            // the volume was reachable. Rebuild it from current history so its
            // progress and episode remain current. Matching local artwork
            // is still usable while the source is offline.
            folderPaths.insert(folderURL.standardizedFileURL.path)
          case .notShow, .unavailable:
            break
          }
        }

        let cards = ShowFolder.make(from: historyItems,
                                    folderPaths: folderPaths,
                                    dismissedAtByFolder: dismissals,
                                    volumeRootPaths: excludedContainerPaths)

        DispatchQueue.main.async { [weak self] in
          guard let self, self.coordinator.isCurrent(generation) else { return }
          self.episodeHistory = entries
          self.publishShelf(cards, generation: generation, validated: true, historyDate: archive)
        }
      }
    }
  }

  private func publishShelf(_ cards: [ShowFolder], generation: Int, validated: Bool, historyDate: Date? = nil) {
    let combined = combinedCards(shows: cards, movies: showFolders.filter(\.isMovie))
    if combined != showFolders || showFolderGeneration != generation { displayShowFolders(combined) }
    // A user can start playback before the source drive responds. Keep the
    // local index current even when that cancels the later availability pass.
    if validated || (!cards.isEmpty && Set(cards.map(\.identityPath)) == ShowFolderSnapshotStore.load()) {
      ShowFolderSnapshotStore.save(cards, historyDate: historyDate)
    }
    self.showFolderGeneration = generation
    if let identity = self.pendingShowFolderResume {
      self.pendingShowFolderResume = nil
      if let token = self.pendingMediaPreparationToken, let player = self.player {
        self.pendingMediaPreparationToken = nil
        if !cards.contains(where: { $0.identityPath == identity }) {
          player.abandonMediaPreparation(token)
        } else if player.completeMediaPreparation(token) {
          self.resumeShowFolder(identity: identity)
        }
      }
    }
    if combined.isEmpty { updateEmptyState() }
  }

  // Look up every visible card locally. Serialize only movie decodes so a
  // missing film on a slow volume cannot hide the other cached pictures.
  private func requestNextMovieArtwork() {
    guard isShowingWelcome, !artworkRequests.values.contains(where: { $0.isMovie && $0.phase == .decoding }) else { return }
    for movie in showFolders where movie.isMovie && movieDiscovery.permits(movie) {
      guard let request = artworkRequests[movie.identityPath], request.phase == .waiting else { continue }
      request.start()
      return
    }
  }

  private func requestArtwork(for show: ShowFolder) {
    let key = show.identityPath
    guard artworkRequests[key] == nil else { return }
    showFolderShelf.checkArtworkCache(for: show)
    if let cached = showFolderArtworkCache[show.resumeURL], cached.key == show.thumbnailCacheName,
       show.matchesArtwork(cached.position) {
      showFolderShelf.setThumbnail(cached.artwork, for: show)
      return
    }
    showFolderArtworkCache[show.resumeURL] = nil
    let requestID = UUID()
    let request = WelcomeArtworkRequest(id: requestID, show: show) { [weak self] artwork, thumbnail in
      guard let self, self.artworkRequests[key]?.id == requestID else { return }
      self.artworkRequests[key] = nil
      defer { if show.isMovie { self.requestNextMovieArtwork() } }
      guard self.showFolders.contains(show), !show.isMovie || self.movieDiscovery.permits(show) else { return }
      guard let artwork else {
        self.showFolderShelf.artworkUnavailable(for: show)
        return
      }
      self.showFolderArtworkCache[show.resumeURL] = (show.thumbnailCacheName, show.artworkTime, artwork)
      self.showFolderShelf.setThumbnail(artwork, for: show)
      if let thumbnail {
        WelcomeArtworkRequest.store(thumbnail, for: show)
      }
    }
    artworkRequests[key] = request
    request.lookup(on: artworkQueue) { [weak self, weak request] artwork in
      guard let self, let request, self.artworkRequests[key] === request else { return }
      self.showFolderShelf.setThumbnail(artwork, for: show)
    } completion: { [weak self, weak request] current in
      guard let self, let request, self.artworkRequests[key] === request else { return }
      if let current {
        self.showFolderArtworkCache[show.resumeURL] = (show.thumbnailCacheName, show.artworkTime, current)
        self.artworkRequests[key] = nil
        return
      }
      self.showFolderShelf.loadMissingArtwork(for: show)
      request.phase = .waiting
      if show.isMovie { self.requestNextMovieArtwork() } else { request.start() }
    }
  }

  @objc private func openShowFolderCard(_ sender: NSButton) {
    guard let identifier = sender.identifier?.rawValue else { return }
    // Capture the gesture before folder validation or media preparation can outlive it.
    opensCardDirectly = showFolderShelf.commandClick
    resumeShowFolder(identity: identifier)
  }

  private func resumeShowFolder(identity: String) {
    if let movie = showFolders.first(where: { $0.identityPath == identity && $0.isMovie }) {
      openMedia(movie.resumeURL)
      return
    }
    // A history change can invalidate a visible card while a click is in flight.
    guard showFolderGeneration == coordinator.currentGeneration else {
      guard let card = showFolders.first(where: { $0.identityPath == identity }) else { return }
      pendingShowFolderResume = identity
      pendingMediaPreparationToken = playerForOpen().beginMediaPreparation(card.resumeURL)
      return
    }
    guard let show = showFolders.first(where: { $0.identityPath == identity }) else { return }
    openMedia(show.resumeURL)
  }

  private func openMedia(_ url: URL) {
    openingCardURL = url
    let entry = episodeHistory[url]
    let history = entry.map { [$0.detachedCopy()] } ?? []
    pendingShowFolderResume = nil
    openRequestGeneration &+= 1
    let generation = openRequestGeneration
    let player = playerForOpen()
    let token = player.beginMediaPreparation(url)
    pendingMediaPreparationToken = token
    mediaOpenQueue.cancelAllOperations()
    let operation = BlockOperation()
    operation.completionBlock = { [weak player] in
      DispatchQueue.main.async { player?.abandonMediaPreparation(token) }
    }
    operation.addExecutionBlock { [weak self, weak operation] in
      let media = operation?.isCancelled == false ? player.prepareMedia([url], history: history) : nil
      // The queue may release a finished operation before this main callback
      // runs. Record cancellation while the execution block still owns it;
      // generation, window, and player-token checks handle later cancellation.
      let eligible = operation?.isCancelled == false
      DispatchQueue.main.async { [weak self] in
        guard let self, self.openRequestGeneration == generation,
              self.window?.isVisible == true, eligible,
              let media, player.completeMediaPreparation(token) else {
          player.abandonMediaPreparation(token)
          return
        }
        player.openPreparedMedia(media)
        if self.pendingMediaPreparationToken == token { self.pendingMediaPreparationToken = nil }
      }
    }
    mediaOpenQueue.addOperation(operation)
  }

  func ownsCardOpen(_ owner: PlayerCore, token: UInt64) -> Bool {
    owner === player && isShowingWelcome && window?.isVisible == true &&
      pendingMediaPreparationToken == token && (openingCardURL != nil || pendingShowFolderResume != nil)
  }

  func stageCardOpen(_ owner: PlayerCore, token: UInt64) -> WelcomeCardPlayback? {
    guard ownsCardOpen(owner, token: token), let url = openingCardURL,
          let source = showFolderShelf.focusForPlayback(url) else { return nil }
    // Keep the chosen card and its rim stable while the first frame arrives.
    coordinator.invalidate()
    movieDiscovery.cancel()
    cancelArtworkRequests()
    window?.ignoresMouseEvents = true
    return WelcomeCardPlayback(welcome: self, frame: source.frame, radius: source.radius, picture: source.picture)
  }

  @objc private func dismissShowFolderCard(_ sender: NSMenuItem) {
    guard let identifier = sender.representedObject as? String,
          let show = showFolders.first(where: { $0.identityPath == identifier }) else { return }
    ShowCardFraming.saved[show.framingID] = nil
    if show.isMovie {
      movieDiscovery.remove(show, visible: showFolders)
      displayShowFolders(showFolders.filter { !$0.isMovie || movieDiscovery.permits($0) })
      return
    }
    ShowFolderDismissalStore.dismiss(show)
    let remaining = showFolders.filter { $0.identityPath != identifier }
    ShowFolderSnapshotStore.save(remaining)
    displayShowFolders(remaining)
    reloadData()
  }

  private func setMaterial(_ theme: Preference.Theme?) {
    guard let window, let theme else { return }
    window.appearance = NSAppearance(yinaTheme: theme)
  }

  private func displayShowFolders(_ cards: [ShowFolder]) {
    showFolders = cards
    for (identity, request) in artworkRequests where !cards.contains(where: { $0.identityPath == identity && request.matches($0) }) {
      request.cancel()
      artworkRequests.removeValue(forKey: identity)
    }
    showFolderShelf.reload(shows: cards,
                           target: self,
                           openAction: #selector(openShowFolderCard(_:)),
                           dismissAction: #selector(dismissShowFolderCard(_:)))
    let visibleEpisodes = Set(cards.map(\.resumeURL))
    showFolderArtworkCache = showFolderArtworkCache.filter { visibleEpisodes.contains($0.key) }
    for show in cards { requestArtwork(for: show) }
    updateEmptyState()
    updateShelfWindowVisibility()
    movieDiscovery.didDisplay(cards)
    requestNextMovieArtwork()
    if !cards.isEmpty, window?.firstResponder === window { window?.makeFirstResponder(showFolderShelf) }
  }

  override func keyDown(with event: NSEvent) {
    switch KeyCodeHelper.keyMap[event.keyCode]?.0 {
    case "LEFT", "UP":
      showFolderShelf.step(-1)
    case "RIGHT", "DOWN":
      showFolderShelf.step(1)
    case "ENTER", "KP_ENTER":
      if let identity = showFolderShelf.selectedIdentity {
        opensCardDirectly = event.modifierFlags.contains(.command)
        resumeShowFolder(identity: identity)
      }
    case "ESC":
      close()
    default:
      super.keyDown(with: event)
    }
  }

  private func cancelArtworkRequests() {
    artworkRequests.values.forEach { $0.cancel() }
    artworkRequests.removeAll()
  }
}

/// Main-actor ownership boundary for every asynchronous welcome-surface result.
/// Workers capture a generation and may only publish while it remains current.
@MainActor
private final class WelcomeWindowCoordinator {
  private(set) var currentGeneration = 0

  func invalidate() {
    currentGeneration &+= 1
  }

  func isCurrent(_ generation: Int) -> Bool {
    generation == currentGeneration
  }
}

/// Filesystem classification is only performed once per folder generation. The
/// workspace mount/unmount event invalidates it before any new result publishes.
private enum WelcomeFolderClassification {
  case show
  case notShow
  case unavailable
}

private final class WelcomeFolderClassificationCache {
  private struct Entry {
    let modificationDate: Date?
    let isShow: Bool
  }

  private let lock = NSLock()
  private var values: [String: Entry] = [:]

  func classification(of folderURL: URL,
                      playableExtensions: Set<String>) -> WelcomeFolderClassification {
    let path = folderURL.standardizedFileURL.path
    guard let resourceValues = try? folderURL.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
          resourceValues.isDirectory == true else { return .unavailable }
    let modificationDate = resourceValues.contentModificationDate
    lock.lock()
    if let entry = values[path], entry.modificationDate == modificationDate {
      lock.unlock()
      return entry.isShow ? .show : .notShow
    }
    lock.unlock()

    let result: Bool
    if let contents = try? FileManager.default.contentsOfDirectory(
      at: folderURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
      let playableFiles = contents.filter { playableExtensions.contains($0.pathExtension.lowercased()) && !$0.isExistingDirectory }
      result = ShowFolder.isEpisodeCollection(playableFiles)
    } else {
      return .unavailable
    }
    lock.lock()
    values[path] = Entry(modificationDate: modificationDate, isShow: result)
    lock.unlock()
    return result ? .show : .notShow
  }

  func invalidate() {
    lock.lock()
    values.removeAll()
    lock.unlock()
  }
}

/// Bridges the established asynchronous FFmpeg controller to one sharp,
/// saved-position card frame. It owns its controller until the delegate gives a
/// terminal result; no thumbnail work occurs on the main actor.
final class WelcomeArtworkRequest: NSObject, FFmpegControllerDelegate {
  enum Phase { case checking, waiting, decoding }
  var phase = Phase.checking
  private let known: ShowCardFraming?
  let id: UUID
  private let show: ShowFolder
  var isMovie: Bool { show.isMovie }
  private let completion: @MainActor (ShowFolderCardArtwork?, FFThumbnail?) -> Void
  private let saving: Bool
  // Access the decoder only on lifecycleQueue. Cache hits never need one.
  private var controller: FFmpegController?
  private let lifecycleQueue = DispatchQueue(label: "YINAWelcomeArtworkLifecycle", qos: .utility)

  init(id: UUID, show: ShowFolder, saving: Bool = false,
       completion: @escaping @MainActor (ShowFolderCardArtwork?, FFThumbnail?) -> Void) {
    self.id = id
    self.show = show
    self.saving = saving
    known = saving ? nil : ShowCardFraming.saved[show.framingID]
    self.completion = completion
    super.init()
  }

  // The shared queue reads local pixels only. File validation and legacy
  // import may block on a volume, so keep them off the other cards' path.
  @MainActor func lookup(on queue: DispatchQueue, publish: @escaping @MainActor (ShowFolderCardArtwork) -> Void,
                         completion: @escaping @MainActor (ShowFolderCardArtwork?) -> Void) {
    if let pending = Self.closing[show.artworkCacheName], pending.show.matchesArtwork(show.artworkTime) {
      pending.onSaved = { [weak self] in self?.lookup(on: queue, publish: publish, completion: completion) }
      return
    }
    readCache(on: queue, publish: publish, completion: completion)
  }

  private func readCache(on queue: DispatchQueue, publish: @escaping @MainActor (ShowFolderCardArtwork) -> Void,
                         completion: @escaping @MainActor (ShowFolderCardArtwork?) -> Void) {
    queue.async { [weak self] in
      guard let self else { return }
      let name = self.show.artworkCacheName
      let cached = self.read(name)
      if let cached {
        DispatchQueue.main.async { publish(cached.artwork) }
      }
      self.lifecycleQueue.async { [weak self] in
        guard let self else { return }
        if let cached {
          let current = cached.current &&
            ThumbnailCache.fileIsCached(forName: name, forVideo: self.show.resumeURL, allowUnavailableVideo: true)
          DispatchQueue.main.async { completion(current ? cached.artwork : nil) }
        } else {
          let legacy = self.legacyArtwork()
          DispatchQueue.main.async {
            if let legacy { publish(legacy.artwork) }
            completion(legacy?.current == true ? legacy?.artwork : nil)
          }
        }
      }
    }
  }

  private func read(_ key: String) -> (artwork: ShowFolderCardArtwork, current: Bool)? {
    // An earlier stop of this same episode still beats a loading effect
    // while a slow volume supplies the new checkpoint. Never promote it to
    // a cache hit or pick a distant frame from the timeline strip.
    let dedicated = key == show.artworkCacheName
    guard let saved = ThumbnailCache.readOneFrame(forName: key, nearest: show.artworkTime,
                                                  maximumDistance: dedicated ? nil : ShowFolder.artworkTolerance),
          let artwork = ShowFolderCardArtwork.make(from: saved.image, known: known),
          artwork.isSuitableCachedArtwork else { return nil }
    return (artwork, saved.preservesHDR && (show.isMovie || show.matchesArtwork(saved.position)))
  }

  private func legacyArtwork() -> (artwork: ShowFolderCardArtwork, current: Bool)? {
    guard !show.isMovie else { return nil }
    let name = show.artworkCacheName
    let url = show.resumeURL
    if ThumbnailCache.importLegacyPreview(forName: name, forVideo: url),
       let frame = read(name) { return frame }
    ThumbnailCache.importLegacyPreview(forName: show.thumbnailCacheName, forVideo: url)
    guard let frame = read(show.thumbnailCacheName),
          ThumbnailCache.fileIsCached(forName: show.thumbnailCacheName, forVideo: url, allowUnavailableVideo: true)
    else { return nil }
    return frame
  }

  private static let writer = DispatchQueue(label: "YINAWelcomeArtworkWriter", qos: .utility)
  @MainActor private static var closing: [String: WelcomeArtworkRequest] = [:]
  @MainActor private var onSaved: (() -> Void)?

  typealias Capture = (@escaping ([String: Any]?) -> Void) -> Void
  static let videoProperties = ["video-params/gamma", "video-params/primaries",
                                "video-params/colormatrix", "dwidth", "dheight"]

  // The raw command carries no color metadata. Restrict it to known 709
  // video at HD or below. Keep HDR and larger images on the source path.
  static func canCapture(_ values: [String: Any]) -> Bool {
    guard values["video-params/gamma"] as? String == "bt.1886",
          values["video-params/primaries"] as? String == "bt.709",
          values["video-params/colormatrix"] as? String == "bt.709",
          let width = values["dwidth"] as? Int64, let height = values["dheight"] as? Int64 else { return false }
    return (960...1920).contains(width) && (1...1080).contains(height)
  }

  private static func thumbnail(_ frame: [String: Any], at position: Double) -> FFThumbnail? {
    guard frame["format"] as? String == "rgba", let bytes = frame["data"] as? [UInt8],
          let w = frame["w"] as? Int64, let h = frame["h"] as? Int64, let row = frame["stride"] as? Int64,
          (960...1920).contains(w), (1...1080).contains(h), (w * 4...16384).contains(row),
          bytes.count >= row * h, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let provider = CGDataProvider(data: Data(bytes) as CFData),
          let image = CGImage(width: Int(w), height: Int(h), bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: Int(row), space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
          let target = CGContext(data: nil, width: 960, height: Int(960 * h / w), bitsPerComponent: 8,
                                 bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    target.interpolationQuality = .high
    target.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
    guard let data = target.data else { return nil }
    YINAConvertVideo709(data.assumingMemoryBound(to: UInt8.self), target.width, target.height, target.bytesPerRow)
    guard let reduced = target.makeImage() else { return nil }
    let thumbnail = FFThumbnail()
    thumbnail.image = NSImage(cgImage: reduced, size: .zero)
    thumbnail.realTime = position
    return thumbnail
  }

  // At the final checkpoint use the decoder's current picture when we can.
  // This avoids reopening a slow share. Never poll or capture the desktop.
  @MainActor static func cacheClosingFrame(url: URL, key: String, position: Double, duration: Double?,
                                          capture: Capture? = nil) {
    guard url.isFileURL, !key.isEmpty, position.isFinite, position >= 0,
          Preference.bool(for: .recordPlaybackHistory), Preference.integer(for: .maxThumbnailPreviewCacheSize) > 0,
          ShowFolder.isEpisodeFileURL(url) || ShowFolderSnapshotStore.load().contains(url.deletingLastPathComponent().path)
    else { return }
    let item = ShowFolderHistoryItem(url: url, lastPlayedAt: Date(), position: position,
                                     duration: duration ?? 0, thumbnailCacheName: key)
    let show = ShowFolder.episodeCard(folderURL: url.deletingLastPathComponent(), latest: item)
    ShowFolderSnapshotStore.checkpoint(show)
    let name = show.artworkCacheName
    if let previous = closing[name] {
      guard !previous.show.matchesArtwork(position) else { return }
      previous.cancel()
      closing[name] = nil
      previous.onSaved?()
    }
    let finish = HistoryController.shared.beginArtworkSave()
    let id = UUID()
    func saved() {
      defer { finish() }
      guard closing[name]?.id == id else { return }
      let request = closing.removeValue(forKey: name)
      request?.onSaved?()
    }
    let request = WelcomeArtworkRequest(id: id, show: show, saving: true) { _, thumbnail in
      guard closing[name]?.id == id, let thumbnail, Preference.bool(for: .recordPlaybackHistory) else {
        saved()
        return
      }
      store(thumbnail, for: show, completion: saved)
    }
    closing[name] = request
    if let capture {
      capture { [weak request] pixels in
        guard let request, closing[name]?.id == id else { return }
        guard let pixels else { request.start(); return }
        request.lifecycleQueue.async {
          let thumbnail = Self.thumbnail(pixels, at: position)
          DispatchQueue.main.async {
            guard let request = closing[name], request.id == id else { return }
            if let thumbnail { request.completion(nil, thumbnail) } else { request.start() }
          }
        }
      }
    } else {
      request.start()
    }
    // Bound the shutdown wait separately from the work. A window close
    // can finish its one seek even if the app is still open on a slow share.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { finish() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
      guard closing[name]?.id == id else { return }
      closing[name]?.cancel()
      saved()
    }
  }

  static func store(_ thumbnail: FFThumbnail, for show: ShowFolder, completion: @escaping @MainActor () -> Void = {}) {
    writer.async {
      ThumbnailCache.write([thumbnail], forName: show.artworkCacheName, forVideo: show.resumeURL, cardArtwork: true)
      DispatchQueue.main.async(execute: completion)
    }
  }

  func matches(_ show: ShowFolder) -> Bool { self.show == show }

  func start() {
    phase = .decoding
    lifecycleQueue.async { [self] in
      if saving, show.matchesArtwork(ThumbnailCache.cardPosition(forName: show.artworkCacheName)),
         ThumbnailCache.fileIsCached(forName: show.artworkCacheName, forVideo: show.resumeURL) {
        DispatchQueue.main.async { [completion] in completion(nil, nil) }
        return
      }
      let controller = FFmpegController()
      self.controller = controller
      controller.delegate = self
      controller.thumbnailCount = 1
      controller.generateThumbnail(forFile: show.resumeURL.path, atTime: show.artworkTime, thumbWidth: 960)
    }
  }

  func cancel() {
    lifecycleQueue.async { [self] in controller?.cancelThumbnailGeneration() }
  }

  func didUpdate(_ thumbnails: [FFThumbnail]?, forFile filename: String, withProgress progress: Int) {
    // A single saved-position frame has no intermediate UI state.
  }

  func didGenerate(_ thumbnails: [FFThumbnail], forFile filename: String, succeeded: Bool) {
    let thumbnail = succeeded ? thumbnails.first : nil
    // Finish image preparation before handing immutable pixels to AppKit.
    let artwork = saving ? nil : thumbnail?.image.flatMap { ShowFolderCardArtwork.make(from: $0, known: known) }
    DispatchQueue.main.async { [completion] in
      completion(artwork, thumbnail)
    }
  }
}


class InitialWindowContentView: NSView {

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    PlayerCore.acceptFromPasteboard(sender)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let welcome = window?.windowController as? InitialWindowController else { return false }
    return welcome.playerForOpen().openFromPasteboard(sender, useGlobalOpenRouting: true)
  }

}
