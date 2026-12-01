//
//  SidebarPlaylistPane.swift
//  yina
//

import SwiftUI
import AppKit

fileprivate let PrefixMinLength = 7
fileprivate let FilenameMinLength = 12

fileprivate extension LayoutValue {
  static let toolbarPaddingVertical = LayoutValue(10, 6)
  static let toolbarPaddingHorizontal = LayoutValue(12, 10)
  static let tableRowHeight = LayoutValue(30, 26)
}

private enum PlaylistRowID: Hashable {
  case entry(Int64)
  case fallback(String, Int)
}

private func playlistRowIDs(_ items: [(entryID: Int64?, filename: String)]) -> [PlaylistRowID] {
  var occurrences: [String: Int] = [:]
  return items.map { item in
    if let id = item.entryID { return .entry(id) }
    let occurrence = occurrences[item.filename, default: 0]
    occurrences[item.filename] = occurrence + 1
    return .fallback(item.filename, occurrence)
  }
}

private func playlistTargetIndexes(selected: Set<PlaylistRowID>, clicked: PlaylistRowID,
                                   displayed: [PlaylistRowID], current: [PlaylistRowID]) -> IndexSet? {
  guard displayed == current, let index = displayed.firstIndex(of: clicked) else { return nil }
  guard selected.contains(clicked) else { return IndexSet(integer: index) }
  return IndexSet(displayed.enumerated().compactMap { selected.contains($0.element) ? $0.offset : nil })
}

private struct PlaylistRow: Identifiable {
  let id: PlaylistRowID
  let filename: String
  let playing: Bool
  var title: String
  var prefix: String?
  var artist: String?
  var duration: String = ""
  var progress: Double = 0
}

private func playlistDragProvider(paths: [String], rows: IndexSet) -> NSItemProvider {
    let provider: NSItemProvider
    if let first = paths.first {
      let url = URL(string: first).flatMap { $0.scheme == nil ? nil : $0 } ?? URL(fileURLWithPath: first)
      provider = NSItemProvider(object: url as NSURL)
    } else {
      provider = NSItemProvider()
    }
    if let data = try? NSKeyedArchiver.archivedData(withRootObject: rows, requiringSecureCoding: true) {
      provider.registerDataRepresentation(forTypeIdentifier: NSPasteboard.PasteboardType.iinaPlaylistItem.rawValue, visibility: .all) { completion in
        completion(data, nil)
        return nil
      }
    }
    if let data = try? PropertyListSerialization.data(fromPropertyList: paths, format: .binary, options: 0) {
      provider.registerDataRepresentation(forTypeIdentifier: NSPasteboard.PasteboardType.nsFilenames.rawValue, visibility: .all) { completion in
        completion(data, nil)
        return nil
      }
    }
    return provider
}

private struct PlaylistEpisodeRow: Identifiable {
  let id: Int
  let title: String
  let help: String
}

private final class PlaylistPresentation: ObservableObject {
  @Published var rows: [PlaylistRow] = []
  @Published var episodes: [PlaylistEpisodeRow] = []
  @Published var indexDate = ""
  @Published var totalLength = ""
  @Published var selection: Set<PlaylistRowID> = []
  @Published var rowHeight: CGFloat = LayoutValue.tableRowHeight.get()
  @Published var toolbarHorizontal: CGFloat = LayoutValue.toolbarPaddingHorizontal.get()
  @Published var toolbarVertical: CGFloat = LayoutValue.toolbarPaddingVertical.get()
}

class SidebarPlaylistPane: NSView, SidebarPane {
  let prefObserver = Preference.Observer()
  weak var player: PlayerCore!
  private let model = PlaylistPresentation()
  private var visibleRows: Set<PlaylistRowID> = []
  fileprivate let sharedShowButton = NSPopUpButton(frame: .zero, pullsDown: true)
  private var indexSnapshot: ShowEpisodeIndexReader.Snapshot?
  private var indexEpisodes: [ShowEpisodeIndexReader.Episode] = []
  private var indexExpiry: Timer?
  private var indexGeneration = 0
  private var indexMedia: URL?
  private var lastIndexRead = Date.distantPast
  private let indexReads: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "YINAReadShowInventory"
    queue.qualityOfService = .utility
    queue.maxConcurrentOperationCount = 1
    return queue
  }()
  var horizontalScroll: ((Bool) -> Void)?
  @Atomic private var playlistTotalLengthIsReady = false
  @Atomic private var playlistTotalLength: Double? = nil
  var selectedRows: IndexSet?

  init(player: PlayerCore) {
    self.player = player
    super.init(frame: .zero)
    sharedShowButton.bezelStyle = .rounded
    sharedShowButton.controlSize = .small
    sharedShowButton.setAccessibilityLabel("Shared Show")
    sharedShowButton.menu = NSMenu()
    sharedShowButton.menu?.delegate = self
    sharedShowButton.addItem(withTitle: "Shared Show")

    let host = NSHostingView(rootView: PlaylistContent(model: model, pane: self))
    host.translatesAutoresizingMaskIntoConstraints = false
    addSubview(host)
    host.padding(.all)

    LayoutValue.tableRowHeight.use { [weak self] value in self?.model.rowHeight = value }
    LayoutValue.toolbarPaddingHorizontal.use { [weak self] value in self?.model.toolbarHorizontal = value }
    LayoutValue.toolbarPaddingVertical.use { [weak self] value in self?.model.toolbarVertical = value }
    prefObserver.addAll(.playlistShowMetadata) { [unowned self] _ in updateTable() }
    prefObserver.add(.showExtensions) { [weak self] _ in self?.updateTable() }
    player.observe(.yinaFileLoaded) { [unowned self] _ in updateTable(); readEpisodeIndex() }
    player.observe(.yinaSharedShowChanged) { [weak self] _ in
      guard let self else { return }
      self.updateSharedShowButton()
      self.showEpisodeIndex(self.indexSnapshot)
      guard Date().timeIntervalSince(self.lastIndexRead) >= 10 else { return }
      self.readEpisodeIndex()
    }
    player.observe(.yinaPlayerStopped) { [unowned self] _ in
      indexGeneration &+= 1
      indexReads.cancelAllOperations()
      showEpisodeIndex(nil)
    }
    player.observe(.yinaPlaylistChanged) { [unowned self] _ in
      playlistTotalLengthIsReady = false
      updateTable()
    }
    updateTable()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private func updateTable() {
    updateSharedShowButton()
    guard player.info.state.active else { return }
    let items = player.info.$playlist.withLock { $0 }
    let ids = playlistRowIDs(items.map { ($0.playlistEntryID, $0.filename) })
    model.selection.formIntersection(ids)
    model.rows = items.enumerated().map { index, item in
      let filename = item.filenameForDisplay
      let prefix = player.info.currentVideosInfo.first(where: { $0.path == item.filename })?.prefix
      let validPrefix = prefix.flatMap { value in
        !value.isEmpty && value.count <= filename.count && value.count >= PrefixMinLength && filename.count > FilenameMinLength ? value : nil
      }
      let title = validPrefix.map { String(filename.dropFirst($0.count)) } ?? filename
      return PlaylistRow(id: ids[index], filename: item.filename, playing: item.isPlaying, title: title, prefix: validPrefix)
    }
    for (index, id) in ids.enumerated() where visibleRows.contains(id) {
      loadDetails(id: id, item: items[index])
    }
  }

  fileprivate func rowVisibilityChanged(_ id: PlaylistRowID, visible: Bool) {
    if visible {
      visibleRows.insert(id)
      guard let index = currentIndex(for: id) else { return }
      let item = player.info.$playlist.withLock { playlist in
        playlist.indices.contains(index) ? playlist[index] : nil
      }
      if let item { loadDetails(id: id, item: item) }
    } else {
      visibleRows.remove(id)
    }
  }

  private func loadDetails(id: PlaylistRowID, item: MPVPlaylistItem) {
    player.playlistQueue.async { [weak self] in
      guard let self else { return }
      let metadata = Preference.bool(for: .playlistShowMetadata)
        ? self.player.info.getCachedMetadata(item.filename) : nil
      var cached = self.player.info.getCachedVideoDurationAndProgress(item.filename)
      if cached?.duration == nil && Preference.bool(for: .prefetchPlaylistVideoDuration) {
        self.player.refreshCachedVideoInfo(forVideoPath: item.filename)
        cached = self.player.info.getCachedVideoDurationAndProgress(item.filename)
      }
      let duration = cached?.duration
      let progress = cached?.progress
      DispatchQueue.main.async { [weak self] in
        guard let self, let index = self.model.rows.firstIndex(where: { $0.id == id }),
              self.model.rows[index].filename == item.filename else { return }
        if let artist = metadata?.artist, let title = metadata?.title {
          self.model.rows[index].artist = artist
          self.model.rows[index].title = title
        }
        if let duration, duration > 0 {
          self.model.rows[index].duration = VideoTime(duration).stringRepresentation
          self.model.rows[index].progress = (progress ?? 0) / duration
          self.refreshTotalLength()
        }
      }
    }
  }

  // Refuse stale actions if mpv's snapshot changed before its UI notification.
  private func currentIDs() -> [PlaylistRowID] {
    let items = player.info.$playlist.withLock { $0 }
    return playlistRowIDs(items.map { ($0.playlistEntryID, $0.filename) })
  }

  private func currentIndex(for id: PlaylistRowID) -> Int? {
    let displayed = model.rows.map(\.id)
    guard currentIDs() == displayed else { return nil }
    return displayed.firstIndex(of: id)
  }

  private func targetIndexes(for id: PlaylistRowID) -> IndexSet? {
    playlistTargetIndexes(selected: model.selection, clicked: id,
                          displayed: model.rows.map(\.id), current: currentIDs())
  }

  private func indexes(for ids: Set<PlaylistRowID>) -> IndexSet {
    IndexSet(model.rows.enumerated().compactMap { ids.contains($0.element.id) ? $0.offset : nil })
  }

  private func updateSharedShowButton() {
    sharedShowButton.isEnabled = player.sharedShow.requestStatus != nil || player.sharedShow.isHosting || player.sharedShow.followingWriter != nil ||
      (player.info.currentURL?.isFileURL == true && player.info.state.loaded)
    let title = player.sharedShow.isHosting ? "Hosting Together" :
      player.sharedShow.followingWriter != nil ? "Following Host" : "Shared Show"
    sharedShowButton.item(at: 0)?.title = title
    sharedShowButton.toolTip = player.sharedShow.watchStatus ?? player.sharedShow.status ??
      "Share progress and watch together with people using this show folder."
    sharedShowButton.setAccessibilityHelp(sharedShowButton.toolTip)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      indexGeneration &+= 1
      indexReads.cancelAllOperations()
      indexExpiry?.invalidate()
    } else { readEpisodeIndex() }
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    readEpisodeIndex()
  }

  private func readEpisodeIndex() {
    let mediaURL = player.info.currentURL
    if indexMedia == mediaURL && indexReads.operationCount > 0 { return }
    indexGeneration &+= 1
    indexReads.cancelAllOperations()
    if indexMedia != mediaURL { showEpisodeIndex(nil) }
    indexMedia = mediaURL
    guard window != nil, !isHiddenOrHasHiddenAncestor,
          let media = player.info.currentURL, media.isFileURL else { return }
    lastIndexRead = Date()
    let generation = indexGeneration
    let operation = BlockOperation()
    operation.addExecutionBlock { [weak self, weak operation] in
      guard operation?.isCancelled == false else { return }
      let snapshot = ShowEpisodeIndexReader.read(for: media)
      guard operation?.isCancelled == false else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.indexGeneration == generation,
              self.player.info.currentURL == media, self.window != nil else { return }
        self.showEpisodeIndex(snapshot)
      }
    }
    indexReads.addOperation(operation)
  }

  private func showEpisodeIndex(_ snapshot: ShowEpisodeIndexReader.Snapshot?) {
    indexExpiry?.invalidate()
    indexSnapshot = snapshot
    indexEpisodes = snapshot?.episodes.filter { episode in
      !(!episode.ambiguous && episode.isFresh() && episode.size > 0 && episode.received == episode.size &&
        episode.exists == true && episode.localSize == episode.size)
    } ?? []
    model.episodes = indexEpisodes.enumerated().map { episodeRow(at: $0.offset) }
    guard let snapshot else { model.indexDate = ""; return }
    let date = DateFormatter.localizedString(from: snapshot.capturedAt, dateStyle: .short, timeStyle: .short)
    model.indexDate = snapshot.isFresh() ? "Snapshot from Glass · \(date)" : "Snapshot from Glass · \(date) · status may be out of date"
    if let requestStatus = player.sharedShow.requestStatus { model.indexDate += "\n\(requestStatus)" }
    if snapshot.isFresh() {
      let delay = snapshot.capturedAt.addingTimeInterval(ShowEpisodeIndexReader.freshnessLimit).timeIntervalSinceNow
      indexExpiry = Timer.scheduledTimer(withTimeInterval: max(0, delay), repeats: false) { [weak self] _ in
        self?.showEpisodeIndex(snapshot)
      }
    }
  }

  private func episodeRow(at row: Int) -> PlaylistEpisodeRow {
    let episode = indexEpisodes[row]
    let status: String
    if episode.ambiguous { status = "Multiple sources; availability unknown" }
    else if !episode.isFresh() { status = "Status unknown (old snapshot)" }
    else if episode.exists == false { status = "Missing locally" }
    else if episode.size > 0 && episode.received == episode.size {
      status = episode.localSize == nil ? "Local availability not checked" : "Local file size differs from snapshot"
    } else if episode.size == 0 { status = "Status unknown" }
    else if episode.wanted == false { status = "Not selected" }
    else if episode.wanted == true { status = episode.received > 0 ? "Incomplete" : "Selected" }
    else { status = "Status unknown" }
    let received = ByteCountFormatter.string(fromByteCount: Int64(clamping: episode.received), countStyle: .file)
    let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: episode.size), countStyle: .file)
    let date = DateFormatter.localizedString(from: episode.capturedAt, dateStyle: .short, timeStyle: .short)
    return PlaylistEpisodeRow(id: row, title: "\(episode.path) — \(status) · \(received) of \(size)",
                              help: "\(episode.path)\n\(status) · \(received) of \(size)\nSnapshot from Glass · \(date)")
  }

  // MARK: - Total length

  private func showTotalLength() {
    guard let playlistTotalLength, playlistTotalLengthIsReady else { return }
    if !model.selection.isEmpty {
      let info = player.info
      guard let first = model.selection.first, currentIndex(for: first) != nil else { return }
      let selectedDuration = info.calculateTotalDuration(indexes(for: model.selection))
      model.totalLength = String(format: NSLocalizedString("playlist.total_length_with_selected", comment: "%@ of %@ selected"),
                                            VideoTime(selectedDuration).stringRepresentation,
                                            VideoTime(playlistTotalLength).stringRepresentation)
    } else {
      model.totalLength = String(format: NSLocalizedString("playlist.total_length", comment: "%@ in total"),
                                            VideoTime(playlistTotalLength).stringRepresentation)
    }
  }

  private func hideTotalLength() {
    model.totalLength = ""
  }

  func refreshTotalLength() {
    let totalDuration: Double? = player.info.calculateTotalDuration()
    if let duration = totalDuration {
      playlistTotalLengthIsReady = true
      playlistTotalLength = duration
      DispatchQueue.main.async {
        self.showTotalLength()
      }
    } else {
      DispatchQueue.main.async {
        self.hideTotalLength()
      }
    }
  }


  fileprivate func selectionChanged() { showTotalLength() }

  fileprivate func play(_ row: PlaylistRowID) {
    guard let index = currentIndex(for: row) else { return }
    player.playFileInPlaylist(index)
    model.selection.removeAll()
    updateTable()
  }

  fileprivate func dragItem(_ row: PlaylistRowID) -> NSItemProvider {
    guard let rows = targetIndexes(for: row) else { return NSItemProvider() }
    let paths = player.info.$playlist.withLock { playlist in
      rows.filter { playlist.indices.contains($0) }.map { playlist[$0].filename }
    }
    return playlistDragProvider(paths: paths, rows: rows)
  }

  fileprivate func perform(_ item: NSMenuItem, row: PlaylistRowID?, snapshot: [PlaylistRowID]) {
    if let row {
      guard snapshot == model.rows.map(\.id), let rows = targetIndexes(for: row) else { return }
      selectedRows = rows
    }
    guard let action = item.action else { return }
    NSApp.sendAction(action, to: item.target ?? self, from: item)
  }

  @objc func copy(_ sender: Any?) {
    guard let first = model.selection.first, currentIndex(for: first) != nil else { return }
    let rows = indexes(for: model.selection)
    do {
      let data = try NSKeyedArchiver.archivedData(withRootObject: rows, requiringSecureCoding: true)
      let paths = player.info.$playlist.withLock { playlist in rows.filter { playlist.indices.contains($0) }.map { playlist[$0].filename } }
      let pasteboard = NSPasteboard.general
      pasteboard.declareTypes([.iinaPlaylistItem, .nsFilenames], owner: nil)
      pasteboard.setData(data, forType: .iinaPlaylistItem)
      pasteboard.setPropertyList(paths, forType: .nsFilenames)
    } catch {
      Logger.log("Failed to copy from playlist to pasteboard: \(error)", level: .error, subsystem: player.subsystem)
    }
  }
}

// MARK: - Context menu

extension SidebarPlaylistPane: NSMenuDelegate {
  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === sharedShowButton.menu else { return }
    let title = sharedShowButton.title
    menu.removeAllItems()
    menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
    buildSharedShowMenu(menu)
  }

  fileprivate func playlistMenu(for row: PlaylistRowID) -> NSMenu {
    guard let target = targetIndexes(for: row) else { return NSMenu() }
    let menu = buildMenu(forRows: target)
    let targetsCurrent = player.info.$playlist.withLock { playlist in
      target.count == 1 && target.first.map { playlist.indices.contains($0) && playlist[$0].isCurrent } == true
    }
    if targetsCurrent && player.info.currentURL?.isFileURL == true {
      menu.addItem(.separator())
      let sharing = NSMenuItem(title: "Shared Show", action: nil, keyEquivalent: "")
      let choices = NSMenu()
      buildSharedShowMenu(choices)
      sharing.submenu = choices
      menu.addItem(sharing)
    }
    return menu
  }

  fileprivate func episodeMenu(for row: Int) -> NSMenu {
    let menu = NSMenu()
    guard indexEpisodes.indices.contains(row), let snapshot = indexSnapshot else { return menu }
    let episode = indexEpisodes[row]
    let request = NSMenuItem(title: "Request Download in Glass", action: #selector(requestIndexedEpisode(_:)), keyEquivalent: "")
    request.target = self
    request.representedObject = (episode, snapshot)
    request.isEnabled = snapshot.showID != nil && episode.isFresh() && !episode.ambiguous
    menu.addItem(request)
    addDownloadRequestActions(to: menu)
    return menu
  }

  private func buildSharedShowMenu(_ menu: NSMenu) {
    SharedShowMenuContent.populate(menu, session: player.sharedShow, target: self,
                                   canEnable: player.info.currentURL?.isFileURL == true && player.info.state.loaded)
  }

  private func addDownloadRequestActions(to menu: NSMenu) {
    SharedShowMenuContent.addDownloadRequestActions(to: menu, session: player.sharedShow, target: self)
  }

  @objc private func retryDownloadRequest(_ sender: NSMenuItem) { player.sharedShow.retryRequest() }
  @objc private func withdrawDownloadRequest(_ sender: NSMenuItem) { player.sharedShow.withdrawRequest() }

  @objc private func requestIndexedEpisode(_ sender: NSMenuItem) {
    guard let (episode, snapshot) = sender.representedObject as? (ShowEpisodeIndexReader.Episode, ShowEpisodeIndexReader.Snapshot) else { return }
    player.sharedShow.request(episode, snapshot: snapshot)
  }

  @objc private func enableSharedShow(_ sender: NSMenuItem) {
    SharedShowMenuContent.enableSharing(for: player, in: window ?? player.currentWindow)
  }

  @objc private func hostWatchTogether(_ sender: NSMenuItem) { player.sharedShow.hostWatchTogether() }
  @objc private func leaveWatchTogether(_ sender: NSMenuItem) { player.sharedShow.leaveWatchTogether() }
  @objc private func followSharedViewer(_ sender: NSMenuItem) {
    guard let record = sender.representedObject as? SharedShowStore.Progress else { return }
    player.sharedShow.follow(record)
  }

  @objc private func resumeSharedPosition(_ sender: NSMenuItem) {
    guard let record = sender.representedObject as? SharedShowStore.Progress else { return }
    player.sharedShow.resume(record)
  }

  @IBAction func contextMenuPlayInNewWindow(_ sender: NSMenuItem) {
    let files = {
      self.player.info.$playlist.withLock { playlist in
        self.selectedRows!.enumerated().map { (_, i) in
          URL(fileURLWithPath: playlist[i].filename)
        }}
    }()
    PlayerCore.newPlayerCore.openURLs(files)
  }

  @IBAction func contextMenuDeleteFile(_ sender: NSMenuItem) {
    guard let selectedRows else { return }
    Logger.log("User chose to delete files from playlist at indexes: \(selectedRows.map{$0})", subsystem: player.subsystem)

    var successes = IndexSet()
    for index in selectedRows {
      let playlistItem = player.info.$playlist.withLock { $0[index] }
      guard !playlistItem.isNetworkResource else { continue }
      let url = URL(fileURLWithPath: playlistItem.filename)
      do {
        Logger.log("Trashing row \(index): \(url.standardizedFileURL)", subsystem: player.subsystem)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        successes.insert(index)
      } catch let error {
        Utility.showAlert("playlist.error_deleting", arguments: [error.localizedDescription])
      }
    }
    if !successes.isEmpty {
      player.playlistRemove(successes)
    }
  }

  @IBAction func contextMenuDeleteFileAfterPlayback(_ sender: NSMenuItem) {
    // WIP
  }

  @IBAction func contextMenuShowInFinder(_ sender: NSMenuItem) {
    guard let selectedRows else { return }
    var urls: [URL] = []
    player.info.$playlist.withLock { playlist in
      for index in selectedRows {
        if !playlist[index].isNetworkResource {
          urls.append(URL(fileURLWithPath: playlist[index].filename))
        }
      }
    }
    model.selection.removeAll()
    NSWorkspace.shared.activateFileViewerSelecting(urls)
  }

  @IBAction func contextMenuAddSubtitle(_ sender: NSMenuItem) {
    guard let selectedRows, let index = selectedRows.first else { return }
    let filename = player.info.$playlist.withLock { $0[index].filename }
    let fileURL = URL(fileURLWithPath: filename).deletingLastPathComponent()
    Utility.quickMultipleOpenPanel(title: NSLocalizedString("alert.choose_media_file.title", comment: "Choose Media File"), dir: fileURL, canChooseDir: true) { subURLs in
      for subURL in subURLs {
        guard Utility.supportedFileExt[.sub]!.contains(subURL.pathExtension.lowercased()) else { return }
        self.player.info.$matchedSubs.withLock { $0[filename, default: []].append(subURL) }
      }
      self.updateTable()
    }
  }

  @IBAction func contextMenuWrongSubtitle(_ sender: NSMenuItem) {
    guard let selectedRows else { return }
    for index in selectedRows {
      let filename = player.info.$playlist.withLock { $0[index].filename }
      player.info.$matchedSubs.withLock { $0[filename]?.removeAll() }
      updateTable()
    }
  }

  @IBAction func contextOpenInBrowser(_ sender: NSMenuItem) {
    guard let selectedRows else { return }
    selectedRows.forEach { i in
      let info = player.info.playlist[i]
      if info.isNetworkResource, let url = URL(string: info.filename) {
        NSWorkspace.shared.open(url)
      }
    }
  }

  @IBAction func contextCopyURL(_ sender: NSMenuItem) {
    guard let selectedRows else { return }
    let urls = selectedRows.compactMap { i -> String? in
      let info = player.info.playlist[i]
      return info.isNetworkResource ? info.filename : nil
    }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([urls.joined(separator: "\n") as NSString])
  }

  private func buildMenu(forRows rows: IndexSet) -> NSMenu {
    let result = NSMenu()
    let isSingleItem = rows.count == 1

    if !rows.isEmpty {
      let matchedSubCount = rows.map { index in
        player.info.$playlist.withLock {
          player.info.getMatchedSubs($0[index].filename)?.count ?? 0
        }
      }.reduce(0, +)
      let title: String = isSingleItem ?
        player.info.$playlist.withLock { $0[rows.first!] }.filenameForDisplay:
        String(format: NSLocalizedString("pl_menu.title_multi", comment: "%d Items"), rows.count)

      result.addItem(withTitle: title)
      result.addItem(NSMenuItem.separator())
      result.addItem(.sectionHeader(title: NSLocalizedString("pl_menu.playback", comment: "Playback")))
      result.addItem(withTitle: NSLocalizedString("pl_menu.play_in_new_window", comment: "Play in New Window"), action: #selector(self.contextMenuPlayInNewWindow(_:)))

      if isSingleItem || matchedSubCount != 0 {
        result.addItem(NSMenuItem.separator())
        result.addItem(.sectionHeader(title: String(format: NSLocalizedString("pl_menu.subtitles", comment: "Subtitles (%@ loaded)"), matchedSubCount)))
        if isSingleItem {
          result.addItem(withTitle: NSLocalizedString("pl_menu.add_sub", comment: "Add Subtitle…"), action: #selector(self.contextMenuAddSubtitle(_:)))
        }
        if matchedSubCount != 0 {
          result.addItem(withTitle: NSLocalizedString("pl_menu.wrong_sub", comment: "Wrong Subtitle"), action: #selector(self.contextMenuWrongSubtitle(_:)))
        }
      }

      result.addItem(NSMenuItem.separator())
      // network resources related operations
      let networkCount = player.info.$playlist.withLock { playlist in
        rows.filter { playlist[$0].isNetworkResource }
      }.count
      if networkCount != 0 {
        result.addItem(.sectionHeader(title: NSLocalizedString("pl_menu.network_resources", comment: "Network Resources")))
        result.addItem(withTitle: NSLocalizedString("pl_menu.browser", comment: "Open in Browser"), action: #selector(self.contextOpenInBrowser(_:)))
        result.addItem(withTitle: NSLocalizedString(networkCount == 1 ? "pl_menu.copy_url" : "pl_menu.copy_url_multi", comment: "Copy URL(s)"), action: #selector(self.contextCopyURL(_:)))
        result.addItem(NSMenuItem.separator())
      }
      // file related operations
      let localCount = rows.count - networkCount
      if localCount != 0 {
        result.addItem(.sectionHeader(title: NSLocalizedString("pl_menu.file_operations", comment: "File Operations")))
        result.addItem(withTitle: NSLocalizedString(localCount == 1 ? "pl_menu.delete" : "pl_menu.delete_multi", comment: "Delete"), action: #selector(self.contextMenuDeleteFile(_:)))
        // result.addItem(withTitle: NSLocalizedString(isSingleItem ? "pl_menu.delete_after_play" : "pl_menu.delete_after_play_multi", comment: "Delete After Playback"), action: #selector(self.contextMenuDeleteFileAfterPlayback(_:)))

        result.addItem(withTitle: NSLocalizedString("pl_menu.show_in_finder", comment: "Show in Finder"), action: #selector(self.contextMenuShowInFinder(_:)))
        result.addItem(NSMenuItem.separator())
      }
    }

    // menu items from plugins
    var hasPluginMenuItems = false
    let filenames = Array(rows)
    let pluginMenuItems = player.plugins.map {
      plugin -> (JavascriptPluginInstance, [JavascriptPluginMenuItem]) in
      if let builder = (plugin.apis["playlist"] as! JavascriptAPIPlaylist).menuItemBuilder?.value,
        let value = builder.call(withArguments: [filenames]),
        value.isObject,
        let items = value.toObject() as? [JavascriptPluginMenuItem] {
        hasPluginMenuItems = true
        return (plugin, items)
      }
      return (plugin, [])
    }
    if hasPluginMenuItems {
      result.addItem(withTitle: NSLocalizedString("pl_menu.plugin", comment: "Plugin"))
      for (plugin, items) in pluginMenuItems {
        for item in items {
          add(menuItemDef: item, to: result, for: plugin)
        }
      }
      result.addItem(NSMenuItem.separator())
    }

    return result
  }

  @discardableResult
  private func add(menuItemDef item: JavascriptPluginMenuItem,
                   to menu: NSMenu,
                   for plugin: JavascriptPluginInstance) -> NSMenuItem {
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
                              action: #selector(plugin.playlistMenuItemAction(_:)),
                              target: plugin,
                              obj: item)
    }

    menuItem.isEnabled = item.enabled
    menuItem.state = item.selected ? .on : .off
    if !item.items.isEmpty {
      menuItem.submenu = NSMenu()
      for submenuItem in item.items {
        add(menuItemDef: submenuItem, to: menuItem.submenu!, for: plugin)
      }
    }
    return menuItem
  }
}


private struct PlaylistContent: View {
  @ObservedObject var model: PlaylistPresentation
  unowned let pane: SidebarPlaylistPane

  var body: some View {
    VStack(spacing: 0) {
      VStack(spacing: 0) {
        List(selection: $model.selection) {
          ForEach(model.rows) { row in
            PlaylistRowContent(row: row, height: model.rowHeight)
              .tag(row.id)
              .onDrag { pane.dragItem(row.id) }
              .onAppear { pane.rowVisibilityChanged(row.id, visible: true) }
              .onDisappear { pane.rowVisibilityChanged(row.id, visible: false) }
              .simultaneousGesture(TapGesture(count: 2).onEnded { pane.play(row.id) })
              .contextMenu { PlaylistMenuItems(menu: pane.playlistMenu(for: row.id), pane: pane, row: row.id, snapshot: model.rows.map(\.id)) }
          }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: .sidebarTableBackground))
        .onChange(of: model.selection) { pane.selectionChanged() }
        if !model.episodes.isEmpty {
          VStack(alignment: .leading) {
            Text(NSLocalizedString("playlist.unavailable_episodes", value: "Unavailable Episodes", comment: "")).font(.headline)
            Text(model.indexDate).font(.caption).foregroundStyle(.secondary)
            List(model.episodes) { episode in
              Text(episode.title).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                .help(episode.help)
                .contextMenu { PlaylistMenuItems(menu: pane.episodeMenu(for: episode.id), pane: pane, row: nil, snapshot: []) }
            }.listStyle(.plain)
          }.frame(maxHeight: .infinity)
        }
      }
      HStack(spacing: 8) {
        PlaylistSharedShowButton(button: pane.sharedShowButton)
        Spacer()
        Text(model.totalLength).font(.system(size: 11)).foregroundStyle(.secondary)
        Spacer()
      }.padding(.horizontal, model.toolbarHorizontal).padding(.vertical, model.toolbarVertical)
    }
  }
}

private struct PlaylistSharedShowButton: NSViewRepresentable {
  let button: NSPopUpButton
  func makeNSView(context: Context) -> NSPopUpButton { button }
  func updateNSView(_ nsView: NSPopUpButton, context: Context) {}
}

private struct PlaylistRowContent: View {
  let row: PlaylistRow
  let height: CGFloat
  @State private var folded = true
  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        Text(row.playing ? "▶" : "").frame(width: 16)
        if let prefix = row.prefix {
          Button(folded ? "…" : prefix) { folded.toggle() }.buttonStyle(.plain)
        }
        Text(row.title).lineLimit(1).truncationMode(.middle).help(row.title)
        Spacer(minLength: 0)
        if let artist = row.artist { Text(artist).font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary).help(artist) }
        Text(row.duration).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
      }.frame(minHeight: max(0, height - 3))
      GeometryReader { geometry in
        Rectangle().fill(Color.accentColor).frame(width: max(0, min(1, row.progress)) * geometry.size.width)
      }.frame(height: 3)
    }
  }
}

private struct PlaylistMenuItems: View {
  let menu: NSMenu
  unowned let pane: SidebarPlaylistPane
  let row: PlaylistRowID?
  let snapshot: [PlaylistRowID]
  var body: some View {
    ForEach(Array(menu.items.enumerated()), id: \.offset) { _, item in
      if item.isSeparatorItem {
        Divider()
      } else if let submenu = item.submenu {
        Menu(item.title) { PlaylistMenuItems(menu: submenu, pane: pane, row: row, snapshot: snapshot) }.disabled(!item.isEnabled)
      } else if item.action != nil {
        Button { pane.perform(item, row: row, snapshot: snapshot) } label: {
          if item.state == .on { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
        }.disabled(!item.isEnabled)
      } else {
        Text(item.title)
      }
    }
  }
}
