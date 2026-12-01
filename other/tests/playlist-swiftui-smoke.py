#!/usr/bin/env python3
"""Exercise production playlist identity and row rendering without showing a window."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "yina/SidebarPlaylistPane.swift").read_text()
identity = source[source.index("private enum PlaylistRowID:"):source.index("private struct PlaylistEpisodeRow:")]
row = source[source.index("private struct PlaylistRowContent:"):source.index("private struct PlaylistMenuItems:")]
fixture = (root / "other/tests/playlist-swiftui-smoke.swift").read_text()

with tempfile.TemporaryDirectory(prefix="yina-playlist-test-") as directory:
    scratch = Path(directory)
    subprocess.run(["tmutil", "addexclusion", str(scratch)], check=True)
    result = subprocess.run(["tmutil", "isexcluded", str(scratch)], check=True, capture_output=True, text=True)
    if "[Excluded]" not in result.stdout:
        raise RuntimeError(f"Time Machine exclusion not applied: {result.stdout}")
    combined = scratch / "PlaylistFixture.swift"
    combined.write_text("import AppKit\nimport SwiftUI\nextension NSPasteboard.PasteboardType { static let iinaPlaylistItem = NSPasteboard.PasteboardType(\"YINAPlaylistItem\"); static let nsFilenames = NSPasteboard.PasteboardType(\"NSFilenamesPboardType\") }\n" + identity + row + fixture)
    binary = scratch / "playlist-test"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(scratch / "modules"), str(combined), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=20)
