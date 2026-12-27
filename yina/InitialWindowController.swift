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

class InitialWindowController: NSWindowController {

  private static let maximumShowFolderCount = 20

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
  private let artworkQueue = DispatchQueue(label: "YINAInitialWindowArtwork", qos: .utility)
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
  private let coordinator = WelcomeWindowCoordinator()
  private let folderClassificationCache = WelcomeFolderClassificationCache()
  private var showFolders: [ShowFolder] = []
  private var showFolderGeneration: Int?
  private var episodeHistory: [URL: PlaybackHistory] = [:]
  private var pendingShowFolderResume: String?
  private typealias CachedShowArtwork = (position: Double?, artwork: ShowFolderCardArtwork)
  private var showFolderArtworkCache: [URL: CachedShowArtwork] = [:]
  private var artworkRequests: [String: WelcomeArtworkRequest] = [:]
  private let movieDiscovery = WelcomeMovieDiscovery()
  private var attemptedMovieArtwork = Set<String>()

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
    configureEmptyState()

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

  private func configureEmptyState() {
    let icon = NSImageView(image: NSImage(systemSymbolName: "play.circle", accessibilityDescription: nil)
      ?? NSImage(named: NSImage.applicationIconName)!)
    icon.contentTintColor = .secondaryLabelColor
    icon.imageScaling = .scaleProportionallyUpOrDown
    icon.translatesAutoresizingMaskIntoConstraints = false
    icon.setAccessibilityElement(false)
    let title = NSTextField(labelWithString: NSLocalizedString("welcome.play_something", value: "play something", comment: "Empty welcome window"))
    title.font = .systemFont(ofSize: 22, weight: .medium)
    title.textColor = .secondaryLabelColor
    title.alignment = .center
    let stack = NSStackView(views: [icon, title])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 12
    stack.edgeInsets = NSEdgeInsets(top: 20, left: 40, bottom: 20, right: 40)
    emptyState.contentView = stack
    emptyState.cornerRadius = 32
    emptyState.style = .regular
    emptyState.translatesAutoresizingMaskIntoConstraints = false
    emptyState.isHidden = true
    mainView.addSubview(emptyState)
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 56),
      icon.heightAnchor.constraint(equalToConstant: 56),
      emptyState.widthAnchor.constraint(greaterThanOrEqualToConstant: ShowFolderCardMetrics.standard.size.width),
      emptyState.heightAnchor.constraint(greaterThanOrEqualToConstant: ShowFolderCardMetrics.standard.size.height),
      emptyState.centerXAnchor.constraint(equalTo: mainView.centerXAnchor),
      emptyState.centerYAnchor.constraint(equalTo: mainView.centerYAnchor),
    ])
  }

  override func showWindow(_ sender: Any?) {
    if isShowingWelcome, window?.isVisible == true {
      super.showWindow(sender)
      return
    }
    // A reused window must not expose its previous episode before history loads.
    isShowingWelcome = true
    emptyState.isHidden = true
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
    attemptedMovieArtwork.removeAll()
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
    crop.size.height += 22  // soft reflection below the lowest face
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
    historyQueue.async { [weak self] in
      guard let self else { return }
      let now = Date()
      let cutoffDate = now.addingTimeInterval(-ShowFolder.inactivityInterval)
      let history: [PlaybackHistory] = HistoryController.shared.$history.withLock { entries in
        entries.lazy.filter { $0.addedDate >= cutoffDate }
          .prefix(Self.maximumShowFolderCount).map { $0.detachedCopy() }
      }
      let lastURL = Preference.url(for: .iinaLastPlayedFilePath)
      let lastPosition = Preference.double(for: .iinaLastPlayedFilePosition)
      let dismissals = ShowFolderDismissalStore.dismissedAtByFolder()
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
                let size = ThumbnailCache.cardDimensions(forName: WelcomeArtworkRequest.cacheName(for: show))
            else { return nil }
          return (key, ShowCardFraming(width: size.width, height: size.height))
        }
        let entries = Dictionary(history.map { ($0.url, $0.detachedCopy()) }, uniquingKeysWith: { first, _ in first })
        DispatchQueue.main.async { [weak self] in
          guard let self, self.coordinator.isCurrent(generation) else { return }
          for (key, frame) in hints where ShowCardFraming.saved[key] == nil { ShowCardFraming.saved[key] = frame }
          self.episodeHistory = entries
          self.publishShelf(early, generation: generation, validated: false)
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
            // progress and episode remain current, but keep it glass-only until
            // the source can be validated again.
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
          self.publishShelf(cards, generation: generation, validated: true)
        }
      }
    }
  }

  private func publishShelf(_ cards: [ShowFolder], generation: Int, validated: Bool) {
    let combined = combinedCards(shows: cards, movies: showFolders.filter(\.isMovie))
    let needsArtwork = combined != showFolders || showFolderGeneration != generation
    if combined != showFolders { displayShowFolders(combined) }
    if validated { ShowFolderSnapshotStore.save(cards) }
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
    guard needsArtwork else { return }

    // Publish before decoding any images or checking video metadata.
    let cachedArtwork = self.showFolderArtworkCache
    self.artworkQueue.async { [weak self] in
      self?.loadShowFolderArtwork(for: cards, generation: generation, cachedArtwork: cachedArtwork)
    }
  }

  private func loadShowFolderArtwork(for cards: [ShowFolder], generation: Int,
                                     cachedArtwork: [URL: CachedShowArtwork]) {
    for show in cards {
      if WelcomeArtworkRequest.isCurrent(cachedArtwork[show.resumeURL]?.position, for: show) {
        continue
      }
      let known = ShowCardFraming.saved[show.framingID]
      let cacheKey = WelcomeArtworkRequest.cacheName(for: show)
      ThumbnailCache.importLegacyPreview(forName: cacheKey, forVideo: show.resumeURL)
      ThumbnailCache.importLegacyPreview(forName: show.thumbnailCacheName, forVideo: show.resumeURL)

      let savedFrame = ThumbnailCache.fileIsCached(forName: cacheKey, forVideo: show.resumeURL, allowUnavailableVideo: true)
        ? ThumbnailCache.readOneFrame(forName: cacheKey, nearest: show.position) : nil
      let savedArtwork = savedFrame.flatMap { ShowFolderCardArtwork.make(from: $0.image, known: known) }
        .flatMap { $0.isSuitableCachedArtwork ? $0 : nil }
      let fallback = savedArtwork == nil && cachedArtwork[show.resumeURL] == nil &&
        ThumbnailCache.fileIsCached(forName: show.thumbnailCacheName, forVideo: show.resumeURL, allowUnavailableVideo: true)
        ? ThumbnailCache.readOne(forName: show.thumbnailCacheName, nearest: show.position) : nil
      let fallbackArtwork = fallback.flatMap { ShowFolderCardArtwork.make(from: $0, known: known) }
        .flatMap { $0.isSuitableCachedArtwork ? $0 : nil }
      let artwork = savedArtwork ?? fallbackArtwork
      // A legacy SDR JPEG is still a useful first paint. Refresh it once
      // from the source, even if its saved timestamp matches exactly.
      let savedPosition = savedArtwork != nil && savedFrame?.preservesHDR == true ? savedFrame?.position : nil
      DispatchQueue.main.async { [weak self] in
        guard let self, self.coordinator.isCurrent(generation), self.showFolders.contains(show) else { return }
        // The disk read began before this main-queue callback. Never let it
        // replace a frame published by a newer decode in the meantime.
        let captured = cachedArtwork[show.resumeURL]?.artwork.image
        let current = self.showFolderArtworkCache[show.resumeURL]?.artwork.image
        let currentPosition = self.showFolderArtworkCache[show.resumeURL]?.position
        let diskDistance = savedPosition.map { abs($0 - show.position) }
        let currentDistance = currentPosition.map { abs($0 - show.position) }
        let diskIsCloser = current == nil || (diskDistance ?? .infinity) < (currentDistance ?? .infinity)
        if current === captured, diskIsCloser, let artwork,
           !artwork.isDark || self.showFolderArtworkCache[show.resumeURL]?.artwork.isDark != false {
          self.showFolderArtworkCache[show.resumeURL] = (savedPosition, artwork)
          self.showFolderShelf.setThumbnail(artwork, for: show)
        }
        let position = self.showFolderArtworkCache[show.resumeURL]?.position
        if !WelcomeArtworkRequest.isCurrent(position, for: show) {
          self.requestArtwork(for: show)
        }
      }
    }
  }

  private func requestNextMovieArtwork() {
    guard isShowingWelcome, !artworkRequests.values.contains(where: \.isMovie),
          let movie = showFolders.first(where: {
            $0.isMovie && !attemptedMovieArtwork.contains($0.identityPath) && movieDiscovery.permits($0)
          }) else { return }
    attemptedMovieArtwork.insert(movie.identityPath)
    requestArtwork(for: movie)
  }

  private func requestArtwork(for show: ShowFolder) {
    if let existing = artworkRequests[show.identityPath] {
      guard !existing.matches(show) else { return }
      existing.cancel()
      artworkRequests.removeValue(forKey: show.identityPath)
    }
    let requestID = UUID()
    let request = WelcomeArtworkRequest(id: requestID, show: show) { [weak self] artwork, thumbnail in
      guard let self else { return }
      guard self.artworkRequests[show.identityPath]?.id == requestID else { return }
      defer {
        self.artworkRequests.removeValue(forKey: show.identityPath)
        if show.isMovie { self.requestNextMovieArtwork() }
      }
      guard !show.isMovie || self.movieDiscovery.permits(show) else { return }
      guard self.showFolders.contains(where: {
        $0.identityPath == show.identityPath && $0.resumeURL == show.resumeURL && $0.position == show.position
      }) else { return }
      guard let artwork else {
        self.showFolderShelf.artworkUnavailable(for: show)
        return
      }
      // Don't replace a usable picture of this exact episode with a fade
      // to black. The resume position and progress light are independent.
      if artwork.isDark, let prior = self.showFolderArtworkCache[show.resumeURL]?.artwork, !prior.isDark {
        self.showFolderArtworkCache[show.resumeURL] = (show.position, prior)
        return
      }
      self.showFolderArtworkCache[show.resumeURL] = (show.position, artwork)
      self.showFolderShelf.setThumbnail(artwork, for: show)
      if !show.isMovie, let thumbnail {
        self.artworkQueue.async {
          ThumbnailCache.write([thumbnail], forName: WelcomeArtworkRequest.cacheName(for: show),
                               forVideo: show.resumeURL, cardArtwork: true)
        }
      }
    }
    artworkRequests[show.identityPath] = request
    request.start()
  }

  @objc private func openShowFolderCard(_ sender: NSButton) {
    guard let identifier = sender.identifier?.rawValue else { return }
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
    return WelcomeCardPlayback(welcome: self, frame: source.frame, radius: source.radius)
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
    attemptedMovieArtwork.formIntersection(cards.map(\.identityPath))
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
    for show in cards {
      if let cached = showFolderArtworkCache[show.resumeURL] {
        showFolderShelf.setThumbnail(cached.artwork, for: show)
      }
    }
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
      if let identity = showFolderShelf.selectedIdentity { resumeShowFolder(identity: identity) }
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
private final class WelcomeArtworkRequest: NSObject, FFmpegControllerDelegate {
  private let known: ShowCardFraming?
  let id: UUID
  private let show: ShowFolder
  var isMovie: Bool { show.isMovie }
  private let completion: (ShowFolderCardArtwork?, FFThumbnail?) -> Void
  private let controller = FFmpegController()
  private let lifecycleQueue = DispatchQueue(label: "YINAWelcomeArtworkLifecycle", qos: .utility)

  init(id: UUID, show: ShowFolder, completion: @escaping (ShowFolderCardArtwork?, FFThumbnail?) -> Void) {
    self.id = id
    self.show = show
    known = ShowCardFraming.saved[show.framingID]
    self.completion = completion
    super.init()
    controller.delegate = self
    controller.thumbnailCount = 1
  }

  static func cacheName(for show: ShowFolder) -> String {
    "welcome-artwork-960-\(show.thumbnailCacheName)"
  }

  static func isCurrent(_ position: Double?, for show: ShowFolder) -> Bool {
    guard let position else { return false }
    return abs(position - show.position) <= 1.0 / 24
  }

  func matches(_ show: ShowFolder) -> Bool {
    self.show.resumeURL == show.resumeURL && self.show.position == show.position
  }

  func start() {
    lifecycleQueue.async { [self] in
      controller.generateThumbnail(forFile: show.resumeURL.path, atTime: show.isMovie ? 90 : show.position, thumbWidth: 960)
    }
  }

  func cancel() {
    lifecycleQueue.async { [self] in controller.cancelThumbnailGeneration() }
  }

  func didUpdate(_ thumbnails: [FFThumbnail]?, forFile filename: String, withProgress progress: Int) {
    // A single saved-position frame has no intermediate UI state.
  }

  func didGenerate(_ thumbnails: [FFThumbnail], forFile filename: String, succeeded: Bool) {
    let thumbnail = succeeded ? thumbnails.first : nil
    // Finish image preparation before handing immutable pixels to AppKit.
    let artwork = thumbnail?.image.flatMap { ShowFolderCardArtwork.make(from: $0, known: known) }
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
