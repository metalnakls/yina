#!/usr/bin/env python3
"""Show the latest episode and accept a click before volume validation."""
from pathlib import Path
import os
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
source = (repo / "yina/InitialWindowController.swift").read_text()
start = source.index("  @objc private func openShowFolderCard(")
end = source.index("  private func openMedia(", start)
actions = source[start:end].replace("@objc private func openShowFolderCard", "func openShowFolderCard")
models = (repo / "yina/ShowFolder.swift").read_text()
models = models[models.index("struct ShowFolderHistoryItem"):models.index("enum ShowFolderSnapshotStore")]
assert "displayShowFolders(cachedCards" not in source
assert source.index("self.publishShelf(early") < source.index("let historyItems = items(true)")
fixture = "import Foundation\n" + models + """
struct Identifier { let rawValue: String }
struct NSButton { let identifier: Identifier? }
struct Shelf { var commandClick = false }
final class Coordinator { var currentGeneration = 1 }
final class Player { func beginMediaPreparation(_ url: URL) -> UInt64 { 1 } }
struct Entry {
  let url: URL
  func detachedCopy() -> Entry { self }
  func resolvedURL() -> URL { url }
}
final class Welcome {
  var showFolderShelf = Shelf()
  var opensCardDirectly = false
  func playerForOpen() -> Player { Player() }
  var pendingMediaPreparationToken: UInt64?
  let coordinator = Coordinator()
  var showFolderGeneration = 0
  var pendingShowFolderResume: String?
  var episodeHistory = [URL: Entry]()
  var showFolders = [ShowFolder]()
  var opened: [URL] = []
  func openMedia(_ url: URL) { opened.append(episodeHistory[url]?.resolvedURL() ?? url) }
// ACTIONS
}
let now = Date()
func episode(_ name: String, _ age: Double) -> ShowFolderHistoryItem {
  let url = URL(string: "file:///Volumes/fixture/show/" + name + ".mkv")!
  return ShowFolderHistoryItem(url: url, lastPlayedAt: now.addingTimeInterval(-age),
                               position: 120 + age, duration: 1800, thumbnailCacheName: name)
}
let old = episode("S08E07", 60)
let latest = episode("S08E10", 0)
let identity = "/Volumes/fixture/show"
let cached = ShowFolder.make(from: [old], folderPaths: [identity], volumeRootPaths: [])
let welcome = Welcome()
let card = NSButton(identifier: Identifier(rawValue: identity))
welcome.showFolders = cached
welcome.showFolderShelf.commandClick = true
welcome.openShowFolderCard(card)
precondition(welcome.opened.isEmpty && welcome.pendingShowFolderResume == identity)
welcome.showFolderShelf.commandClick = false
precondition(welcome.opensCardDirectly)
let history = [latest, old]
let first = ShowFolder.restoredCards(cached, history: history, dismissals: [:])
precondition(first.count == 1 && first[0].secondaryTitle == "S08E10")
precondition(first[0].episodeCaption == ("S08E10", ""))
let titled = episode("S08E10%20%E2%80%94%20Night%20Drive", 0)
let named = ShowFolder.restoredCards(cached, history: [titled], dismissals: [:])
precondition(named.first?.episodeCaption.number == "S08E10")
precondition(named.first?.episodeCaption.title == "Night Drive")
precondition(named.first?.resumeURL == titled.url)
precondition(first[0].position == 120 && first[0].thumbnailCacheName == "S08E10")
precondition(ShowFolder.restoredCards(cached, history: [], dismissals: [:]).isEmpty)
precondition(ShowFolder.restoredCards(cached, history: history, dismissals: [identity: now]).isEmpty)
welcome.showFolders = first
welcome.showFolderGeneration = welcome.coordinator.currentGeneration
welcome.openShowFolderCard(card)
precondition(!welcome.opensCardDirectly)
precondition(welcome.opened == [latest.url])
let moved = URL(string: "file:///Volumes/fixture/show/renamed.mkv")!
welcome.episodeHistory[latest.url] = Entry(url: moved)
welcome.openShowFolderCard(card)
precondition(welcome.opened.last == moved)
print("PASS: first card, progress, thumbnail and click use current history before folder validation")
""".replace("// ACTIONS", actions)
with tempfile.TemporaryDirectory(prefix="yina-welcome-episode-") as directory:
    path = Path(directory)
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    script = path / "main.swift"
    script.write_text(fixture)
    subprocess.run(["xcrun", "swift", "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", str(path / "modules")), str(script)], check=True)
