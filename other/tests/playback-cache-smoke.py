#!/usr/bin/env python3
"""Check the real playback cache policy and bounded read-ahead using generated video only."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
controller = (repo / "yina/MPVController.swift").read_text()
player = (repo / "yina/PlayerCore.swift").read_text()
defaults = plistlib.loads((repo / "yina/DefaultPreferences.plist").read_bytes())
managed = json.loads((repo / "yina/ManagedDefaults.json").read_text())["defaults"]
assert defaults["defaultCacheSize"] == 153600 and defaults["secPrefech"] == managed["secPrefech"] == 60
assert "PlaybackCacheBudget.forwardKiB(Preference.integer(for: key))" in controller
assert "mpv.readAheadAction()" in player and "wasRemotePlayback != info.isRemotePlayback" in player
assert "if remote { self.mpv.refreshReadAhead() }" in player
policy = controller[controller.index("enum PlaybackCacheBudget {"):]
policy = policy[:policy.index("\n}") + 2]
methods = controller[controller.index("  private var readAheadSeconds:"):controller.index("  func refreshReadAhead(")]
test = r'''
enum Preference {
  enum Key { case secPrefech, enableCache, enableAdvancedSettings, useUserDefinedConfDir }
  static var enabled = true, custom = false
  static func integer(for key: Key) -> Int { 8200 }
  static func bool(for key: Key) -> Bool { key == .enableCache ? enabled : custom }
}
enum MPVOption { enum Cache { static let cacheSecs = "cache-secs" } }
enum MPVAsyncClient { enum Value { case double(Double) }; enum Action { case set(String,Value) } }
struct Player {
  struct Info { var isRemotePlayback = false }
  var info = Info()
}
struct Controller {
  var player = Player()
  var override = false
  func userOptionsContains(_ name: String) -> Bool { override }
  // PRODUCTION
}
var controller = Controller()
for remote in [false, true, false] {
  controller.player.info.isRemotePlayback = remote
  guard case .set("cache-secs", .double(let seconds)) = controller.readAheadAction() else { fatalError() }
  precondition(seconds == (remote ? 60 : 30))
  print(PlaybackCacheBudget.forwardKiB(1804800), Int(seconds))
}
controller.override = true
precondition(controller.readAheadAction() == nil)
controller.override = false
Preference.custom = true
precondition(controller.readAheadAction() == nil)
Preference.custom = false
Preference.enabled = false
precondition(controller.readAheadAction() == nil)
precondition(PlaybackCacheBudget.forwardKiB(8192) == 8192)
precondition(PlaybackCacheBudget.seconds(15, remote: true) == 15)
precondition(PlaybackCacheBudget.seconds(36000, remote: false) == 30)
precondition(PlaybackCacheBudget.seconds(60, remote: true) == 60)
'''.replace("// PRODUCTION", methods)

with tempfile.TemporaryDirectory(prefix="yina-playback-cache-") as tmp:
    root = Path(tmp)
    (root / "main.swift").write_text(policy + "\n" + test)
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", str(root / "modules")),
                    str(root / "main.swift"), "-o", str(root / "policy")], check=True)
    local, remote, back = subprocess.check_output([root / "policy"], text=True).splitlines()
    assert local == back and local != remote
    subprocess.run(["xcrun", "clang", "-O2", "-I", str(repo / "deps/include"),
                    str(Path(__file__).with_suffix(".c")), str(repo / "deps/lib/libmpv.2.dylib"),
                    "-Wl,-rpath," + str(repo / "deps/lib"), "-o", str(root / "engine")], check=True)
    for limits, mode in [(local, "local"), (remote, "remote"), (remote, "high-bitrate")]:
        subprocess.run([root / "engine", *limits.split(), mode], check=True, timeout=90)
print("PASS: saved and bundled limits, local/share transitions, opt-outs, time and byte ceilings")
