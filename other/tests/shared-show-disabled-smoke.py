#!/usr/bin/env python3
"""Verify disabled entry points and actual session/transport guards without advertising a service."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
player = (root / "yina/PlayerCore.swift").read_text()
lan = (root / "yina/SharedShowLAN.swift").read_text()
app = (root / "yina/AppDelegate.swift").read_text()
welcome = (root / "yina/InitialWindowController.swift").read_text()
fixture = (root / "other/tests/shared-show-lan-smoke.swift").read_text()
stubs = fixture[fixture.index("struct ShowFolder"):fixture.index("@MainActor final class PlayerCore")]
session = player[player.index("  @MainActor lazy var sharedShow:"):player.index("  func sharedPlaybackControlChanged(")]
assert "if AppEnvironment.sharedShowEnabled {\n      MainActor.assumeIsolated { SharedShowLAN.shared.startDiscovery()" in app
assert 'if AppEnvironment.sharedShowEnabled {\n      menus.menu("sharedShowMenu").delegate' in app
assert "if AppEnvironment.sharedShowEnabled {\n      joiningRoomID = nil" in welcome
assert "guard AppEnvironment.sharedShowEnabled, browser == nil" in lan
assert "guard AppEnvironment.sharedShowEnabled, state.isValid" in lan
assert "guard AppEnvironment.sharedShowEnabled, let session = player.sharedShow" in lan
assert "if AppEnvironment.sharedShowEnabled && name == MPVProperty.timePos" in (root / "yina/MPVController.swift").read_text()

# Only the fake session is available. A disabled factory must never initialize it.
test = r'''
@MainActor final class PlayerCore {
  // SESSION
}
extension SharedShowSession {
  convenience init(player: PlayerCore) { fatalError("Disabled player created a session") }
}
extension SharedShowLAN {
  func assertIdle() {
    precondition(browser == nil && listener == nil && client == nil && hostSession == nil)
    precondition(sweepTimer == nil && pingTimer == nil && clientControlTimer == nil && wakeObserver == nil)
    precondition(rooms.isEmpty)
  }
}
@main struct SharedShowDisabled {
  @MainActor static func main() {
    precondition(!AppEnvironment.sharedShowEnabled)
    let player = PlayerCore()
    precondition(player.sharedShow == nil)
    let transport = SharedShowLAN.shared
    transport.assertIdle()
    transport.startDiscovery()
    let state = SharedShowLAN.State(roomID: UUID(), showID: UUID(), hostName: "Fixture", title: "Test",
        relativePath: "test.mkv", position: 4, duration: 30, paused: false, rate: 1,
        revision: 1, emittedAt: Date(), awaitingNextEpisode: false)
    precondition(state.isValid)
    transport.host(session: SharedShowSession(), state: state)
    let room = SharedShowLAN.Room(id: state.roomID, showID: state.showID, hostName: state.hostName,
      title: state.title, relativePath: state.relativePath, position: state.position, duration: state.duration,
      paused: state.paused, rate: state.rate)
    precondition(!transport.join(room, player: player))
    transport.assertIdle()
    print("PASS: no player session, discovery, listener, join, wake observer or room timers")
  }
}
'''.replace("// SESSION", session)
with tempfile.TemporaryDirectory(prefix="yina-sharing-off-") as directory:
    path = Path(directory)
    source = path / "disabled.swift"
    source.write_text(lan + "\n" + stubs + test)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path",
                    os.environ.get("SWIFT_MODULE_CACHE_PATH", str(path / "modules")),
                    str(root / "yina/AppEnvironment.swift"), str(root / "yina/SharedShowClock.swift"),
                    str(source), "-o", str(path / "disabled")], check=True)
    subprocess.run([str(path / "disabled")], check=True, timeout=30)
