#!/usr/bin/env python3
"""Check retired music-mode paths and persisted toolbar identifiers."""
from pathlib import Path
import re

root = Path(__file__).resolve().parents[2]
source = root / "yina"
for name in ("MiniPlayerWindow.swift", "MiniPlayerWindowController.swift",
             "MiniPlayerWindowMenuActions.swift", "MiniPlaySlider.swift"):
    assert not (source / name).exists(), name
    assert name not in (root / "yina.xcodeproj/project.pbxproj").read_text(), name

preferences = (source / "Preference.swift").read_text()
enum = preferences.split("enum ToolBarButton: Int, CustomStringConvertible {", 1)[1].split("    var description:", 1)[0]
values = {}
value = -1
for name, raw in re.findall(r"^\s*case (\w+)(?: = (\d+))?\s*$", enum, re.M):
    value = int(raw) if raw else value + 1
    values[name] = value
assert values == {"settings": 0, "playlist": 1, "pip": 2, "fullScreen": 3,
                  "subTrack": 5, "screenshot": 6, "plugins": 7, "liveText": 8, "volume": 9}

for path in source.glob("*.swift"):
    text = path.read_text()
    for retired in ("isInMiniPlayer", "MiniPlayerWindowController", "switchToMiniPlayer",
                    "switchBackFromMiniPlayer", "overrideAutoSwitchToMusicMode"):
        assert retired not in text, (path.name, retired)
core = (source / "PlayerCore.swift").read_text()
assert '"toggle-music-mode"' in core  # Old user key bindings are ignored safely.
assert 'requestPiPForMediaOpen()' in (source / "AppDelegate.swift").read_text()
assert 'case .pip:' in (source / "MainWindowController.swift").read_text()
assert '--music-mode:' not in (root / "yina-cli/main.swift").read_text()
print("PASS: retired music-mode paths, toolbar identifier compatibility and PiP entry points")
