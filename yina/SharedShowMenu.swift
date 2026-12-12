import Cocoa

/// Builds Shared Show commands from cached session state.
@MainActor
enum SharedShowMenuContent {
  static func enableSharing(for player: PlayerCore, in window: NSWindow?) {
    player.sharedShow?.enableSharing { [weak window] failure in
      guard let failure else { return }
      // The menu action has returned by the time the background enable finishes.
      // Present the error without blocking the main actor or hiding it in a menu.
      let alert = NSAlert()
      alert.messageText = NSLocalizedString("Couldn’t Enable Sharing", comment: "Shared Show enable failure title")
      alert.informativeText = failure
      alert.alertStyle = .critical
      alert.addButton(withTitle: NSLocalizedString("general.ok", comment: "OK"))
      Task { @MainActor in
        guard let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        await DialogAlert(alert).show(in: window)
      }
    }
  }

  static func populate(_ menu: NSMenu, session: SharedShowSession, target: AnyObject, canEnable: Bool) {
    menu.autoenablesItems = false
    if let watchStatus = session.watchStatus {
      let item = NSMenuItem(title: watchStatus, action: nil, keyEquivalent: "")
      item.isEnabled = false
      menu.addItem(item)
    }
    if let status = session.status {
      let item = NSMenuItem(title: status, action: nil, keyEquivalent: "")
      item.isEnabled = false
      menu.addItem(item)
    }
    let watchingTogether = session.isHosting || session.lanFollowingRoomID != nil
    // Leave remains available while the share or current episode is unavailable.
    if watchingTogether {
      let leave = NSMenuItem(title: "Leave Watch Together", action: NSSelectorFromString("leaveWatchTogether:"), keyEquivalent: "")
      leave.target = target
      menu.addItem(leave)
    }
    if session.showID == nil {
      if !watchingTogether {
        let enable = NSMenuItem(title: "Enable for This Show", action: NSSelectorFromString("enableSharedShow:"), keyEquivalent: "")
        enable.target = target
        enable.isEnabled = canEnable
        menu.addItem(enable)
      }
    } else {
      if !watchingTogether {
        let host = NSMenuItem(title: "Host Watch Together", action: NSSelectorFromString("hostWatchTogether:"), keyEquivalent: "")
        host.target = target
        host.isEnabled = canEnable
        menu.addItem(host)
      }
    }
    for room in SharedShowLAN.shared.rooms.prefix(12) where room.id != session.hostingRoomID {
      let follow = NSMenuItem(title: "Watch with \(room.hostName) · \(room.title)",
                              action: NSSelectorFromString("joinSharedRoom:"), keyEquivalent: "")
      follow.target = target
      follow.representedObject = room
      follow.state = session.lanFollowingRoomID == room.id ? .on : .off
      menu.addItem(follow)
    }
    if SharedShowLAN.shared.incompatibleHostCount > 0 {
      let item = NSMenuItem(title: "Nearby host needs YINA 6", action: nil, keyEquivalent: "")
      item.isEnabled = false
      menu.addItem(item)
    }
    if !session.hostQueueItems.isEmpty {
      let queueItem = NSMenuItem(title: "Shared Queue · \(session.hostQueueItems.count) episodes", action: nil, keyEquivalent: "")
      let queue = NSMenu()
      queue.autoenablesItems = false
      for path in session.hostQueueItems {
        let item = NSMenuItem(title: path, action: nil, keyEquivalent: "")
        item.state = path == session.hostQueueCurrent ? .on : .off
        item.isEnabled = false
        queue.addItem(item)
      }
      queueItem.submenu = queue
      menu.addItem(queueItem)
    }
    for record in session.positions.filter({ $0.relativePath == session.relativePath }).prefix(12) {
      let viewer = record.participantID == SharedShowSession.participantID ? "This profile" : "Viewer \(record.participantID.uuidString.prefix(6))"
      let position = VideoTime(record.position).stringRepresentation
      let date = DateFormatter.localizedString(from: record.updatedAt, dateStyle: .short, timeStyle: .short)
      let item = NSMenuItem(title: "Resume at \(position) · \(viewer) · \(date)", action: NSSelectorFromString("resumeSharedPosition:"), keyEquivalent: "")
      item.target = target
      item.representedObject = record
      menu.addItem(item)
    }
    addDownloadRequestActions(to: menu, session: session, target: target)
    if menu.items.isEmpty { menu.addItem(withTitle: "No saved positions yet", action: nil, keyEquivalent: "") }
  }

  static func addDownloadRequestActions(to menu: NSMenu, session: SharedShowSession, target: AnyObject) {
    guard let status = session.requestStatus else { return }
    menu.addItem(.separator())
    if let name = session.requestFileName {
      let file = NSMenuItem(title: "Request: \(name)", action: nil, keyEquivalent: "")
      file.isEnabled = false
      menu.addItem(file)
    }
    let info = NSMenuItem(title: status, action: nil, keyEquivalent: "")
    info.isEnabled = false
    menu.addItem(info)
    if session.canRetryRequest {
      let retry = NSMenuItem(title: "Retry Download Request", action: NSSelectorFromString("retryDownloadRequest:"), keyEquivalent: "")
      retry.target = target
      menu.addItem(retry)
    }
    if session.canWithdrawRequest {
      let withdraw = NSMenuItem(title: "Withdraw Download Request", action: NSSelectorFromString("withdrawDownloadRequest:"), keyEquivalent: "")
      withdraw.target = target
      menu.addItem(withdraw)
    }
  }
}

/// The menu bar is shared by all windows. Pin the player when the submenu opens.
@MainActor
final class SharedShowMenuController: NSObject, NSMenuDelegate {
  private weak var player: PlayerCore?
  private let activePlayer: @MainActor () -> PlayerCore?
  private var inventoryGeneration = 0
  private var inventoryMedia: URL?
  private var inventorySnapshot: ShowEpisodeIndexReader.Snapshot?
  private var inventoryLastRead = Date.distantPast
  private var inventoryReading = false

  init(activePlayer: @escaping @MainActor () -> PlayerCore? = {
    (NSApp.mainWindow?.windowController as? PlayerWindowController)?.player
      ?? PlayerCore.playerCores.first
  }) {
    self.activePlayer = activePlayer
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    player = activePlayer()
    menu.removeAllItems()
    guard let player else {
      let item = NSMenuItem(title: "Open a local episode to share", action: nil, keyEquivalent: "")
      item.isEnabled = false
      menu.addItem(item)
      return
    }
    guard let session = player.sharedShow else { return }
    SharedShowMenuContent.populate(menu, session: session, target: self,
                                   canEnable: player.info.currentURL?.isFileURL == true && player.info.state.loaded)
    guard let media = player.info.currentURL, media.isFileURL, player.info.state.loaded else { return }
    if inventoryMedia != media {
      inventoryGeneration += 1
      inventoryMedia = media
      inventorySnapshot = nil
      inventoryLastRead = .distantPast
      inventoryReading = false
    }
    if let snapshot = inventorySnapshot { addIndexedEpisodes(snapshot, media: media, to: menu) }
    guard !inventoryReading, Date().timeIntervalSince(inventoryLastRead) >= 10 else { return }
    inventoryReading = true
    inventoryLastRead = Date()
    let generation = inventoryGeneration
    Task { @MainActor [weak self, weak player, weak menu] in
      let snapshot = await Task.detached(priority: .utility) { ShowEpisodeIndexReader.read(for: media) }.value
      guard let self, self.inventoryGeneration == generation else { return }
      self.inventoryReading = false
      self.inventorySnapshot = snapshot
      guard let player, let menu, self.player === player, self.activePlayer() === player,
            player.info.currentURL == media else { return }
      if let old = menu.items.first(where: { $0.identifier?.rawValue == "glassEpisodeRequests" }) {
        menu.removeItem(old)
      }
      if let snapshot { self.addIndexedEpisodes(snapshot, media: media, to: menu) }
    }
  }

  func addIndexedEpisodes(_ snapshot: ShowEpisodeIndexReader.Snapshot, media: URL, to menu: NSMenu) {
    let episodes = snapshot.episodes.filter { episode in
      !(!episode.ambiguous && episode.isFresh() && episode.size > 0 && episode.received == episode.size &&
        episode.exists == true && episode.localSize == episode.size)
    }
    guard !episodes.isEmpty else { return }
    let parent = NSMenuItem(title: "Request Download in Glass", action: nil, keyEquivalent: "")
    parent.identifier = NSUserInterfaceItemIdentifier("glassEpisodeRequests")
    let submenu = NSMenu()
    submenu.autoenablesItems = false
    for episode in episodes {
      let item = NSMenuItem(title: episode.path, action: #selector(requestIndexedEpisode(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = (episode, snapshot, media)
      item.isEnabled = snapshot.showID != nil && episode.isFresh() && !episode.ambiguous
      submenu.addItem(item)
    }
    parent.submenu = submenu
    menu.addItem(parent)
  }

  @objc private func requestIndexedEpisode(_ sender: NSMenuItem) {
    guard let (episode, snapshot, media) = sender.representedObject as? (ShowEpisodeIndexReader.Episode, ShowEpisodeIndexReader.Snapshot, URL),
          let player, activePlayer() === player, player.info.state.loaded, player.info.currentURL == media,
          episode.isFresh(), !episode.ambiguous, snapshot.showID != nil else { return }
    player.sharedShow?.request(episode, snapshot: snapshot)
  }

  @objc private func enableSharedShow(_ sender: NSMenuItem) {
    guard let player else { return }
    SharedShowMenuContent.enableSharing(for: player, in: player.currentWindow)
  }
  @objc private func hostWatchTogether(_ sender: NSMenuItem) { player?.sharedShow?.hostWatchTogether() }
  @objc private func leaveWatchTogether(_ sender: NSMenuItem) { player?.sharedShow?.leaveWatchTogether() }
  @objc private func joinSharedRoom(_ sender: NSMenuItem) {
    guard let room = sender.representedObject as? SharedShowLAN.Room,
          let player else { return }
    SharedShowLAN.shared.join(room, player: player)
  }
  @objc private func resumeSharedPosition(_ sender: NSMenuItem) {
    guard let record = sender.representedObject as? SharedShowStore.Progress else { return }
    player?.sharedShow?.resume(record)
  }
  @objc private func retryDownloadRequest(_ sender: NSMenuItem) { player?.sharedShow?.retryRequest() }
  @objc private func withdrawDownloadRequest(_ sender: NSMenuItem) { player?.sharedShow?.withdrawRequest() }
}
