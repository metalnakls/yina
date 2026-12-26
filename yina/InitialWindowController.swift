//
//  InitialWindowController.swift
//  yina
//
//  Created by lhc on 27/6/2017.
//  Copyright © 2017 lhc. All rights reserved.
//

import Cocoa
import SwiftUI
import UniformTypeIdentifiers

class InitialWindowController: NSWindowController {

  private static let maximumShowFolderCount = 20
  private static let maximumRecentDocumentCount = 20
  private static let recentListWidth: CGFloat = 400
  private static let maximumRecentWindowHeight: CGFloat = 560
  private static let minimumVisibleRecentRows = 4
  private static let recentListBottomInset: CGFloat = 16

  private struct RecentDocument {
    let url: URL
    var isAvailable: Bool
    var history: PlaybackHistory? = nil
  }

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

  private let recentListModel = WelcomeRecentsModel()
  private var recentListHost: NSHostingView<WelcomeRecentsView>?
  private let visualEffectView = NSVisualEffectView()
  private let cardEdgeAccessory = NSTitlebarAccessoryViewController()
  private let mainView = InitialWindowContentView()
  private let emptyStateView = NSStackView()

  private let observedPrefKeys: [Preference.Key] = [.themeMaterial]
  private let historyQueue = DispatchQueue(label: "YINAWelcomeHistory", qos: .userInitiated)
  private let availabilityQueue = DispatchQueue(label: "YINAInitialWindowAvailability", qos: .utility)
  private let artworkQueue = DispatchQueue(label: "YINAInitialWindowArtwork", qos: .utility)
  private let recentDocumentsQueue = DispatchQueue(label: "YINAInitialWindowRecents", qos: .utility)
  private let mediaOpenQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "YINAWelcomeMediaOpen"
    queue.qualityOfService = .userInitiated
    queue.maxConcurrentOperationCount = 2
    return queue
  }()
  private var openRequestGeneration = 0
  private var pendingMediaPreparationToken: UInt64?
  private let iconQueue = DispatchQueue(label: "YINAInitialWindowIcons", qos: .utility)
  private var pendingIconExtensions = Set<String>()
  private let coordinator = WelcomeWindowCoordinator()
  private let folderClassificationCache = WelcomeFolderClassificationCache()
  private var isCheckingAvailability = false
  private var isRecentListKeyboardActive = false
  private let showFolderShelf = ShowFolderShelfView()
  private var shelfWindow: NSWindow?
  private var isShowingWelcome = false
  private var mainViewHeightConstraint: NSLayoutConstraint?
  private var recentScrollOffset: CGFloat = 0
  private var recentContentHeight: CGFloat?
  private var recentNativeOffset: CGFloat?
  private var recentResizePending = false
  private var isResizingRecentWindow = false
  private var recentLayoutRevision = 0
  private var showFolders: [ShowFolder] = []
  private var showFolderGeneration: Int?
  private var episodeHistory: [URL: PlaybackHistory] = [:]
  private var pendingShowFolderResume: String?
  private var documentIconCache: [String: NSImage] = [:]
  private typealias CachedShowArtwork = (position: Double?, artwork: ShowFolderCardArtwork)
  private var showFolderArtworkCache: [URL: CachedShowArtwork] = [:]
  private var artworkRequests: [String: WelcomeArtworkRequest] = [:]

  override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
    guard let keyPath, let change else { return }

    switch keyPath {

    case Preference.Key.themeMaterial.rawValue:
      if let newValue = change[.newKey] as? Int {
        setMaterial(Preference.Theme(rawValue: newValue))
      }

    default:
      return
    }
  }

  private var recentDocuments: [RecentDocument] = []
  private var watchingRooms: [SharedShowLAN.Room] = []
  private var joiningRoomID: UUID?
  private var joinStatus: String?

  private static func watchingIdentity(_ room: SharedShowLAN.Room) -> String {
    "shared-room:\(room.id.uuidString)"
  }

  init() {
    let window = CommonWindow(contentRect: NSRect(x: 0, y: 0, width: Self.recentListWidth,
                                                  height: Self.maximumRecentWindowHeight),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered,
                              defer: false)
    window.contentView = mainView
    super.init(window: window)
    configureWelcomeWindow()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func documentIdentity(_ url: URL) -> String {
    url.isFileURL ? url.path : url.absoluteString
  }

  private static func isDocumentAvailable(_ url: URL) -> Bool {
    !url.isFileURL || FileManager.default.fileExists(atPath: url.path)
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

  private static func folderContainsMultiplePlayableFiles(_ folderURL: URL,
                                                          playableExtensions: Set<String>) -> Bool {
    guard let contents = try? FileManager.default.contentsOfDirectory(
      at: folderURL,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]) else { return false }
    var playableCount = 0
    for url in contents where playableExtensions.contains(url.pathExtension.lowercased()) && !url.isExistingDirectory {
      playableCount += 1
      if playableCount == 2 { return true }
    }
    return false
  }

  private static func folderHasYINAMetadata(_ folderURL: URL) -> Bool {
    FileManager.default.fileExists(atPath: folderURL.appendingPathComponent(".yina.json").path)
  }

  private func makeRecentDocumentsList(excludingFolderPaths: Set<String>,
                                       excludingDocumentIdentities: Set<String>,
                                       appKitRecents: [URL]) -> [RecentDocument] {
    let now = Date()
    let cutoffDate = now.addingTimeInterval(-ShowFolder.inactivityInterval)
    let dismissed = WelcomeRecentDismissals.dates
    var seen = Set<String>()
    var urls: [URL] = []
    var snapshots: [URL: PlaybackHistory] = [:]

    func append(_ url: URL, playedAt: Date? = nil) {
      guard urls.count < Self.maximumRecentDocumentCount else { return }
      let identity = documentIdentity(url)
      if let date = dismissed[identity] {
        guard let playedAt, playedAt > date else { return }
      }
      if url.isFileURL,
         excludingFolderPaths.contains(url.deletingLastPathComponent().standardizedFileURL.path) {
        return
      }
      guard !excludingDocumentIdentities.contains(identity), seen.insert(identity).inserted else { return }
      urls.append(url)
    }

    if Preference.bool(for: .recordRecentFiles) {
      // History is newest first. Detach only candidates needed to fill the list.
      for entry in HistoryController.shared.history where entry.addedDate >= cutoffDate {
        let snapshot = entry.detachedCopy()
        let url = snapshot.resolvedURL()
        let previousCount = urls.count
        append(url, playedAt: entry.addedDate)
        if urls.count > previousCount { snapshots[url] = snapshot }
        if urls.count == Self.maximumRecentDocumentCount { break }
      }
    } else {
      for url in appKitRecents {
        append(url)
        if urls.count == Self.maximumRecentDocumentCount { break }
      }
    }

    return urls.map { url in
      RecentDocument(url: url, isAvailable: Self.isDocumentAvailable(url), history: snapshots[url])
    }
  }

  private func configureWelcomeWindow() {
    loaded = true
    configureWindowAppearance()
    configureCenteredLayout()
    configureShelfWindow()
    configureEmptyState()

    setMaterial(Preference.enum(for: .themeMaterial))

    observedPrefKeys.forEach { key in
      AppEnvironment.defaults.addObserver(self, forKeyPath: key.rawValue, options: .new, context: nil)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(historyDidUpdate),
                                           name: .yinaHistoryUpdated, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(showExtensionsDidChange),
                                           name: Preference.showExtensionsDidChange, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(welcomeWindowMoved),
                                           name: NSWindow.didMoveNotification, object: window)
    NotificationCenter.default.addObserver(self, selector: #selector(initialWindowWillClose),
                                           name: NSWindow.willCloseNotification, object: window)
    NotificationCenter.default.addObserver(self, selector: #selector(welcomeDidBecomeActive),
                                           name: NSApplication.didBecomeActiveNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(availabilityDidChange),
                                                      name: NSWorkspace.didMountNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(availabilityDidChange),
                                                      name: NSWorkspace.didUnmountNotification, object: nil)
    if AppEnvironment.sharedShowEnabled {
      NotificationCenter.default.addObserver(self, selector: #selector(sharedRoomsDidChange),
                                             name: .yinaSharedRoomsChanged, object: nil)
      NotificationCenter.default.addObserver(self, selector: #selector(sharedShowDidChange),
                                             name: .yinaSharedShowChanged, object: nil)
    }
  }



  private func configureWindowAppearance() {
    guard let window else { return }
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    window.titlebarSeparatorStyle = .none
    window.titleVisibility = .hidden
    cardEdgeAccessory.layoutAttribute = .bottom
    cardEdgeAccessory.automaticallyAdjustsSize = false
    cardEdgeAccessory.preferredScrollEdgeEffectStyle = .soft
    cardEdgeAccessory.view = NSView(frame: .zero)
    cardEdgeAccessory.isHidden = true
    window.addTitlebarAccessoryViewController(cardEdgeAccessory)
    window.isMovableByWindowBackground = true
    window.isReleasedWhenClosed = false
    window.autorecalculatesKeyViewLoop = true
    window.contentView?.registerForDraggedTypes([.nsFilenames, .nsURL, .string])
    mainView.translatesAutoresizingMaskIntoConstraints = false
    mainView.wantsLayer = true

  }

  private func configureCenteredLayout() {
    guard let window else { return }

    window.standardWindowButton(.closeButton)?.isHidden = true
    window.standardWindowButton(.miniaturizeButton)?.isHidden = true
    window.standardWindowButton(.zoomButton)?.isHidden = true

    visualEffectView.translatesAutoresizingMaskIntoConstraints = false
    visualEffectView.material = .underWindowBackground
    visualEffectView.blendingMode = .behindWindow
    visualEffectView.state = .active
    mainView.addSubview(visualEffectView)

    recentListModel.open = { [weak self] identity in
      guard let self else { return }
      if AppEnvironment.sharedShowEnabled, let room = self.watchingRooms.first(where: { Self.watchingIdentity($0) == identity }) {
        let player = self.playerForOpen()
        guard SharedShowLAN.shared.join(room, player: player) else {
          self.joiningRoomID = nil
          self.joinStatus = "Room no longer available"
          self.publishWatchingRooms()
          self.publishJoinStatus()
          return
        }
        self.joiningRoomID = room.id
        self.joinStatus = player.sharedShow?.watchStatus ?? "Connecting to \(room.hostName)"
        self.publishJoinStatus()
        return
      }
      guard let row = self.recentDocuments.firstIndex(where: { self.documentIdentity($0.url) == identity }) else { return }
      self.openRecentItemFromTable(row)
    }
    recentListModel.selectionChanged = { [weak self] selection in
      guard let self else { return }
      self.isRecentListKeyboardActive = selection != nil
      self.showFolderShelf.setKeyboardSelectedCard(identityPath: selection == nil ? self.showFolders.first?.identityPath : nil)
    }
    recentListModel.dismiss = { [weak self] id in self?.dismissRecent(id) }
    recentListModel.scrolled = { [weak self] geometry in self?.recentListDidScroll(geometry) }
    let recentListHost = NSHostingView(rootView: WelcomeRecentsView(model: recentListModel))
    recentListHost.safeAreaRegions = []
    recentListHost.translatesAutoresizingMaskIntoConstraints = false
    recentListHost.wantsLayer = true
    recentListHost.layer?.backgroundColor = NSColor.clear.cgColor
    self.recentListHost = recentListHost
    mainView.addSubview(recentListHost)

    let rowHeight = CGFloat(32 + 2)
    let initialHeight = recentTopInset +
      rowHeight * CGFloat(Self.minimumVisibleRecentRows) + Self.recentListBottomInset
    let heightConstraint = mainView.heightAnchor.constraint(equalToConstant: initialHeight)
    mainViewHeightConstraint = heightConstraint
    NSLayoutConstraint.activate([
      mainView.widthAnchor.constraint(equalToConstant: Self.recentListWidth),
      heightConstraint,
      visualEffectView.leadingAnchor.constraint(equalTo: mainView.leadingAnchor),
      visualEffectView.trailingAnchor.constraint(equalTo: mainView.trailingAnchor),
      visualEffectView.topAnchor.constraint(equalTo: mainView.topAnchor),
      visualEffectView.bottomAnchor.constraint(equalTo: mainView.bottomAnchor),
      recentListHost.leadingAnchor.constraint(equalTo: mainView.leadingAnchor),
      recentListHost.trailingAnchor.constraint(equalTo: mainView.trailingAnchor),
      recentListHost.topAnchor.constraint(equalTo: mainView.topAnchor),
      recentListHost.bottomAnchor.constraint(equalTo: mainView.bottomAnchor),
    ])
    mainView.layoutSubtreeIfNeeded()
    updateRecentLayout(resetScrollPosition: true)
  }

  private func configureShelfWindow() {
    guard let window else { return }
    let shelf = ShowFolderShelfWindow(contentRect: NSRect(x: 0, y: 0,
                                            width: ShowFolderShelfView.preferredWidth,
                                            height: ShowFolderShelfView.height),
                         styleMask: [.borderless], backing: .buffered, defer: false)
    shelf.isOpaque = false
    shelf.backgroundColor = .clear
    shelf.hasShadow = false
    shelf.isReleasedWhenClosed = false
    shelf.level = window.level
    shelf.collectionBehavior = [.transient, .auxiliary, .ignoresCycle]
    shelf.isExcludedFromWindowsMenu = true
    shelf.contentView = showFolderShelf
    shelf.appearance = window.appearance
    shelfWindow = shelf
    window.addChildWindow(shelf, ordered: .above)
    updateShelfWindowFrame()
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
    emptyStateView.orientation = .vertical
    emptyStateView.alignment = .centerX
    emptyStateView.spacing = 16
    emptyStateView.translatesAutoresizingMaskIntoConstraints = false
    emptyStateView.addArrangedSubview(icon)
    emptyStateView.addArrangedSubview(title)
    mainView.addSubview(emptyStateView)
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 64),
      icon.heightAnchor.constraint(equalToConstant: 64),
      emptyStateView.centerXAnchor.constraint(equalTo: mainView.centerXAnchor),
      emptyStateView.centerYAnchor.constraint(equalTo: mainView.centerYAnchor),
    ])
    updateEmptyState()
  }

  private func updateEmptyState() {
    let isEmpty = showFolders.isEmpty && recentDocuments.isEmpty && watchingRooms.isEmpty && joinStatus == nil
    emptyStateView.isHidden = !isEmpty
    recentListHost?.isHidden = recentDocuments.isEmpty && watchingRooms.isEmpty && joinStatus == nil
    showFolderShelf.isHidden = showFolders.isEmpty
    updateShelfWindowVisibility()
  }

  override func showWindow(_ sender: Any?) {
    if isShowingWelcome, window?.isVisible == true {
      super.showWindow(sender)
      return
    }
    // A reused window must not expose its previous episode before history loads.
    showFolders = []
    isShowingWelcome = true
    if AppEnvironment.sharedShowEnabled {
      joiningRoomID = nil
      joinStatus = nil
      publishJoinStatus()
      SharedShowLAN.shared.startDiscovery()
      publishWatchingRooms()
    }
    updateRecentLayout(resetScrollPosition: true, preserveTop: false)
    centerWelcomeComposition()
    super.showWindow(sender)
    updateShelfWindowFrame()
    if recentListModel.selection != nil { recentListModel.selection = nil }
    isRecentListKeyboardActive = false
    reloadData(restoringSnapshot: true)
  }

  @objc private func historyDidUpdate() {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isShowingWelcome, self.window?.isVisible == true else { return }
      self.reloadData()
    }
  }

  @objc private func sharedRoomsDidChange() {
    guard isShowingWelcome, window?.isVisible == true else { return }
    publishWatchingRooms()
  }

  @objc private func sharedShowDidChange(_ notification: Notification) {
    guard isShowingWelcome, window?.isVisible == true, joiningRoomID != nil,
          let player, (notification.object as? PlayerCore) === player else { return }
    joinStatus = player.sharedShow?.watchStatus ?? "Watch Together ended"
    publishJoinStatus()
  }

  @objc private func showExtensionsDidChange() {
    publishRecentItems()
  }

  @objc private func welcomeDidBecomeActive() {
    guard isShowingWelcome, window?.isVisible == true else { return }
    refreshRecentDocumentAvailability()
  }

  @objc private func availabilityDidChange() {
    guard window?.isVisible == true else { return }
    folderClassificationCache.invalidate()
    reloadData()
  }

  @objc private func initialWindowWillClose() {
    isShowingWelcome = false
    pendingShowFolderResume = nil
    updateShelfWindowVisibility()
    openRequestGeneration &+= 1
    if let token = pendingMediaPreparationToken { player?.abandonMediaPreparation(token) }
    pendingMediaPreparationToken = nil
    player = nil
    mediaOpenQueue.cancelAllOperations()
    stopAvailabilityRefresh()
  }

  override func close() {
    isShowingWelcome = false
    updateShelfWindowVisibility()
    super.close()
  }

  private func centerWelcomeComposition() {
    guard let window, let screen = window.screen ?? NSScreen.main else { return }
    let visibleFrame = screen.visibleFrame
    let windowFrame = window.frame
    let cardOverflow = showFolders.isEmpty ? 0 : ShowFolderCardView.size.height * 3 / 4
    let lowerBound = visibleFrame.minY
    let upperBound = max(lowerBound, visibleFrame.maxY - windowFrame.height - cardOverflow)
    let originY = min(max(visibleFrame.midY - (windowFrame.height + cardOverflow) / 2,
                          lowerBound), upperBound)
    window.setFrameOrigin(NSPoint(x: visibleFrame.midX - windowFrame.width / 2, y: originY))
    updateShelfWindowFrame()
  }

  @objc private func welcomeWindowMoved(_ notification: Notification) {
    updateShelfWindowFrame()
  }

  private func updateShelfWindowFrame() {
    guard let parentWindow = window, let shelfWindow else { return }
    guard !showFolders.isEmpty else {
      updateShelfWindowVisibility()
      return
    }

    let screen = parentWindow.screen ?? NSScreen.main
    let width = min(ShowFolderShelfView.preferredWidth, screen?.visibleFrame.width ?? ShowFolderShelfView.preferredWidth)
    let parentFrame = parentWindow.frame
    let frame = NSRect(x: parentFrame.midX - width / 2,
                       y: parentFrame.maxY - ShowFolderShelfView.windowOverlap,
                       width: width,
                       height: ShowFolderShelfView.height)
    if shelfWindow.frame != frame { shelfWindow.setFrame(frame, display: false) }
    showFolderShelf.needsLayout = true
    showFolderShelf.layoutSubtreeIfNeeded()
    updateShelfWindowVisibility()
  }

  private func updateShelfWindowVisibility() {
    guard let shelfWindow else { return }
    let shouldShow = isShowingWelcome && window?.isVisible == true && !showFolders.isEmpty
    shelfWindow.alphaValue = shouldShow ? 1 : 0
    shelfWindow.ignoresMouseEvents = !shouldShow
    if shouldShow {
      if shelfWindow.parent !== window { window?.addChildWindow(shelfWindow, ordered: .above) }
      if !shelfWindow.isVisible { shelfWindow.orderFront(nil) }
    } else {
      // A child can be reordered by AppKit after orderOut during a Space transition.
      // Detach it as well, and prevent late artwork/layout replies from reattaching it.
      shelfWindow.parent?.removeChildWindow(shelfWindow)
      shelfWindow.orderOut(nil)
    }
  }

  private func stopAvailabilityRefresh() {
    coordinator.invalidate()
    cancelArtworkRequests()
  }

  private func refreshRecentDocumentAvailability() {
    guard !isCheckingAvailability, !recentDocuments.isEmpty else { return }
    isCheckingAvailability = true
    let generation = coordinator.currentGeneration
    let urls = recentDocuments.map(\.url)
    let identities = urls.map(documentIdentity)

    availabilityQueue.async { [weak self] in
      let availabilityByIdentity = Dictionary(
        zip(identities, urls.map(Self.isDocumentAvailable)),
        uniquingKeysWith: { _, latest in latest })
      DispatchQueue.main.async {
        guard let self else { return }
        self.isCheckingAvailability = false
        guard self.isWindowLoaded, self.window?.isVisible == true else { return }
        guard self.coordinator.isCurrent(generation) else {
          self.refreshRecentDocumentAvailability()
          return
        }

        var changedRows = IndexSet()
        for index in self.recentDocuments.indices {
          let identity = self.documentIdentity(self.recentDocuments[index].url)
          guard let isAvailable = availabilityByIdentity[identity],
                self.recentDocuments[index].isAvailable != isAvailable else { continue }
          self.recentDocuments[index].isAvailable = isAvailable
          changedRows.insert(index)
        }
        guard !changedRows.isEmpty else { return }
        self.publishRecentItems()
        self.updateEmptyState()
      }
    }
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
        let entries = Dictionary(history.map { ($0.url, $0.detachedCopy()) }, uniquingKeysWith: { first, _ in first })
        DispatchQueue.main.async { [weak self] in
          guard let self, self.coordinator.isCurrent(generation) else { return }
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

        var cards = ShowFolder.make(from: historyItems,
                                    folderPaths: folderPaths,
                                    dismissedAtByFolder: dismissals,
                                    volumeRootPaths: excludedContainerPaths)
        if let latestFile = ShowFolder.makeLatestFile(from: historyItems,
                                                      excludingFolderPaths: folderPaths,
                                                      dismissedAtByFolder: dismissals) {
          cards.append(latestFile)
        }
        cards.sort { lhs, rhs in
          if lhs.lastPlayedAt != rhs.lastPlayedAt { return lhs.lastPlayedAt > rhs.lastPlayedAt }
          return lhs.primaryTitle.localizedStandardCompare(rhs.primaryTitle) == .orderedAscending
        }
        cards = Array(cards.prefix(Self.maximumShowFolderCount))

        DispatchQueue.main.async { [weak self] in
          guard let self, self.coordinator.isCurrent(generation) else { return }
          self.episodeHistory = entries
          self.publishShelf(cards, generation: generation, validated: true)
        }
      }
    }
  }

  private func publishShelf(_ cards: [ShowFolder], generation: Int, validated: Bool) {
    let needsArtwork = cards != showFolders || showFolderGeneration != generation
    if cards != showFolders { displayShowFolders(cards) }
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
    if validated { reloadRecents() }
    guard needsArtwork else { return }

    // Publish the stable shelf before doing any thumbnail I/O or image
    // processing. The serial utility queue then fills these existing
    // cards; it never changes their count or geometry.
    let cachedArtwork = self.showFolderArtworkCache
    self.artworkQueue.async { [weak self] in
      self?.loadShowFolderArtwork(for: cards, generation: generation, cachedArtwork: cachedArtwork)
    }
  }

  private func loadShowFolderArtwork(for cards: [ShowFolder], generation: Int,
                                     cachedArtwork: [URL: CachedShowArtwork]) {
    for show in cards {
      if let position = cachedArtwork[show.resumeURL]?.position, abs(position - show.position) <= 1 {
        continue
      }
      let cacheKey = WelcomeArtworkRequest.cacheName(for: show)
      ThumbnailCache.importLegacyPreview(forName: cacheKey, forVideo: show.resumeURL)
      ThumbnailCache.importLegacyPreview(forName: show.thumbnailCacheName, forVideo: show.resumeURL)

      let savedFrame = ThumbnailCache.fileIsCached(forName: cacheKey, forVideo: show.resumeURL, allowUnavailableVideo: true)
        ? ThumbnailCache.readOneFrame(forName: cacheKey, nearest: show.position) : nil
      let savedArtwork = savedFrame.flatMap { ShowFolderCardArtwork.make(from: $0.image) }
        .flatMap { $0.isSuitableCachedArtwork ? $0 : nil }
      let fallback = savedArtwork == nil && cachedArtwork[show.resumeURL] == nil &&
        ThumbnailCache.fileIsCached(forName: show.thumbnailCacheName, forVideo: show.resumeURL, allowUnavailableVideo: true)
        ? ThumbnailCache.readOne(forName: show.thumbnailCacheName, nearest: show.position) : nil
      let fallbackArtwork = fallback.flatMap(ShowFolderCardArtwork.make)
        .flatMap { $0.isSuitableCachedArtwork ? $0 : nil }
      let artwork = savedArtwork ?? fallbackArtwork
      let savedPosition = savedArtwork == nil ? nil : savedFrame?.position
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
        if current === captured, diskIsCloser, let artwork {
          self.showFolderArtworkCache[show.resumeURL] = (savedPosition, artwork)
          self.showFolderShelf.setThumbnail(artwork, for: show)
        }
        let position = self.showFolderArtworkCache[show.resumeURL]?.position
        if position.map({ abs($0 - show.position) <= 1 }) != true {
          self.requestArtwork(for: show)
        }
      }
    }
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
      defer { self.artworkRequests.removeValue(forKey: show.identityPath) }
      guard self.showFolders.contains(where: {
              $0.identityPath == show.identityPath && $0.resumeURL == show.resumeURL && $0.position == show.position
            }),
            let artwork else { return }
      self.showFolderArtworkCache[show.resumeURL] = (show.position, artwork)
      self.showFolderShelf.setThumbnail(artwork, for: show)
      if let thumbnail {
        self.artworkQueue.async {
          ThumbnailCache.write([thumbnail], forName: WelcomeArtworkRequest.cacheName(for: show), forVideo: show.resumeURL)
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
    let entry = episodeHistory[url] ?? recentDocuments.first { $0.url == url }?.history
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
        if self.pendingMediaPreparationToken == token { self.pendingMediaPreparationToken = nil }
        player.openPreparedMedia(media)
      }
    }
    mediaOpenQueue.addOperation(operation)
  }

  private func dismissRecent(_ id: String) {
    guard recentDocuments.contains(where: { documentIdentity($0.url) == id }) else { return }
    WelcomeRecentDismissals.hide(id)
    recentDocuments.removeAll { documentIdentity($0.url) == id }
    WelcomeRecentSnapshotStore.save(recentDocuments.map(\.url))
    publishRecentItems()
    updateRecentLayout()
    updateEmptyState()
    reloadData()
  }

  private func selectRecentDocument(at index: Int) {
    guard recentDocuments.indices.contains(index), recentDocuments[index].isAvailable else { return }
    isRecentListKeyboardActive = true
    showFolderShelf.setKeyboardSelectedCard(identityPath: nil)
    let id = documentIdentity(recentDocuments[index].url)
    recentListModel.selection = id
    recentListModel.revealID = id
  }

  @objc private func dismissShowFolderCard(_ sender: NSMenuItem) {
    guard let identifier = sender.representedObject as? String,
          let show = showFolders.first(where: { $0.identityPath == identifier }) else { return }
    ShowFolderDismissalStore.dismiss(show)
    showFolders.removeAll { $0.identityPath == identifier }
    ShowFolderSnapshotStore.save(showFolders)
    showFolderShelf.dismissCard(for: show) { [weak self] in
      guard let self else { return }
      self.showFolderShelf.isHidden = self.showFolders.isEmpty
      self.showFolderShelf.reload(shows: self.showFolders, target: self,
                                 openAction: #selector(self.openShowFolderCard(_:)),
                                 dismissAction: #selector(self.dismissShowFolderCard(_:)))
      self.reloadData()
    }
  }

  private func setMaterial(_ theme: Preference.Theme?) {
    guard let window, let theme else { return }
    window.appearance = NSAppearance(yinaTheme: theme)
    shelfWindow?.appearance = window.appearance
  }



  private func openRecentItemFromTable(_ rowIndex: Int) {
    if let document = recentDocuments[at: rowIndex], document.isAvailable {
      openMedia(document.url)
    }
  }

  private func reloadData(restoringSnapshot: Bool = false) {
    coordinator.invalidate()
    let cachedCards = restoringSnapshot ? restoreWelcomeSnapshot() :
      (showFolders.isEmpty ? ShowFolderSnapshotStore.loadCards() : showFolders)
    reloadShowFolders(cachedCards: cachedCards)
  }

  private func restoreWelcomeSnapshot() -> [ShowFolder] {
    let cardsForExclusion = ShowFolderSnapshotStore.loadCards()
    let collapsedFolderPaths = Set(cardsForExclusion.compactMap {
      $0.kind == .folder ? $0.folderURL.path : nil
    })
    let collapsedDocumentIdentities = Set(cardsForExclusion.compactMap {
      $0.kind == .file ? documentIdentity($0.resumeURL) : nil
    })
    let cachedURLs = recentDocuments.isEmpty ? WelcomeRecentSnapshotStore.load().filter { url in
      if url.isFileURL,
         collapsedFolderPaths.contains(url.deletingLastPathComponent().path) {
        return false
      }
      return !collapsedDocumentIdentities.contains(documentIdentity(url)) && WelcomeRecentDismissals.dates[documentIdentity(url)] == nil
    } : []
    guard !cachedURLs.isEmpty else { return cardsForExclusion }
    recentDocuments = cachedURLs.prefix(Self.maximumRecentDocumentCount).map {
      RecentDocument(url: $0, isAvailable: true)
    }
    publishRecentItems()
    updateRecentLayout()
    updateEmptyState()
    return cardsForExclusion
  }

  private func displayShowFolders(_ cards: [ShowFolder]) {
    let previousCardIdentities = showFolders.map(\.identityPath)
    let cardIdentities = cards.map(\.identityPath)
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
    for show in cards {
      if let cached = showFolderArtworkCache[show.resumeURL] {
        showFolderShelf.setThumbnail(cached.artwork, for: show)
      }
    }
    if previousCardIdentities != cardIdentities {
      showFolderShelf.resetHorizontalScrollPosition()
    }
    showFolderShelf.setKeyboardSelectedCard(
      identityPath: isRecentListKeyboardActive ? nil : cards.first?.identityPath)
    let hasShows = !cards.isEmpty
    let shelfVisibilityChanged = showFolderShelf.isHidden == hasShows
    showFolderShelf.isHidden = !hasShows
    if shelfVisibilityChanged { showFolderShelf.layoutSubtreeIfNeeded() }
    if shelfVisibilityChanged { updateRecentLayout() }
    updateEmptyState()
    if previousCardIdentities.isEmpty, !cardIdentities.isEmpty, window?.isVisible == true {
      centerWelcomeComposition()
    }
  }

  private func reloadRecents() {
    let generation = coordinator.currentGeneration
    let collapsedFolderPaths = Set(showFolders.compactMap {
      $0.kind == .folder ? $0.folderURL.path : nil
    })
    let collapsedDocumentIdentities = Set(showFolders.compactMap {
      $0.kind == .file ? documentIdentity($0.resumeURL) : nil
    })
    let appKitRecents = AppEnvironment.isCleanStart || Preference.bool(for: .recordRecentFiles)
      ? [] : NSDocumentController.shared.recentDocumentURLs
    recentDocumentsQueue.async { [weak self] in
      guard let self else { return }
      let documents = self.makeRecentDocumentsList(
        excludingFolderPaths: collapsedFolderPaths,
        excludingDocumentIdentities: collapsedDocumentIdentities,
        appKitRecents: appKitRecents)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.coordinator.isCurrent(generation) else { return }
        let previousDocuments = self.recentDocuments
        let documentListChanged = previousDocuments.count != documents.count ||
          zip(previousDocuments, documents).contains { old, new in
            self.documentIdentity(old.url) != self.documentIdentity(new.url) ||
              old.isAvailable != new.isAvailable
          }
        guard documentListChanged else { return }
        self.recentDocuments = documents
        WelcomeRecentSnapshotStore.save(documents.map(\.url))
        self.publishRecentItems()
        self.updateRecentLayout()
        self.updateEmptyState()

        if Logger.isEmitting(.verbose) {
          for (index, url) in appKitRecents.enumerated() {
            Logger.log("InitialWindow.reloadData(): RecentDocuments_Unfiltered[\(index)]: \(url.path)", level: .verbose)
          }
          for (index, document) in documents.enumerated() {
            Logger.log("InitialWindow.reloadData(): Loaded RecentDocuments[\(index)]: \(document.url.path), available: \(document.isAvailable)", level: .verbose)
          }
        }
      }
    }
  }

  private var recentTopInset: CGFloat {
    showFolders.isEmpty ? 0 : ShowFolderShelfView.cardOverlap
  }

  private var recentMinimumHeight: CGFloat {
    recentTopInset + CGFloat((32 + 2) * Self.minimumVisibleRecentRows) + Self.recentListBottomInset
  }

  private var recentStartingHeight: CGFloat {
    min(Self.maximumRecentWindowHeight,
        max(recentMinimumHeight, recentTopInset + CGFloat((32 + 2) * recentDocuments.count) +
            CGFloat(56 * watchingRooms.count + (watchingRooms.isEmpty && joinStatus == nil ? 0 : 28) +
                    (joinStatus == nil ? 0 : 52)) + Self.recentListBottomInset))
  }

  private func updateRecentLayout(resetScrollPosition: Bool = false, preserveTop: Bool = true) {
    recentLayoutRevision &+= 1
    recentResizePending = false
    if resetScrollPosition {
      recentScrollOffset = 0
      recentNativeOffset = nil
      recentListModel.resetID += 1
    }
    if recentListModel.topInset != recentTopInset { recentListModel.topInset = recentTopInset }
    cardEdgeAccessory.view.setFrameSize(NSSize(width: cardEdgeAccessory.view.frame.width,
                                               height: recentTopInset))
    cardEdgeAccessory.isHidden = showFolders.isEmpty
    window?.contentMinSize = NSSize(width: Self.recentListWidth, height: recentMinimumHeight)
    window?.contentMaxSize = NSSize(width: Self.recentListWidth, height: Self.maximumRecentWindowHeight)
    resizeRecentWindow(preserveTop: preserveTop)
  }

  private func recentListDidScroll(_ geometry: WelcomeRecentScrollGeometry) {
    guard geometry.isValid else { return }
    guard !isResizingRecentWindow else { return }
    recentScrollOffset = max(0, geometry.offset)
    recentNativeOffset = geometry.rawOffset
    recentContentHeight = geometry.contentHeight
    guard window?.isVisible == true, !recentResizePending else { return }
    recentResizePending = true
    let revision = recentLayoutRevision
    DispatchQueue.main.async { [weak self] in
      guard let self, revision == self.recentLayoutRevision else { return }
      self.recentResizePending = false
      guard self.window?.isVisible == true else { return }
      self.resizeRecentWindow(preserveTop: true)
    }
  }

  private func resizeRecentWindow(preserveTop: Bool) {
    guard let window else { return }
    // Shrink only when the full remaining document fits below the current scroll position.
    let height = recentContentHeight.map {
      WelcomeRecentScrollGeometry(offset: recentScrollOffset, contentHeight: $0)
        .windowHeight(minimum: recentMinimumHeight, maximum: Self.maximumRecentWindowHeight)
    } ?? recentStartingHeight
    guard height.isFinite, abs((window.contentView?.frame.height ?? 0) - height) > 0.5 else { return }
    let previousFrame = window.frame
    let contentRect = NSRect(origin: .zero, size: NSSize(width: Self.recentListWidth, height: height))
    var frame = window.frameRect(forContentRect: contentRect)
    frame.origin.x = previousFrame.minX
    frame.origin.y = preserveTop && window.isVisible
      ? previousFrame.maxY - frame.height : previousFrame.minY
    mainViewHeightConstraint?.constant = height
    // Resize and preserve the top in one AppKit transaction. Forcing layout between
    // a content resize and a separate move re-enters SwiftUI's scroll geometry updates.
    isResizingRecentWindow = true
    defer { isResizingRecentWindow = false }
    WelcomeRecentScrollAnchor.preserve(in: recentListHost, offsetY: recentNativeOffset) {
      window.setFrame(frame, display: true, animate: false)
    }
    updateShelfWindowFrame()
  }

  private func cancelArtworkRequests() {
    artworkRequests.values.forEach { $0.cancel() }
    artworkRequests.removeAll()
  }
}

extension InitialWindowController {
  private var selectedRecentRow: Int {
    guard let id = recentListModel.selection else { return -1 }
    return recentDocuments.firstIndex { documentIdentity($0.url) == id } ?? -1
  }

  private func publishRecentItems() {
    recentListModel.items = recentDocuments.map { document in
      WelcomeRecentItem(id: documentIdentity(document.url),
                        title: Preference.bool(for: .showExtensions) ? document.url.lastPathComponent : document.url.deletingPathExtension().lastPathComponent,
                        icon: documentIcon(for: document), available: document.isAvailable)
    }
    if let id = recentListModel.selection,
       !watchingRooms.contains(where: { Self.watchingIdentity($0) == id }),
       !recentListModel.items.contains(where: { $0.id == id && $0.available }) {
      recentListModel.selection = nil
    }
  }

  private func publishWatchingRooms() {
    guard AppEnvironment.sharedShowEnabled else { return }
    // The LAN browser expires rooms; the welcome surface never persists presence.
    watchingRooms = SharedShowLAN.shared.rooms
    guard recentListModel.updateRooms(watchingRooms) else { return }
    if let selection = recentListModel.selection, selection.hasPrefix("shared-room:"),
       !watchingRooms.contains(where: { Self.watchingIdentity($0) == selection }) {
      recentListModel.selection = nil
    }
    updateRecentLayout()
    updateEmptyState()
  }

  private func publishJoinStatus() {
    guard recentListModel.joinStatus != joinStatus else { return }
    recentListModel.joinStatus = joinStatus
    updateRecentLayout()
    updateEmptyState()
  }

  private func documentIcon(for document: RecentDocument) -> NSImage {
    let ext = document.url.pathExtension.lowercased()
    if let icon = documentIconCache[ext] { return icon }
    // Use a visible system document symbol until Launch Services resolves the
    // extension's associated file icon in the background.
    let placeholder = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
      ?? NSWorkspace.shared.icon(for: .data)
    guard !ext.isEmpty, pendingIconExtensions.insert(ext).inserted else { return placeholder }
    iconQueue.async { [weak self] in
      let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.pendingIconExtensions.remove(ext)
        self.documentIconCache[ext] = icon
        let rows = IndexSet(self.recentDocuments.indices.filter {
          self.recentDocuments[$0].url.pathExtension.lowercased() == ext
        })
        if !rows.isEmpty {
          self.publishRecentItems()
        }
      }
    }
    return placeholder
  }

  override func keyDown(with event: NSEvent) {
    let keyChar = KeyCodeHelper.keyMap[event.keyCode]?.0
    switch keyChar {
      case "ENTER", "KP_ENTER":  // RETURN or (keypad ENTER)
        if isRecentListKeyboardActive {
          if let selection = recentListModel.selection, selection.hasPrefix("shared-room:") {
            recentListModel.open?(selection)
          } else if recentDocuments.indices.contains(selectedRecentRow) {
            openRecentItemFromTable(selectedRecentRow)
          }
        } else if let show = showFolders.first {
          resumeShowFolder(identity: show.identityPath)
        } else if let room = watchingRooms.first {
          recentListModel.open?(Self.watchingIdentity(room))
        } else if let firstAvailable = recentDocuments.firstIndex(where: \.isAvailable) {
          openMedia(recentDocuments[firstAvailable].url)
        }
      case "DOWN":  // DOWN arrow
        if !isRecentListKeyboardActive {
          if let room = watchingRooms.first {
            recentListModel.selection = Self.watchingIdentity(room)
            return
          }
          guard let firstAvailable = recentDocuments.firstIndex(where: \.isAvailable) else {
            super.keyDown(with: event)
            return
          }
          selectRecentDocument(at: firstAvailable)
        } else {
          if let selection = recentListModel.selection, selection.hasPrefix("shared-room:") {
            if let index = watchingRooms.firstIndex(where: { Self.watchingIdentity($0) == selection }),
               watchingRooms.indices.contains(index + 1) {
              recentListModel.selection = Self.watchingIdentity(watchingRooms[index + 1])
            } else if let firstAvailable = recentDocuments.firstIndex(where: \.isAvailable) {
              selectRecentDocument(at: firstAvailable)
            }
            return
          }
          let selectedRow = selectedRecentRow
          let nextAvailable = recentDocuments.indices.first { index in
            index > selectedRow && recentDocuments[index].isAvailable
          }
          if let nextAvailable {
            selectRecentDocument(at: nextAvailable)
          }
        }
      case "UP":  // UP arrow
        if isRecentListKeyboardActive {
          if let selection = recentListModel.selection, selection.hasPrefix("shared-room:") {
            if let index = watchingRooms.firstIndex(where: { Self.watchingIdentity($0) == selection }), index > 0 {
              recentListModel.selection = Self.watchingIdentity(watchingRooms[index - 1])
            } else {
              recentListModel.selection = nil
            }
            return
          }
          let selectedRow = selectedRecentRow
          let previousAvailable = recentDocuments.indices.reversed().first { index in
            index < selectedRow && recentDocuments[index].isAvailable
          }
          if let previousAvailable {
            selectRecentDocument(at: previousAvailable)
          } else if let room = watchingRooms.last {
            recentListModel.selection = Self.watchingIdentity(room)
          } else {
            recentListModel.selection = nil
            isRecentListKeyboardActive = false
            showFolderShelf.setKeyboardSelectedCard(identityPath: showFolders.first?.identityPath)
          }
        } else {
          super.keyDown(with: event)
        }
      default:
        super.keyDown(with: event)
    }
  }

}

private enum WelcomeRecentDismissals {
  // Keep the existing persistence key so already-dismissed items stay dismissed.
  private static let key = "YINADismissedWelcomeRecentDocuments"
  static var dates: [String: Date] {
    (AppEnvironment.defaults.dictionary(forKey: key) ?? [:]).compactMapValues { $0 as? Date }
  }
  static func hide(_ id: String) {
    var saved = dates
    saved[id] = Date()
    AppEnvironment.defaults.set(saved, forKey: key)
  }
}

@MainActor
private enum WelcomeRecentScrollAnchor {
  /// Carry the reported visible offset (including native rubberband displacement)
  /// across a window resize. AppKit constrains it against the new viewport.
  static func preserve(in root: NSView?, offsetY: CGFloat?, during resize: () -> Void) {
    let scrollView = root.flatMap { findScrollView(in: $0) }
    var origin = scrollView?.contentView.bounds.origin
    if let offsetY { origin?.y = offsetY }
    resize()
    guard let scrollView, let origin else { return }
    root?.layoutSubtreeIfNeeded()
    scrollView.tile()
    let clip = scrollView.contentView
    let bounds = NSRect(origin: origin, size: clip.bounds.size)
    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
    scrollView.reflectScrolledClipView(clip)
  }

  private static func findScrollView(in view: NSView) -> NSScrollView? {
    if let scrollView = view as? NSScrollView { return scrollView }
    for child in view.subviews {
      if let scrollView = findScrollView(in: child) { return scrollView }
    }
    return nil
  }
}

private struct WelcomeRecentScrollGeometry: Equatable {
  let offset: CGFloat
  let contentHeight: CGFloat
  var rawOffset: CGFloat? = nil

  var isValid: Bool { offset.isFinite && contentHeight.isFinite && contentHeight > 0 }

  func windowHeight(minimum: CGFloat, maximum: CGFloat) -> CGFloat {
    min(maximum, max(minimum, contentHeight - max(0, offset)))
  }
}

private struct WelcomeRecentItem: Identifiable {
  let id: String
  let title: String
  let icon: NSImage
  let available: Bool
}

@MainActor
private final class WelcomeRecentsModel: ObservableObject {
  @Published var items: [WelcomeRecentItem] = []
  @Published var watchingRooms: [SharedShowLAN.Room] = []
  func updateRooms(_ rooms: [SharedShowLAN.Room]) -> Bool {
    guard !watchingRooms.elementsEqual(rooms, by: {
      $0.id == $1.id && $0.title == $1.title && $0.hostName == $1.hostName && $0.paused == $1.paused
    }) else { return false }
    watchingRooms = rooms
    return true
  }

  @Published var joinStatus: String?
  @Published var selection: String? { didSet { selectionChanged?(selection) } }
  @Published var revealID: String?
  @Published var topInset: CGFloat = 0
  @Published var resetID = 0
  var open: ((String) -> Void)?
  var dismiss: ((String) -> Void)?
  var scrolled: ((WelcomeRecentScrollGeometry) -> Void)?
  var selectionChanged: ((String?) -> Void)?
}

private struct WelcomeRecentsView: View {
  @ObservedObject var model: WelcomeRecentsModel

  var body: some View {
    ScrollViewReader { scroll in
      List(selection: $model.selection) {
        if model.topInset > 0 {
          Color.clear
            .frame(height: model.topInset)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .selectionDisabled()
            .accessibilityHidden(true)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
        if !model.watchingRooms.isEmpty || model.joinStatus != nil {
          Section {
            ForEach(model.watchingRooms, id: \.id) { room in
              Button {
                let id = "shared-room:\(room.id.uuidString)"
                model.selection = id
                model.open?(id)
              } label: {
                HStack(spacing: 10) {
                  Image(systemName: "play.rectangle.on.rectangle")
                    .font(.system(size: 19))
                    .frame(width: 24)
                    .accessibilityHidden(true)
                  VStack(alignment: .leading, spacing: 2) {
                    Text(room.title).font(.system(size: NSFont.systemFontSize, weight: .medium)).lineLimit(1)
                    Text("\(room.paused ? "Paused" : "Playing") on \(room.hostName)")
                      .font(.system(size: NSFont.smallSystemFontSize))
                      .foregroundStyle(.secondary)
                      .lineLimit(1)
                  }
                  Spacer(minLength: 0)
                  Image(systemName: "arrow.up.right").font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }
                .frame(height: 52)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .tag("shared-room:\(room.id.uuidString)")
              .id("shared-room:\(room.id.uuidString)")
              .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
              .listRowBackground(Color.clear)
              .listRowSeparator(.hidden)
              .accessibilityLabel("Join \(room.title), \(room.paused ? "paused" : "playing") on \(room.hostName)")
            }
            if let status = model.joinStatus {
              Label(status, systemImage: "info.circle")
                .font(.system(size: NSFont.smallSystemFontSize))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            }
          } header: {
            Text("Already watching")
          }
        }
        ForEach(model.items) { item in
          Button {
            guard item.available else { return }
            model.selection = item.id
            model.open?(item.id)
          } label: {
            HStack(spacing: 8) {
              Image(nsImage: item.icon).resizable().scaledToFit().frame(width: 16, height: 16)
              Text(item.title).font(.system(size: NSFont.systemFontSize)).lineLimit(1)
              Spacer(minLength: 0)
            }
            .frame(height: 32)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .opacity(item.available ? 1 : 0.45)
          .selectionDisabled(!item.available)
          .tag(item.id)
          .id(item.id)
          .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)
          .contextMenu { Button("Dismiss") { model.dismiss?(item.id) } }
        }
      }
      .listStyle(.inset)
      .scrollContentBackground(.hidden)
      .scrollIndicators(.hidden)
      .contentMargins(.top, 0, for: .scrollContent)
      .contentMargins(.bottom, 16, for: .scrollContent)
      .scrollEdgeEffectStyle(.soft, for: .top)
      .scrollEdgeEffectHidden(true, for: .bottom)
      .onScrollGeometryChange(for: WelcomeRecentScrollGeometry.self) { geometry in
        WelcomeRecentScrollGeometry(
          offset: geometry.contentOffset.y + geometry.contentInsets.top,
          contentHeight: geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom,
          rawOffset: geometry.contentOffset.y)
      } action: { _, geometry in
        model.scrolled?(geometry)
      }
      .onChange(of: model.revealID) { _, id in
        if let id { scroll.scrollTo(id) }
      }
      .onKeyPress(.return) {
        guard let id = model.selection,
              model.items.contains(where: { $0.id == id && $0.available }) ||
                model.watchingRooms.contains(where: { "shared-room:\($0.id.uuidString)" == id }) else { return .ignored }
        model.open?(id)
        return .handled
      }
      .id(model.resetID)
    }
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
  let id: UUID
  private let show: ShowFolder
  private let completion: (ShowFolderCardArtwork?, FFThumbnail?) -> Void
  private let controller = FFmpegController()
  private let lifecycleQueue = DispatchQueue(label: "YINAWelcomeArtworkLifecycle", qos: .utility)

  init(id: UUID, show: ShowFolder, completion: @escaping (ShowFolderCardArtwork?, FFThumbnail?) -> Void) {
    self.id = id
    self.show = show
    self.completion = completion
    super.init()
    controller.delegate = self
    controller.thumbnailCount = 1
  }

  static func cacheName(for show: ShowFolder) -> String {
    "welcome-artwork-960-\(show.thumbnailCacheName)"
  }

  func matches(_ show: ShowFolder) -> Bool {
    self.show.resumeURL == show.resumeURL && self.show.position == show.position
  }

  func start() {
    lifecycleQueue.async { [self] in
      controller.generateThumbnail(forFile: show.resumeURL.path, atTime: show.position, thumbWidth: 960)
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
    let artwork = thumbnail?.image.flatMap { ShowFolderCardArtwork.make(from: $0) }
    DispatchQueue.main.async { [completion] in
      completion(artwork, thumbnail)
    }
  }
}


class InitialWindowContentView: NSView {

  override var cornerConfiguration: NSViewCornerConfiguration? {
    .uniformCorners(radius: .containerConcentric(28))
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    PlayerCore.acceptFromPasteboard(sender)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let welcome = window?.windowController as? InitialWindowController else { return false }
    return welcome.playerForOpen().openFromPasteboard(sender, useGlobalOpenRouting: true)
  }

}
