#!/usr/bin/env python3
"""A click on a restored card must wait for the current episode."""
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
source = (repo / "yina/InitialWindowController.swift").read_text()
start = source.index("  @objc private func openShowFolderCard(")
end = source.index("  private func openMedia(", start)
actions = source[start:end].replace("@objc private func openShowFolderCard", "func openShowFolderCard")
fixture = """
struct Identifier { let rawValue: String }
struct NSButton { let identifier: Identifier? }
struct Episode { let identityPath: String; let resumeURL: String }
final class Coordinator { var currentGeneration = 1 }
final class Player { func beginMediaPreparation(_ url: String) -> UInt64 { 1 } }
final class Welcome {
  let player: Player? = Player()
  var pendingMediaPreparationToken: UInt64?
  let coordinator = Coordinator()
  var showFolderGeneration = 0
  var pendingShowFolderResume: String?
  var showFolders = [Episode(identityPath: "show", resumeURL: "S08E07")]
  var opened: [String] = []
  func openMedia(_ url: String) { opened.append(url) }
// ACTIONS
}
let welcome = Welcome()
let card = NSButton(identifier: Identifier(rawValue: "show"))
welcome.openShowFolderCard(card)
precondition(welcome.opened.isEmpty, "Opened the stale snapshot episode")
precondition(welcome.pendingShowFolderResume == "show" && welcome.pendingMediaPreparationToken != nil)
welcome.showFolders = [Episode(identityPath: "show", resumeURL: "S08E10")]
welcome.showFolderGeneration = welcome.coordinator.currentGeneration
welcome.openShowFolderCard(card)
precondition(welcome.opened == ["S08E10"])
print("PASS: a restored welcome card waits for the current episode")
""".replace("// ACTIONS", actions)
with tempfile.TemporaryDirectory(prefix="yina-welcome-episode-") as directory:
    path = Path(directory)
    script = path / "main.swift"
    script.write_text(fixture)
    subprocess.run(["xcrun", "swift", "-module-cache-path", str(path / "modules"), str(script)], check=True)
