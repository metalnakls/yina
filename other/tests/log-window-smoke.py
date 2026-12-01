#!/usr/bin/env python3
"""Exercise the production log viewer model and native SwiftUI table offscreen."""
from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parents[2]
source = (root / 'yina/LogWindowController.swift').read_text()
stubs = r'''
import AppKit
@propertyWrapper struct Atomic<T> {
 var wrappedValue: T
 var projectedValue: Self { self }
 func withLock<R>(_ block: (inout T) -> R) -> R { var value = wrappedValue; return block(&value) }
}
class Logger {
 class Log: NSObject {
  let subsystem: String, message: String, date: String, logString: String
  let level: Level
  init(_ subsystem: String, _ level: Level, _ message: String) {
   self.subsystem = subsystem; self.level = level; self.message = message
   date = "12:00"; logString = "\(subsystem):\(message)\n"
  }
 }
 class Subsystem { let rawValue: String; init(_ name: String) { rawValue = name } }
 enum Level: Int, CaseIterable, Comparable, CustomStringConvertible {
  case debug, warning, error
  static var preferred: Level = .debug
  static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
  var color: NSColor { .red }
  var description: String { String(rawValue) }
 }
 @Atomic static var subsystems = [Subsystem("core"), Subsystem("network")]
 @Atomic static var buffer: [Log] = []
 static let maximumLogCount = 100
 static let enabled = false
 static func exportLog(to: URL) throws {}
}
extension Notification.Name { static let yinaLogAppended = Notification.Name("fixture") }
class CommonWindow: NSWindow {
 convenience init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer: Bool, usesUnifiedToolbar: Bool) {
  self.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: `defer`)
 }
}
enum Utility {
 static func quickSavePanel(title: String, filename: String, sheetWindow: NSWindow?, completion: @escaping (URL) -> Void) {}
 static func showAlert(_ key: String, arguments: [String]) {}
}
'''
test = r'''
@main enum Test {
 @MainActor static func main() {
  _ = NSApplication.shared
  let model = LogViewerModel()
  let a = Logger.Log("core", .debug, "Started"), b = Logger.Log("network", .warning, "Connection Lost"), c = Logger.Log("network", .error, "Retry")
  model.append([a, b, c])
  model.level = .warning
  precondition(model.rows.map(\.id) == [ObjectIdentifier(b), ObjectIdentifier(c)])
  model.search = "CONNECTION"
  precondition(model.rows.map(\.id) == [ObjectIdentifier(b)])
  model.subsystems = ["core"]
  precondition(model.rows.isEmpty)
  model.subsystems = ["network"]; model.search = ""
  model.selection = [ObjectIdentifier(b), ObjectIdentifier(c)]
  let pasteboard = NSPasteboard(name: NSPasteboard.Name("yina.log.fixture.\(UUID())"))
  model.copySelection(to: pasteboard)
  precondition(pasteboard.string(forType: .string) == b.logString + c.logString)
  pasteboard.releaseGlobally()
  precondition(model.output(filtered: true) == b.logString + c.logString)
  precondition(model.output(filtered: false) == a.logString + b.logString + c.logString)
  model.subsystems = []; model.level = .debug
  model.append((0..<120).map { Logger.Log("core", .debug, "Entry \($0)") })
  precondition(model.rows.count == Logger.maximumLogCount)
  let host = NSHostingView(rootView: LogViewer(model: model))
  host.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
  let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
  window.contentView = host
  host.layoutSubtreeIfNeeded()
  func find<T: NSView>(_ view: NSView, _: T.Type) -> T? {
   if let result = view as? T { return result }
   for child in view.subviews { if let result = find(child, T.self) { return result } }
   return nil
  }
  func tick() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)); host.layoutSubtreeIfNeeded() }
  tick()
  guard let scroll = find(host, NSScrollView.self), let table = find(host, NSTableView.self) else { fatalError("table not mounted") }
  precondition(scroll.documentVisibleRect.height > 0 && table.numberOfRows == 100, "expected a nonzero viewport with all rows")
  precondition(table.tableColumns.count == 4)
  let column = table.tableColumns[2]
  precondition(column.resizingMask.contains(.userResizingMask), "column must support user resizing")
  column.width = column.minWidth + 10
  precondition(abs(column.width - (column.minWidth + 10)) < 0.1, "column must resize")
  model.follow(); tick()
  precondition(scroll.documentVisibleRect.maxY >= table.rect(ofRow: table.numberOfRows - 1).maxY - 2, "follow did not reach tail")
  NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
  tick(); precondition(model.following, "following must stay enabled at the last row")
  scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
  NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
  tick(); precondition(!model.following, "manual scrolling must stop following")
  precondition(!window.isVisible)
  print("PASS: real log filters, multi-copy, bounded output, table resize and follow in a nonzero offscreen viewport")
 }
}
'''
with tempfile.TemporaryDirectory(prefix='yina-log-test-', dir='/private/tmp') as directory:
    subprocess.run(['tmutil', 'addexclusion', directory], check=True)
    subprocess.run(['tmutil', 'isexcluded', directory], check=True)
    path = Path(directory) / 'fixture.swift'
    path.write_text(stubs + source + test)
    binary = Path(directory) / 'fixture'
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-module-cache-path', str(Path(directory) / 'modules'), str(path), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=15)
