#!/usr/bin/env python3
"""Verify welcome window fitting and render its recent rows offscreen."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'yina/InitialWindowController.swift').read_text()
start = source.index('private struct WelcomeRecentScrollGeometry: Equatable {')
view_start = source.index('private struct WelcomeRecentsView: View', start)
end = source.index('\n}\n', view_start) + 3
recent_list = source[start:end]
checks = r'''
enum SharedShowLAN {
  struct Room {
    let id: UUID
    let title: String
    let hostName: String
    let paused: Bool
    let position: Double
  }
}
func height(_ content: CGFloat, _ offset: CGFloat) -> CGFloat {
  WelcomeRecentScrollGeometry(offset: offset, contentHeight: content)
    .windowHeight(minimum: 208, maximum: 560)
}
// Scrolling a long list must not shrink its viewport while more content remains.
precondition(height(752, 0) == 560)
precondition(height(752, 100) == 560)
precondition(height(752, 250) == 502)
// Reaching the end retains bottom padding (included in the measured content extent).
precondition(height(56 + 10 * 34 + 16, 34) == 378)
precondition(height(752, 700) == 208)
precondition(height(300, -50) == 300)
precondition(height(752, 0) == height(752, -20))
precondition(!WelcomeRecentScrollGeometry(offset: .infinity, contentHeight: 752).isValid)
precondition(!WelcomeRecentScrollGeometry(offset: 0, contentHeight: .nan).isValid)
print("PASS: full remaining content, cap, minimum, bottom inset, and rubberband offsets")

@MainActor func checkRecentRows() {
  let app = NSApplication.shared
  app.setActivationPolicy(.prohibited)
  let model = WelcomeRecentsModel()
  let id = UUID()
  func room(position: Double, paused: Bool = false) -> SharedShowLAN.Room {
    .init(id: id, title: "Test", hostName: "Host", paused: paused, position: position)
  }
  precondition(model.updateRooms([room(position: 0)]))
  precondition(!model.updateRooms([room(position: 1)]))
  precondition(model.updateRooms([room(position: 1, paused: true)]))
  precondition(model.updateRooms([]))
  model.topInset = 56
  let host = NSHostingView(rootView: WelcomeRecentsView(model: model))
  let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 208),
                        styleMask: [.borderless], backing: .buffered, defer: false)
  window.contentView = host
  func table(in view: NSView) -> NSTableView? {
    if let table = view as? NSTableView { return table }
    return view.subviews.lazy.compactMap { table(in: $0) }.first
  }
  for count in [0, 4, 20] {
    model.items = (0..<count).map {
      WelcomeRecentItem(id: String($0), title: "Recent " + String($0),
                        icon: NSImage(size: .init(width: 16, height: 16)), available: true)
    }
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    guard let list = table(in: host), list.numberOfRows == count + 1 else {
      fatalError("Recent-list fixture did not render the expected rows")
    }
    precondition(list.rect(ofRow: 0).height == 56, "Header bounds: \(list.rect(ofRow: 0))")
    if count == 4 {
      for row in 1...4 { precondition(list.rect(ofRow: row).height == 34, "Recent row bounds: \(list.rect(ofRow: row))") }
    }
    if count == 20 {
      let scroll = list.enclosingScrollView!
      let first = list.rect(ofRow: 1)
      precondition(first.minY - scroll.documentVisibleRect.minY >= 56, "Initial row: \(first), viewport: \(scroll.documentVisibleRect)")
      list.scrollRowToVisible(15)
      precondition(first.maxY < scroll.documentVisibleRect.minY)
    }
  }
  precondition(!window.isVisible)
  print("PASS: 34-point recent rows start below the shelf and scroll through the header")
}
MainActor.assumeIsolated { checkRecentRows() }
'''
with tempfile.TemporaryDirectory(prefix='yina-list-height-') as folder:
    folder = Path(folder)
    swift, binary = folder / 'main.swift', folder / 'smoke'
    swift.write_text('import SwiftUI\n' + recent_list + checks)
    cache = os.environ.get('SWIFT_MODULE_CACHE_PATH', str(folder / 'modules'))
    subprocess.run(['xcrun', 'swiftc', '-module-cache-path', cache,
                    str(swift), '-o', str(binary)], check=True)
    result = subprocess.run([str(binary)], capture_output=True, text=True)
    if result.returncode:
        raise AssertionError(result.stderr)
    print(result.stdout, end='')
    if 'Negative values for setRowHeight:' in result.stderr:
        raise AssertionError(result.stderr)
