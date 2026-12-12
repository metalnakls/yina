#!/usr/bin/env python3
"""Exercise the production History table model with isolated fixtures and no windows."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "yina/HistoryWindowController.swift").read_text()
model = source

fixture = r'''
import Cocoa
import SwiftUI
import UniformTypeIdentifiers
final class VideoTime {
  let stringRepresentation = "0:12"
  static func / (lhs: VideoTime, rhs: Double) -> Double? { 0.5 }
}
final class PlaybackHistory {
  let mpvMd5: String
  let duration: Double = 60
  let addedDate: Date
  var url: URL
  var name: String { url.lastPathComponent }
  var title: String? { "Fixture " + mpvMd5 }
  var mpvProgress: VideoTime? { VideoTime() }
  static let unblock = DispatchSemaphore(value: 0)
  static let entered = DispatchSemaphore(value: 0)
  static let counter = NSLock()
  static var reads: [String: Int] = [:]
  init(_ id: String, day: Int = 0) {
    mpvMd5 = id
    url = URL(string: "https://fixture.invalid/" + id + ".mp4")!
    addedDate = Date(timeIntervalSince1970: 1700000000 - Double(day * 86400))
  }
  func detachedCopy() -> PlaybackHistory {
    let copy = PlaybackHistory(mpvMd5, day: Int((1700000000 - addedDate.timeIntervalSince1970) / 86400))
    copy.url = url
    return copy
  }
  func resolvedURL() -> URL {
    precondition(!Thread.isMainThread)
    Self.counter.withLock { Self.reads[mpvMd5, default: 0] += 1 }
    if mpvMd5.hasPrefix("blocked") {
      Self.entered.signal()
      _ = Self.unblock.wait(timeout: .now() + 10)
    }
    if mpvMd5 == "old" { url = URL(string: "https://moved.invalid/new-name.mp4")! }
    if mpvMd5 == "missing" { url = URL(fileURLWithPath: "/nonexistent/yina-missing-test-file.mp4") }
    return url
  }
}
@propertyWrapper final class Atomic<Value> {
  private let lock = NSLock()
  private var value: Value
  init(wrappedValue: Value) { value = wrappedValue }
  var projectedValue: Atomic<Value> { self }
  var wrappedValue: Value {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
  func withLock<T>(_ block: (inout Value) -> T) -> T { lock.withLock { block(&value) } }
}
final class HistoryController {
  static let shared = HistoryController()
  @Atomic var history: [PlaybackHistory] = []
  func remove(_ entries: [PlaybackHistory]) { fatalError() }
  func removeAll() { fatalError() }
}
final class PlayerCore {
  static var nonIdle: [PlayerCore] = []
  static let active = PlayerCore(), activeOrNew = PlayerCore(), newPlayerCore = PlayerCore()
  func openURLsAsync(_ urls: [URL], shouldAutoLoad: Bool = true, history: [PlaybackHistory]) { fatalError() }
  func openURL(_ url: URL) { fatalError() }
}
enum AppEnvironment { static let isCleanStart = true }
enum Utility {
  static func quickAskPanel(_ text: String, sheetWindow: NSWindow?, perform: (NSApplication.ModalResponse) -> Void) { fatalError() }
}
extension NSImage { static func sf(_ name: String) -> NSImage? { nil } }
extension NSMenu {
  func addItem(withTitle title: String, action: Selector?) {
    addItem(withTitle: title, action: action, keyEquivalent: "")
  }
}
extension Notification.Name { static let yinaHistoryUpdated = Notification.Name("fixture") }
class CommonWindow: NSWindow {
  convenience init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType,
                   defer flag: Bool, usesUnifiedToolbar: Bool) {
    self.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
  }
}
'''
test = r'''
extension HistoryWindowController {
  @MainActor static func checkLoading() {
    func wait(_ message: String, until condition: () -> Bool) {
      let deadline = Date(timeIntervalSinceNow: 10)
      while !condition() && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
      precondition(condition(), message)
    }
    let controller = HistoryWindowController()
    let history = HistoryController.shared
    let fixtures = (0..<2654).map { PlaybackHistory("clip\($0)", day: $0 / 4) }
    history.history = fixtures
    controller.reloadData()
    wait("Archive was not published") { controller.rows.count == fixtures.count }
    let start = ProcessInfo.processInfo.systemUptime
    controller.prepareData()
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    precondition(controller.groups.count == 664)
    for group in controller.groups {
      let day = group.entries[0].entry.addedDate
      precondition(group.id == DateFormatter.localizedString(from: day, dateStyle: .medium, timeStyle: .none))
    }
    print("Grouped 2654 history entries in \(elapsed * 1000) ms")
    let host = controller.window!.contentView!
    host.layoutSubtreeIfNeeded()
    func table(in view: NSView) -> NSTableView? {
      if let table = view as? NSTableView { return table }
      for child in view.subviews { if let result = table(in: child) { return result } }
      return nil
    }
    wait("The initial page did not expand to the full history") {
      table(in: host)?.numberOfRows == controller.groups.count + fixtures.count
    }
    wait("Visible rows did not resolve") { controller.rows.first?.state != nil }
    let reads = PlaybackHistory.counter.withLock { PlaybackHistory.reads.count }
    precondition(reads < 100, "Opening History scanned \(reads) files outside the viewport")
    print("Initial file probes: \(reads)")
    history.history = [PlaybackHistory("blocked"), PlaybackHistory("normal"), PlaybackHistory("missing"), PlaybackHistory("old")]
    controller.reloadData()
    wait("Blocked metadata prevented publication") { controller.rows.count == 4 }
    let rows = controller.rows
    controller.resolve(rows[0])
    precondition(PlaybackHistory.entered.wait(timeout: .now() + 2) == .success)
    var selected: [String]?
    controller.withAvailableEntries([rows[1].id, rows[2].id]) { selected = $0.map(\.mpvMd5) }
    wait("Pending selection never resolved") { selected != nil }
    precondition(selected == ["normal"] && rows[0].state == nil && rows[1].state?.progress != nil)
    controller.searchToolbarItem = NSSearchToolbarItem(itemIdentifier: .init("test"))
    controller.searchToolbarItem!.searchField.stringValue = "new-name"
    controller.filterRows()
    PlaybackHistory.unblock.signal()
    wait("A renamed file did not match search") { controller.model.groups.first?.entries.first?.id == rows[3].id }
    precondition(history.history.last!.name == "old.mp4", "Resolved a shared archive entry in place")
    controller.searchToolbarItem!.searchField.stringValue = ""
    controller.setGroupBy(1)
    precondition(controller.model.groups.contains { $0.id == "moved.invalid" })
    for _ in 0..<5 { controller.filterRows() }
    precondition(PlaybackHistory.counter.withLock { PlaybackHistory.reads["old"] } == 1)
    controller.setGroupBy(0)
    history.history = [PlaybackHistory("blocked2")]
    controller.reloadData()
    wait("New snapshot missing") { controller.rows.first?.entry.mpvMd5 == "blocked2" }
    let obsolete = controller.rows[0]
    controller.withAvailableEntries([obsolete.id]) { _ in fatalError("A stale selection ran") }
    precondition(PlaybackHistory.entered.wait(timeout: .now() + 2) == .success)
    history.history = [PlaybackHistory("replacement")]
    controller.reloadData()
    wait("Previous I/O held up a new snapshot") { controller.rows.first?.entry.mpvMd5 == "replacement" }
    PlaybackHistory.unblock.signal()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    precondition(obsolete.state == nil && !controller.window!.isVisible)
    controller.cancelLoading()
    print("PASS: lazy History, blocked file, selection, rename, filtering, stale work cancellation")
  }
}
@main enum HistoryTableSmoke {
  @MainActor static func main() {
    func row(_ id: String, _ exists: Bool) -> HistoryRow {
      let row = HistoryRow.snapshot([PlaybackHistory(id)], generation: 0)[0]
      row.state = .init(exists: exists, progress: nil)
      return row
    }
    let present = row("present", true), missing = row("missing", false), other = row("other", true)
    let model = HistoryTableModel()
    model.groups = [HistoryGroup(id: "today", entries: [present, missing]),
                    HistoryGroup(id: "yesterday", entries: [other])]
    model.expanded = ["today", "yesterday"]
    precondition(model.items.map(\.id) == ["group:today", present.id, missing.id, "group:yesterday", other.id])
    model.expanded.remove("today")
    precondition(model.items.map(\.id) == ["group:today", "group:yesterday", other.id])
    let selection: Set<String> = [present.id, missing.id, "group:yesterday"]
    precondition(model.rows(for: selection).map(\.id) == [present.id, missing.id])
    precondition(model.rows(for: selection).filter { $0.state?.exists == true }.map(\.id) == [present.id])
    precondition(model.rows(for: ["group:today"]).isEmpty)
    model.selection = [other.id]
    model.setExpanded(false)
    precondition(model.expanded.isEmpty && model.selection.isEmpty && model.hasCollapsedGroup)
    model.setExpanded(true)
    precondition(model.expanded == ["today", "yesterday"] && model.hasExpandedGroup)
    NSApplication.shared.setActivationPolicy(.prohibited)
    HistoryWindowController.checkLoading()
    model.expanded = ["today", "yesterday"]
    let host = NSHostingView(rootView: HistoryTableView(model: model, load: { _ in }, unload: { _ in }, play: { _ in }, open: { _ in },
      search: {}, playNew: { _ in }, reveal: { _ in }, remove: { _ in }, trash: { _ in }))
    host.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    func find<T: NSView>(_ view: NSView, _: T.Type) -> T? {
      if let result = view as? T { return result }
      for child in view.subviews { if let result = find(child, T.self) { return result } }
      return nil
    }
    func tick() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)); host.layoutSubtreeIfNeeded() }
    tick()
    guard let table = find(host, NSTableView.self), let scroll = find(host, NSScrollView.self) else { fatalError("table not mounted") }
    precondition(scroll.documentVisibleRect.height > 0 && table.numberOfRows == 5)
    precondition(table.tableColumns.count == 3 && !window.isVisible)
    let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: bitmap)
    precondition(bitmap.pixelsHigh > 0 && bitmap.pixelsWide > 0)
    model.expanded.remove("today"); tick()
    precondition(table.numberOfRows == 3)
    let controls = NSHostingView(rootView: HStack {
      HistoryGroupingControl(model: model) { _ in }
      HistoryExpansionControl(model: model) { _ in }
      HistoryClearControl { }
    })
    controls.frame = NSRect(x: 0, y: 0, width: 400, height: 40)
    window.contentView = controls
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    controls.layoutSubtreeIfNeeded()
    let controlsBitmap = controls.bitmapImageRepForCachingDisplay(in: controls.bounds)!
    controls.cacheDisplay(in: controls.bounds, to: controlsBitmap)
    precondition(controlsBitmap.pixelsHigh > 0 && controlsBitmap.pixelsWide > 0 && !window.isVisible)
    print("PASS: grouped History table and controls rendered in nonzero offscreen viewports")
  }
}
'''
with tempfile.TemporaryDirectory(prefix="yina-history-test-", dir="/private/tmp") as directory:
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    path = Path(directory) / "fixture.swift"
    binary = Path(directory) / "fixture"
    path.write_text(fixture + model + test)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path",
                    os.environ.get("SWIFT_MODULE_CACHE_PATH", str(Path(directory) / "modules")), str(path), "-o", str(binary)], check=True)
    result = subprocess.run([str(binary)], stderr=subprocess.PIPE, text=True, timeout=90)
    if result.stderr:
        print(result.stderr)
    result.check_returncode()
    assert "reentrant operation in its NSTableView delegate" not in result.stderr
