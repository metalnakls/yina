#!/usr/bin/env python3
"""Exercise the production History table model with isolated fixtures and no windows."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "yina/HistoryWindowController.swift").read_text()
model = source[source.index("private struct HistoryRow:"):]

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
  var url: URL { URL(fileURLWithPath: "/tmp/" + mpvMd5 + ".mp4") }
  var title: String? { "Fixture " + mpvMd5 }
  var name: String { url.lastPathComponent }
  init(_ id: String) { mpvMd5 = id }
}
class PlayerCore { static var nonIdle: [PlayerCore] = [] }
class HistoryWindowController {
  struct RowState { let exists: Bool; let progress: VideoTime? }
}
'''
test = r'''
@main enum HistoryTableSmoke {
  @MainActor static func main() {
    func row(_ id: String, _ exists: Bool) -> HistoryRow {
      HistoryRow(entry: PlaybackHistory(id), state: .init(exists: exists, progress: nil), time: "")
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
    precondition(model.rows(for: selection, availableOnly: true).map(\.id) == [present.id])
    precondition(model.rows(for: ["group:today"]).isEmpty)
    model.selection = [other.id]
    model.setExpanded(false)
    precondition(model.expanded.isEmpty && model.selection.isEmpty && model.hasCollapsedGroup)
    model.setExpanded(true)
    precondition(model.expanded == ["today", "yesterday"] && model.hasExpandedGroup)
    _ = NSApplication.shared
    model.expanded = ["today", "yesterday"]
    let host = NSHostingView(rootView: HistoryTableView(model: model, play: { _ in }, open: { _ in },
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
                    str(Path(directory) / "modules"), str(path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
