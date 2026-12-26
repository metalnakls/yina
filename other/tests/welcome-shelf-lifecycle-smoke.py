#!/usr/bin/env python3
"""Late visibility events cannot restart a closed or empty Metal surface."""
from pathlib import Path
import subprocess
import tempfile
repo=Path(__file__).resolve().parents[2]
s=(repo/'yina/InitialWindowController.swift').read_text()
a=s.index('  @objc private func updateShelfWindowVisibility() {')
method=s[a:s.index('\n  }',a)+4].replace('@objc ', '')
fixture='''
import Cocoa
final class Window {
 var isVisible = true
 var occlusionState: NSWindow.OcclusionState = [.visible]
}
final class Shelf {
 var active = false
 var hasDepartures = false
 func setPresented(_ visible: Bool) { active = visible }
}
final class Welcome {
 var window: Window? = Window()
 let showFolderShelf = Shelf()
 var showFolders = ["Generated show"]
 var isShowingWelcome = false
 func refresh() -> Bool {
   updateShelfWindowVisibility()
   return showFolderShelf.active
 }
 // METHOD
}
@main struct ShelfTest {
 static func main() {
  let welcome = Welcome()
  precondition(!welcome.refresh()) // AppKit may still report visible during close.
  welcome.isShowingWelcome = true
  precondition(welcome.refresh())
  welcome.window?.occlusionState = []
  precondition(!welcome.refresh())
  welcome.window?.occlusionState = [.visible]
  precondition(welcome.refresh())
  welcome.window?.isVisible = false
  precondition(!welcome.refresh())
  welcome.window?.isVisible = true
  welcome.showFolders = []
  welcome.showFolderShelf.hasDepartures = true
  precondition(welcome.refresh()) // Finish the last card's exit before hiding the surface.
  welcome.showFolderShelf.hasDepartures = false
  precondition(!welcome.refresh())
  print("PASS: closing, occlusion and an empty carousel stop presentation")
 }
}
'''.replace('// METHOD',method)
with tempfile.TemporaryDirectory(prefix='yina-shelf-lifecycle-') as d:
 p=Path(d); (p/'test.swift').write_text(fixture)
 subprocess.run(['xcrun','swiftc','-parse-as-library','-module-cache-path','/private/tmp/yina-event-module-cache',str(p/'test.swift'),'-o',str(p/'test')],check=True)
 subprocess.run([str(p/'test')],check=True,timeout=10)
