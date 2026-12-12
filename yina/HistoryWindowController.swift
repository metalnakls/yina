//
//  HistoryWindowController.swift
//  yina
//
//  Created by lhc on 28/4/2017.
//  Copyright © 2017 lhc. All rights reserved.
//

import Cocoa
import SwiftUI
import UniformTypeIdentifiers

fileprivate let MenuItemTagSearchFilename = 200
fileprivate let MenuItemTagSearchFullPath = 201
fileprivate let MenuItemTagExpandAll = 400
fileprivate let MenuItemTagCollapseAll = 401

class HistoryWindowController: NSWindowController, NSMenuItemValidation {

  enum SortOption: Int {
    case lastPlayed = 0
    case fileLocation
  }

  enum SearchOption {
    case filename, fullPath
  }

  private let model = HistoryTableModel()

  private var groupBy: SortOption { SortOption(rawValue: model.groupBy) ?? .lastPlayed }
  private var searchOption: SearchOption = .fullPath

  private var searchToolbarItem: NSSearchToolbarItem?

  private var observers: [NSObjectProtocol] = []

  private var rows: [HistoryRow] = []
  private var groups: [HistoryGroup] = []
  private var loadGeneration = 0
  private var searchIndex = 0
  private var searchRow: HistoryRow?
  private var pendingRegroup: DispatchWorkItem?
  private let rowQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "YINAHistoryRows"
    queue.qualityOfService = .utility
    queue.maxConcurrentOperationCount = 2
    return queue
  }()

  init() {
    let window = CommonWindow(
      contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
      styleMask: [.titled, .closable, .resizable, .miniaturizable],
      backing: .buffered,
      defer: false,
      usesUnifiedToolbar: true
    )
    window.title = NSLocalizedString("history_window.title", comment: "Playback History")
    if !AppEnvironment.isCleanStart { window.setFrameAutosaveName("PlaybackHistoryWindow") }
    window.minSize = NSMakeSize(400, 200)
    super.init(window: window)

    let toolbar = NSToolbar(identifier: "HistoryWindowToolbar")
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    toolbar.allowsUserCustomization = false
    toolbar.autosavesConfiguration = false
    window.toolbar = toolbar
    window.toolbarStyle = .unified

    observers.append(NotificationCenter.default.addObserver(
      forName: .yinaHistoryUpdated, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, self.window?.isVisible == true else { return }
      self.reloadData()
    })
    observers.append(NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: window, queue: .main
    ) { [weak self] _ in
      self?.cancelLoading()
    })

    window.contentViewController = NSHostingController(rootView: HistoryTableView(
      model: model,
      load: { [weak self] row in self?.resolve(row) },
      unload: { [weak self] row in self?.cancelPendingRow(row) },
      play: { [weak self] ids in self?.play(ids: ids, newWindow: false) },
      open: { [weak self] ids in self?.open(ids: ids) },
      search: { [weak self] in self?.searchToolbarItem?.beginSearchInteraction() },
      playNew: { [weak self] ids in self?.play(ids: ids, newWindow: true) },
      reveal: { [weak self] ids in self?.reveal(ids: ids) },
      remove: { [weak self] ids in self?.remove(ids: ids) },
      trash: { [weak self] ids in self?.trash(ids: ids) }
    ))
  }

  override func showWindow(_ sender: Any?) {
    let wasVisible = window?.isVisible == true
    super.showWindow(sender)
    if !wasVisible { reloadData() }
  }

  deinit {
    rowQueue.cancelAllOperations()
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func cancelLoading() {
    loadGeneration += 1
    rowQueue.cancelAllOperations()
    pendingRegroup?.cancel()
    pendingRegroup = nil
    searchRow = nil
    searchIndex = 0
  }

  func reloadData() {
    cancelLoading()
    let generation = loadGeneration
    // A blocked file operation must never hold up the next in-memory snapshot.
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let entries = HistoryController.shared.$history.withLock { $0.map { $0.detachedCopy() } }
      let rows = HistoryRow.snapshot(entries, generation: generation)
      DispatchQueue.main.async { [weak self] in
        guard let self, generation == self.loadGeneration else { return }
        self.rows = rows
        self.prepareData()
        self.filterRows()
      }
    }
  }

  private var query: String { searchToolbarItem?.searchField.stringValue ?? "" }

  private func cancelPendingRow(_ row: HistoryRow) {
    guard row !== searchRow, let operation = row.operation, operation.queuePriority == .high,
          !operation.isExecuting, !operation.isFinished else { return }
    operation.cancel()
    row.operation = nil
  }

  private func resolve(_ row: HistoryRow, priority: Operation.QueuePriority = .high) {
    guard row.generation == loadGeneration, row.state == nil else { return }
    if let operation = row.operation {
      if priority.rawValue > operation.queuePriority.rawValue { operation.queuePriority = priority }
      return
    }
    let generation = loadGeneration
    let entry = row.entry.detachedCopy()
    let operation = BlockOperation()
    row.operation = operation
    operation.queuePriority = priority
    operation.addExecutionBlock { [weak self, weak row, weak operation] in
      guard operation?.isCancelled == false else { return }
      let url = entry.resolvedURL()
      guard operation?.isCancelled == false else { return }
      let exists = !url.isFileURL || FileManager.default.fileExists(atPath: url.path)
      let state = HistoryRow.State(exists: exists, progress: exists ? entry.mpvProgress : nil)
      DispatchQueue.main.async { [weak self, weak row, weak operation] in
        guard let self, let row, let operation, row.operation === operation,
              generation == self.loadGeneration else { return }
        let moved = row.entry.url != url || row.entry.name != entry.name
        row.entry = entry
        row.operation = nil
        row.state = state
        if moved && (self.groupBy == .fileLocation || !self.query.isEmpty) { self.regroupMovedRows() }
        if self.searchRow === row {
          self.searchRow = nil
          self.resolveNextSearchRow()
        }
      }
    }
    rowQueue.addOperation(operation)
  }

  // A moved file can match the query under its new name. Check unvisited
  // entries one at a time, leaving a worker available for visible rows.
  private func resolveNextSearchRow() {
    guard searchRow == nil, groupBy == .fileLocation || !query.isEmpty else { return }
    while searchIndex < rows.count {
      let row = rows[searchIndex]
      searchIndex += 1
      if row.state != nil { continue }
      searchRow = row
      resolve(row, priority: .low)
      return
    }
  }

  private func regroupMovedRows() {
    guard pendingRegroup == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.pendingRegroup = nil
      self.prepareData()
      self.filterRows(preservingSelection: true)
    }
    pendingRegroup = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
  }

  private func filterRows(preservingSelection: Bool = false) {
    let query = self.query
    let filtered = query.isEmpty ? groups : groups.compactMap { group -> HistoryGroup? in
      let matches = group.entries.filter { row in
        let text = searchOption == .filename ? row.entry.name : row.entry.url.path
        return text.localizedStandardContains(query)
      }
      return matches.isEmpty ? nil : HistoryGroup(id: group.id, entries: matches)
    }
    let previous = preservingSelection ? Set(model.groups.map(\.id)) : []
    let keys = Set(filtered.map(\.id))
    model.groups = filtered
    if preservingSelection {
      model.expanded = model.expanded.intersection(keys).union(keys.subtracting(previous))
      model.selection.formIntersection(filtered.flatMap { $0.entries.map(\.id) })
    } else {
      model.expanded = keys
      model.selection = []
    }
    resolveNextSearchRow()
  }

  private func prepareData() {
    let mode = groupBy
    let grouped = Dictionary(grouping: rows) { row -> String in
      switch mode {
      case .lastPlayed: return row.day
      case .fileLocation:
        let url = row.entry.url
        return url.isFileURL ? url.deletingLastPathComponent().path : (url.host(percentEncoded: false) ?? "-")
      }
    }
    groups = grouped.map { HistoryGroup(id: $0.key, entries: $0.value) }
    switch mode {
    case .lastPlayed:
      let latest = grouped.mapValues { $0.lazy.map { $0.entry.addedDate }.max() ?? .distantPast }
      groups.sort { latest[$0.id]! > latest[$1.id]! }
    case .fileLocation:
      groups.sort { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }
  }

  private func removeAfterConfirmation(_ entries: [PlaybackHistory]) {
    Utility.quickAskPanel("delete_history", sheetWindow: window) { respond in
      guard respond == .alertFirstButtonReturn else { return }
      HistoryController.shared.remove(entries)
    }
  }

  private func removeAllAfterConfirmation() {
    Utility.quickAskPanel("delete_all_history", sheetWindow: window) { respond in
      guard respond == .alertFirstButtonReturn else { return }
      HistoryController.shared.removeAll()
    }
  }

  private func removeFileAfterConfirmation(_ entries: [PlaybackHistory]) {
    Utility.quickAskPanel("delete_file", sheetWindow: window) { respond in
      guard respond == .alertFirstButtonReturn else { return }
      entries.forEach {
        try? FileManager.default.trashItem(at: $0.url, resultingItemURL: nil)
      }
      self.reloadData()
    }
  }

  // MARK: - Searching

  @objc func searchFieldAction(_ sender: NSSearchField) {
    filterRows()
  }

  private func entries(for ids: Set<String>) -> [PlaybackHistory] {
    model.rows(for: ids).map(\.entry)
  }

  // A selection can include rows that have never scrolled into view.
  private func withAvailableEntries(_ ids: Set<String>, perform: @escaping ([PlaybackHistory]) -> Void) {
    let selected = model.rows(for: ids)
    let generation = loadGeneration
    let finish = { [weak self] in
      guard let self, generation == self.loadGeneration else { return }
      let available = selected.filter { $0.state?.exists == true }.map(\.entry)
      if !available.isEmpty { perform(available) }
    }
    let pending = selected.filter { $0.state == nil }
    guard !pending.isEmpty else { finish(); return }
    // Each worker enqueues its result on main before its operation completes.
    let action = BlockOperation { DispatchQueue.main.async(execute: finish) }
    action.queuePriority = .veryHigh
    for row in pending {
      resolve(row, priority: .veryHigh)
      if let operation = row.operation { action.addDependency(operation) }
    }
    rowQueue.addOperation(action)
  }

  private func play(ids: Set<String>, newWindow: Bool) {
    withAvailableEntries(ids) { entries in
      let player = newWindow ? PlayerCore.newPlayerCore : PlayerCore.active
      player.openURLsAsync(entries.map(\.url), shouldAutoLoad: false, history: entries.map { $0.detachedCopy() })
    }
  }

  private func open(ids: Set<String>) {
    withAvailableEntries(ids) { entries in
      PlayerCore.activeOrNew.openURLsAsync([entries[0].url], history: [entries[0].detachedCopy()])
    }
  }

  private func reveal(ids: Set<String>) {
    withAvailableEntries(ids) { entries in NSWorkspace.shared.activateFileViewerSelecting(entries.map(\.url)) }
  }

  private func remove(ids: Set<String>) {
    let selected = entries(for: ids)
    if !selected.isEmpty { removeAfterConfirmation(selected) }
  }

  private func trash(ids: Set<String>) {
    withAvailableEntries(ids) { [weak self] entries in self?.removeFileAfterConfirmation(entries) }
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    switch menuItem.tag {
    case MenuItemTagExpandAll: return hasCollapsedGroup
    case MenuItemTagCollapseAll: return hasExpandedGroup
    default: return menuItem.isEnabled
    }
  }

  private var hasExpandedGroup: Bool { model.hasExpandedGroup }
  private var hasCollapsedGroup: Bool { model.hasCollapsedGroup }

  @objc func clear(_ sender: Any) {
    removeAllAfterConfirmation()
  }

  @objc func searchInOption(_ sender: NSMenuItem) {
    searchOption = sender.tag == MenuItemTagSearchFilename ? .filename : .fullPath
    sender.menu?.items.forEach { $0.state = .off }
    sender.state = .on
    filterRows()
  }

  private func setExpanded(_ shouldExpand: Bool) {
    model.setExpanded(shouldExpand)
  }

  @objc func expandCollapseAction(_ sender: NSMenuItem) {
    setExpanded(sender.tag == MenuItemTagExpandAll)
  }

  private func setGroupBy(_ value: Int) {
    model.groupBy = SortOption(rawValue: value)?.rawValue ?? SortOption.lastPlayed.rawValue
    prepareData()
    filterRows()
  }

  @objc func groupByChangedAction(_ sender: NSMenuItem) {
    setGroupBy(sender.tag)
  }
}

// MARK: - Toolbar

extension HistoryWindowController: NSToolbarDelegate {
  private static let clear = NSToolbarItem.Identifier("Clear")
  private static let groupBy = NSToolbarItem.Identifier("GroupBy")
  private static let expandCollapse = NSToolbarItem.Identifier("ExpandCollapse")
  private static let searchField = NSToolbarItem.Identifier("SearchField")
  private static let toolbarItems = [groupBy, expandCollapse, .space, clear, .space, searchField]

  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    Self.toolbarItems
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    Self.toolbarItems
  }

  func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
    switch itemIdentifier {
    case Self.clear:
      let item = NSToolbarItem(itemIdentifier: itemIdentifier)
      item.label = NSLocalizedString("history_window.toolbar.clear", comment: "Clear Playback History")
      item.view = NSHostingView(rootView: HistoryClearControl { [weak self] in self?.removeAllAfterConfirmation() })
      return item

    case Self.groupBy:
      let item = NSToolbarItem(itemIdentifier: itemIdentifier)
      item.label = NSLocalizedString("history_window.toolbar.group_by", comment: "Group By")
      item.view = NSHostingView(rootView: HistoryGroupingControl(model: model) { [weak self] value in
        self?.setGroupBy(value)
      })
      let menu = NSMenuItem(title: NSLocalizedString("history_window.toolbar.group_by.menu", comment: "Group by"), action: nil, keyEquivalent: "")
      let submenu = NSMenu()
      submenu.addItem(withTitle: NSLocalizedString("history_window.toolbar.group_by.date", comment: "Date"), action: #selector(groupByChangedAction(_:)))
      submenu.addItem(withTitle: NSLocalizedString("history_window.toolbar.group_by.location", comment: "Folder and Website"), action: #selector(groupByChangedAction(_:)))
      submenu.items[0].tag = SortOption.lastPlayed.rawValue
      submenu.items[1].tag = SortOption.fileLocation.rawValue
      menu.submenu = submenu
      item.menuFormRepresentation = menu
      return item

    case Self.expandCollapse:
      let item = NSToolbarItem(itemIdentifier: itemIdentifier)
      item.label = NSLocalizedString("history_window.toolbar.expand_collapse", comment: "Expand/Collapse")
      item.view = NSHostingView(rootView: HistoryExpansionControl(model: model) { [weak self] expand in
        self?.setExpanded(expand)
      })
      let menu = NSMenuItem(title: NSLocalizedString("history_window.toolbar.expand_collapse", comment: "Expand/Collapse"), action: nil, keyEquivalent: "")
      let submenu = NSMenu()
      let expandItem = NSMenuItem(title: NSLocalizedString("history_window.toolbar.expand_all", comment: "Expand All"), action: #selector(expandCollapseAction(_:)), keyEquivalent: "")
      expandItem.tag = MenuItemTagExpandAll
      let collapseItem = NSMenuItem(title: NSLocalizedString("history_window.toolbar.collapse_all", comment: "Collapse All"), action: #selector(expandCollapseAction(_:)), keyEquivalent: "")
      collapseItem.tag = MenuItemTagCollapseAll
      [expandItem, collapseItem].forEach { submenu.addItem($0) }
      menu.submenu = submenu
      item.menuFormRepresentation = menu
      return item

    case Self.searchField:
      let item = NSSearchToolbarItem(itemIdentifier: itemIdentifier)
      item.preferredWidthForSearchField = 100
      let searchField = item.searchField
      searchField.target = self
      searchField.action = #selector(searchFieldAction(_:))
      searchField.searchMenuTemplate = makeSearchMenu()
      searchField.recentsAutosaveName = "YINAHistorySearchField"
      self.searchToolbarItem = item
      return item

    default: return nil
    }
  }

  func makeSearchMenu() -> NSMenu {
    let searchIn = NSMenuItem.sectionHeader(title: NSLocalizedString("history_window.search.search_in", comment: "Search in"))

    let filenameItem = NSMenuItem(title: NSLocalizedString("history_window.search.filename", comment: "Filename"), action: #selector(searchInOption(_:)), keyEquivalent: "")
    filenameItem.tag = MenuItemTagSearchFilename
    filenameItem.target = self

    let fullPathItem = NSMenuItem(title: NSLocalizedString("history_window.search.full_path", comment: "Full Path"), action: #selector(searchInOption(_:)), keyEquivalent: "")
    fullPathItem.tag = MenuItemTagSearchFullPath
    fullPathItem.target = self

    (searchOption == .filename ? filenameItem : fullPathItem).state = .on

    // Managed by AppKit; placeholders
    let noRecents = NSMenuItem(title: NSLocalizedString("history_window.search.no_recents", comment: "No Recent Searches"), action: nil, keyEquivalent: "")
    noRecents.tag = NSSearchField.noRecentsMenuItemTag
    noRecents.isEnabled = false
    let recentsTitle = NSMenuItem(title: NSLocalizedString("history_window.search.recents_title", comment: "Recent Searches"), action: nil, keyEquivalent: "")
    recentsTitle.tag = NSSearchField.recentsTitleMenuItemTag
    recentsTitle.isEnabled = false
    let recentItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    recentItem.tag = NSSearchField.recentsMenuItemTag
    let clear = NSMenuItem(title: NSLocalizedString("history_window.search.clear_recents", comment: "Clear Recents"), action: nil, keyEquivalent: "")
    clear.tag = NSSearchField.clearRecentsMenuItemTag
    clear.image = .sf("trash")

    let menu = NSMenu()
    [searchIn, filenameItem, fullPathItem, .separator(), noRecents, recentsTitle, recentItem, .separator(), clear].forEach { menu.addItem($0) }

    return menu
  }
}

// MARK: - SwiftUI history table

private final class HistoryRow: ObservableObject, Identifiable {
  struct State {
    let exists: Bool
    let progress: VideoTime?
  }
  let id: String
  let generation: Int
  var entry: PlaybackHistory
  let day: String
  let time: String
  lazy var dateAndTime = Self.longTimeFormatter.string(from: entry.addedDate)
  @Published var state: State?
  var operation: BlockOperation?

  private static let longTimeFormatter = makeTimeFormatter("yyMMddjmm")

  private static func makeTimeFormatter(_ template: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.setLocalizedDateFormatFromTemplate(template)
    formatter.dateFormat = formatter.dateFormat
      .replacingOccurrences(of: "(?<!h)h(?!h)", with: "hh", options: .regularExpression)
      .replacingOccurrences(of: "(?<!H)H(?!H)", with: "HH", options: .regularExpression)
    return formatter
  }

  static func snapshot(_ entries: [PlaybackHistory], generation: Int) -> [HistoryRow] {
    let day = DateFormatter()
    day.dateStyle = .medium
    day.timeStyle = .none
    let time = makeTimeFormatter("jmm")
    return entries.map { HistoryRow(entry: $0, generation: generation, day: day.string(from: $0.addedDate),
                                    time: time.string(from: $0.addedDate)) }
  }

  private init(entry: PlaybackHistory, generation: Int, day: String, time: String) {
    self.entry = entry
    self.generation = generation
    self.day = day
    self.time = time
    id = "entry:" + entry.mpvMd5
  }
}

private struct HistoryGroup: Identifiable {
  let id: String
  let entries: [HistoryRow]
}

private struct HistoryTableItem: Identifiable {
  let id: String
  let group: HistoryGroup?
  let row: HistoryRow?
}

private final class HistoryTableModel: ObservableObject {
  @Published var groups: [HistoryGroup] = [] { didSet { flattened = nil } }
  @Published var expanded: Set<String> = [] { didSet { flattened = nil } }
  @Published var selection: Set<String> = []
  @Published var groupBy = 0
  var hasCollapsedGroup: Bool { expanded.count < groups.count }
  var hasExpandedGroup: Bool { !expanded.isEmpty }

  func setExpanded(_ shouldExpand: Bool) {
    expanded = shouldExpand ? Set(groups.map(\.id)) : []
    if !shouldExpand { selection = [] }
  }

  func rows(for ids: Set<String>) -> [HistoryRow] {
    groups.flatMap { $0.entries.filter { ids.contains($0.id) } }
  }

  private var flattened: [HistoryTableItem]?
  var items: [HistoryTableItem] {
    if let flattened { return flattened }
    var result: [HistoryTableItem] = []
    for group in groups {
      result.append(HistoryTableItem(id: "group:" + group.id, group: group, row: nil))
      if expanded.contains(group.id) {
        for row in group.entries {
          result.append(HistoryTableItem(id: row.id, group: nil, row: row))
        }
      }
    }
    flattened = result
    return result
  }
}

private struct HistoryGroupingControl: View {
  @ObservedObject var model: HistoryTableModel
  let change: (Int) -> Void

  var body: some View {
    Picker(NSLocalizedString("history_window.toolbar.group_by", comment: "Group By"),
           selection: Binding(get: { model.groupBy }, set: { change($0) })) {
      Image(systemName: "calendar.badge.clock")
        .accessibilityLabel(NSLocalizedString("history_window.toolbar.group_by.date", comment: "Date"))
        .help(NSLocalizedString("history_window.toolbar.group_by.date_tooltip", comment: "Sort by Date"))
        .tag(0)
      Image(systemName: "folder")
        .accessibilityLabel(NSLocalizedString("history_window.toolbar.group_by.location", comment: "Folder and Website"))
        .help(NSLocalizedString("history_window.toolbar.group_by.location_tooltip", comment: "Sort by Folder and Website"))
        .tag(1)
    }
    .labelsHidden()
    .pickerStyle(.segmented)
  }
}

private struct HistoryExpansionControl: View {
  @ObservedObject var model: HistoryTableModel
  let change: (Bool) -> Void

  var body: some View {
    ControlGroup {
      Button { change(true) } label: { Image(systemName: "chevron.down.circle") }
        .accessibilityLabel(NSLocalizedString("history_window.toolbar.expand_all", comment: "Expand All"))
        .help(NSLocalizedString("history_window.toolbar.expand_all", comment: "Expand All"))
        .disabled(!model.hasCollapsedGroup)
      Button { change(false) } label: { Image(systemName: "chevron.up.circle") }
        .accessibilityLabel(NSLocalizedString("history_window.toolbar.collapse_all", comment: "Collapse All"))
        .help(NSLocalizedString("history_window.toolbar.collapse_all", comment: "Collapse All"))
        .disabled(!model.hasExpandedGroup)
    }
    .controlGroupStyle(.navigation)
  }
}

private struct HistoryClearControl: View {
  let clear: () -> Void
  var body: some View {
    Button(action: clear) { Image(systemName: "trash") }
      .help(NSLocalizedString("history_window.toolbar.clear", comment: "Clear Playback History"))
      .accessibilityLabel(NSLocalizedString("history_window.toolbar.clear", comment: "Clear Playback History"))
  }
}

private struct HistoryTableView: View {
  @ObservedObject var model: HistoryTableModel
  @State private var mountedRows = false
  let load: (HistoryRow) -> Void
  let unload: (HistoryRow) -> Void
  let play: (Set<String>) -> Void
  let open: (Set<String>) -> Void
  let search: () -> Void
  let playNew: (Set<String>) -> Void
  let reveal: (Set<String>) -> Void
  let remove: (Set<String>) -> Void
  let trash: (Set<String>) -> Void

  var body: some View {
    // Mount a first page before supplying thousands of variable-height rows.
    // Asking AppKit to size the entire archive on first layout reenters its delegate.
    let items = model.items
    Table(items.prefix(mountedRows ? items.count : 48), selection: $model.selection) {
      TableColumn(NSLocalizedString("history_window.col.filename", comment: "Media")) { item in
        if let group = item.group {
          Button {
            if model.expanded.contains(group.id) {
              model.expanded.remove(group.id)
              model.selection.subtract(group.entries.map(\.id))
            } else {
              model.expanded.insert(group.id)
            }
          } label: {
            Label(group.id, systemImage: model.expanded.contains(group.id) ? "chevron.down" : "chevron.right")
              .lineLimit(1)
          }
          .buttonStyle(.plain)
          .onAppear { if !mountedRows { mountedRows = true } }
        } else if let row = item.row {
          HistoryMediaCell(row: row)
            .onChange(of: ObjectIdentifier(row), initial: true) { load(row) }
            .onDisappear { unload(row) }
        }
      }.width(min: 200, ideal: 400)
      TableColumn(NSLocalizedString("history_window.col.progress", comment: "Progress")) { item in
        if let row = item.row { HistoryProgressCell(row: row) }
      }.width(min: 110, ideal: 140)
      TableColumn(NSLocalizedString("history_window.col.played_at", comment: "Played at")) { item in
        if let row = item.row {
          Text(model.groupBy == HistoryWindowController.SortOption.lastPlayed.rawValue ? row.time : row.dateAndTime)
            .monospaced().foregroundStyle(.secondary)
        }
      }.width(min: 60, ideal: 145)
    }
    .contextMenu(forSelectionType: String.self) { ids in
      let entries = model.rows(for: ids)
      let available = entries.contains { $0.state?.exists != false }
      Button(NSLocalizedString("history_window.menu.play", comment: "Play")) { play(ids) }
        .disabled(!available)
      if !PlayerCore.nonIdle.isEmpty {
        Button(NSLocalizedString("history_window.menu.play_new_window", comment: "Play in New Window")) { playNew(ids) }
          .disabled(!available)
      }
      Divider()
      Button(NSLocalizedString("history_window.menu.show_in_finder", comment: "Show in Finder")) { reveal(ids) }
        .disabled(!available)
      Divider()
      Button(NSLocalizedString("history_window.menu.delete", comment: "Delete…")) { remove(ids) }
        .disabled(entries.isEmpty)
      Button(NSLocalizedString("history_window.menu.delete_file", comment: "Move to Trash…")) { trash(ids) }
        .disabled(!available)
    } primaryAction: { ids in open(ids) }
    .onDeleteCommand { remove(model.selection) }
    .background {
      Group {
        Button("") { play(model.selection) }.keyboardShortcut(.return, modifiers: [])
        Button("") { playNew(model.selection) }.keyboardShortcut(.return, modifiers: .command)
        Button("") { reveal(model.selection) }.keyboardShortcut("l", modifiers: .command)
        Button("") { search() }.keyboardShortcut("f", modifiers: .command)
      }.opacity(0).frame(width: 0, height: 0)
    }
  }
}

private struct HistoryMediaCell: View {
  @ObservedObject var row: HistoryRow
  var body: some View {
    HStack(spacing: 8) {
      if row.entry.url.isFileURL {
        Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: row.entry.url.pathExtension) ?? .item))
          .resizable().frame(width: 18, height: 18)
      } else {
        Image(systemName: "network").frame(width: 18, height: 18)
      }
      VStack(alignment: .leading, spacing: 1) {
        if let title = row.entry.title {
          Text(title).lineLimit(1).truncationMode(.middle)
          Text(row.entry.url.isFileURL ? row.entry.name : row.entry.url.absoluteString)
            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        } else {
          Text(row.entry.url.isFileURL ? row.entry.name : row.entry.url.absoluteString)
            .lineLimit(1).truncationMode(.middle)
        }
      }
    }
    .foregroundStyle(row.state?.exists != false ? Color.primary : Color.secondary)
  }
}

private struct HistoryProgressCell: View {
  @ObservedObject var row: HistoryRow
  var body: some View {
    if let progress = row.state?.progress,
       let ratio = progress / row.entry.duration, ratio.isFinite, row.state?.exists == true {
      HStack {
        ProgressView(value: min(max(ratio, 0), 1)).controlSize(.mini)
        Text(progress.stringRepresentation).monospacedDigit()
      }
    }
  }
}
