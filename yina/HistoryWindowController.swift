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

  private let getKey: [SortOption: (PlaybackHistory) -> String] = [
    .lastPlayed: { DateFormatter.localizedString(from: $0.addedDate, dateStyle: .medium, timeStyle: .none) },
    .fileLocation: {
      if $0.url.isFileURL {
        $0.url.deletingLastPathComponent().path
      } else {
        $0.url.host(percentEncoded: false) ?? "-"
      }
    }
  ]

  private let model = HistoryTableModel()

  private var groupBy: SortOption { SortOption(rawValue: model.groupBy) ?? .lastPlayed }
  private var searchOption: SearchOption = .fullPath

  private var searchToolbarItem: NSSearchToolbarItem?

  private var observers: [NSObjectProtocol] = []

  private var historyData: [String: [PlaybackHistory]] = [:]
  private var historyDataKeys: [String] = []
  fileprivate struct RowState {
    let exists: Bool
    let progress: VideoTime?
  }
  private var rowStates: [ObjectIdentifier: RowState] = [:]
  private var resolvedEntries: [PlaybackHistory] = []
  private var loadGeneration = 0
  private let rowQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "YINAHistoryRows"
    queue.qualityOfService = .utility
    queue.maxConcurrentOperationCount = 2
    return queue
  }()
  private static let shortTimeFormatter = makeTimeFormatter("jmm")
  private static let longTimeFormatter = makeTimeFormatter("yyMMddjmm")

  private static func makeTimeFormatter(_ template: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.setLocalizedDateFormatFromTemplate(template)
    formatter.dateFormat = formatter.dateFormat
      .replacingOccurrences(of: "(?<!h)h(?!h)", with: "hh", options: .regularExpression)
      .replacingOccurrences(of: "(?<!H)H(?!H)", with: "HH", options: .regularExpression)
    return formatter
  }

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
      self?.loadGeneration += 1
      self?.rowQueue.cancelAllOperations()
    })

    window.contentViewController = NSHostingController(rootView: HistoryTableView(
      model: model,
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
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  func reloadData() {
    loadGeneration += 1
    let generation = loadGeneration
    rowQueue.cancelAllOperations()
    let operation = BlockOperation()
    operation.addExecutionBlock { [weak self, weak operation] in
      let entries = HistoryController.shared.history
      var rows: [PlaybackHistory] = []
      var states: [ObjectIdentifier: RowState] = [:]
      for original in entries {
        guard operation?.isCancelled == false else { return }
        let entry = original.detachedCopy()
        let url = entry.resolvedURL()
        guard operation?.isCancelled == false else { return }
        let exists = !url.isFileURL || FileManager.default.fileExists(atPath: url.path)
        states[ObjectIdentifier(entry)] = RowState(exists: exists, progress: exists ? entry.mpvProgress : nil)
        rows.append(entry)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, generation == self.loadGeneration else { return }
        self.resolvedEntries = rows
        self.rowStates = states
        self.prepareData(fromHistory: rows)
        self.filterRows()
      }
    }
    rowQueue.addOperation(operation)
  }

  private func filterRows() {
    let query = searchToolbarItem?.searchField.stringValue ?? ""
    model.groups = historyDataKeys.compactMap { key in
      let matches = (historyData[key] ?? []).compactMap { entry -> HistoryRow? in
        if !query.isEmpty {
          let text = searchOption == .filename ? entry.name : entry.url.path
          guard text.localizedStandardContains(query) else { return nil }
        }
        return HistoryRow(entry: entry, state: rowStates[ObjectIdentifier(entry)]!,
                          time: getTimeString(from: entry))
      }
      return matches.isEmpty ? nil : HistoryGroup(id: key, entries: matches)
    }
    model.expanded = Set(model.groups.map(\.id))
    model.selection = []
  }

  private func prepareData(fromHistory historyList: [PlaybackHistory]? = nil) {
    // reconstruct data
    historyData.removeAll()
    historyDataKeys.removeAll()

    let historyList = historyList ?? []

    for entry in historyList {
      addToData(entry, forKey: getKey[groupBy]!(entry))
    }

    switch groupBy {
    case .lastPlayed:
      let latest = historyData.mapValues { $0.lazy.map(\.addedDate).max() ?? .distantPast }
      historyDataKeys.sort { latest[$0]! > latest[$1]! }
    case .fileLocation:
      historyDataKeys.sort { $0.localizedStandardCompare($1) == .orderedAscending }
    }

  }

  private func addToData(_ entry: PlaybackHistory, forKey key: String) {
    if historyData[key] == nil {
      historyData[key] = []
      historyDataKeys.append(key)
    }
    historyData[key]!.append(entry)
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

  private func getTimeString(from entry: PlaybackHistory) -> String {
    (groupBy == .lastPlayed ? Self.shortTimeFormatter : Self.longTimeFormatter).string(from: entry.addedDate)
  }

  // MARK: - Searching

  @objc func searchFieldAction(_ sender: NSSearchField) {
    filterRows()
  }

  private func entries(for ids: Set<String>) -> [PlaybackHistory] {
    model.rows(for: ids).map(\.entry)
  }

  private func availableEntries(for ids: Set<String>) -> [PlaybackHistory] {
    model.rows(for: ids, availableOnly: true).map(\.entry)
  }

  private func play(ids: Set<String>, newWindow: Bool) {
    let urls = availableEntries(for: ids).map(\.url)
    guard !urls.isEmpty else { return }
    if newWindow {
      PlayerCore.newPlayerCore.openURLsAsync(urls, shouldAutoLoad: false)
    } else {
      PlayerCore.active.openURLsAsync(urls, shouldAutoLoad: false)
    }
  }

  private func open(ids: Set<String>) {
    guard let entry = availableEntries(for: ids).first else { return }
    PlayerCore.activeOrNew.openURL(entry.url)
  }

  private func reveal(ids: Set<String>) {
    let urls = availableEntries(for: ids).map(\.url)
    guard !urls.isEmpty else { return }
    NSWorkspace.shared.activateFileViewerSelecting(urls)
  }

  private func remove(ids: Set<String>) {
    let selected = entries(for: ids)
    if !selected.isEmpty { removeAfterConfirmation(selected) }
  }

  private func trash(ids: Set<String>) {
    let selected = availableEntries(for: ids)
    if !selected.isEmpty { removeFileAfterConfirmation(selected) }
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
    prepareData(fromHistory: resolvedEntries)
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

private struct HistoryRow: Identifiable {
  let entry: PlaybackHistory
  let state: HistoryWindowController.RowState
  let time: String
  var id: String { "entry:" + entry.mpvMd5 }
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
  @Published var groups: [HistoryGroup] = []
  @Published var expanded: Set<String> = []
  @Published var selection: Set<String> = []
  @Published var groupBy = 0
  var hasCollapsedGroup: Bool { expanded.count < groups.count }
  var hasExpandedGroup: Bool { !expanded.isEmpty }

  func setExpanded(_ shouldExpand: Bool) {
    expanded = shouldExpand ? Set(groups.map(\.id)) : []
    if !shouldExpand { selection = [] }
  }

  func rows(for ids: Set<String>, availableOnly: Bool = false) -> [HistoryRow] {
    groups.flatMap(\.entries).filter { ids.contains($0.id) && (!availableOnly || $0.state.exists) }
  }

  var items: [HistoryTableItem] {
    groups.flatMap { group in
      var result = [HistoryTableItem(id: "group:" + group.id, group: group, row: nil)]
      if expanded.contains(group.id) {
        result += group.entries.map { HistoryTableItem(id: $0.id, group: nil, row: $0) }
      }
      return result
    }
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
  let play: (Set<String>) -> Void
  let open: (Set<String>) -> Void
  let search: () -> Void
  let playNew: (Set<String>) -> Void
  let reveal: (Set<String>) -> Void
  let remove: (Set<String>) -> Void
  let trash: (Set<String>) -> Void

  var body: some View {
    Table(model.items, selection: $model.selection) {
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
        } else if let row = item.row {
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
          .foregroundStyle(row.state.exists ? Color.primary : Color.secondary)
        }
      }.width(min: 200, ideal: 400)
      TableColumn(NSLocalizedString("history_window.col.progress", comment: "Progress")) { item in
        if let row = item.row, let progress = row.state.progress,
           let ratio = progress / row.entry.duration, ratio.isFinite, row.state.exists {
          HStack {
            ProgressView(value: min(max(ratio, 0), 1)).controlSize(.mini)
            Text(progress.stringRepresentation).monospacedDigit()
          }
        }
      }.width(min: 110, ideal: 140)
      TableColumn(NSLocalizedString("history_window.col.played_at", comment: "Played at")) { item in
        if let row = item.row { Text(row.time).monospaced().foregroundStyle(.secondary) }
      }.width(min: 60, ideal: 145)
    }
    .contextMenu(forSelectionType: String.self) { ids in
      let entries = model.rows(for: ids)
      let available = entries.contains { $0.state.exists }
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
