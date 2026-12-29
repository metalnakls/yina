#!/usr/bin/env python3
"""Offscreen subtitle render. Pass --download to exercise the pinned font in an isolated cache."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

repo = Path(__file__).resolve().parents[2]
app = repo / "yina"
library = repo / "deps/lib"
fixture = Path(__file__).with_suffix(".swift").read_text()


def block(filename, start, end):
    text = (app / filename).read_text()
    a = text.index(start)
    return text[a:text.index(end, a)]


# Use the player's keys, enums, color decoding, option bindings and sample, without a player window.
fixture = fixture.replace("// PREFERENCES", "\n".join([
    block("Preference.swift", "protocol InitializingFromKey:", "    static let actionAfterLaunch"),
    block("Preference.swift", "    static let subStyle =", "    static let subLang =") + "  }",
    block("Preference.swift", "  enum SubOverrideLevel:", "  enum SubAlignX:"),
    block("Preference.swift", "  static private let ud =", "  // MARK: - Logging") + "}",
    "extension NSColor {" + block("Extensions.swift", "  convenience init?(mpvColorString", "\nextension NSView {"),
    block("PlaybackSettingsView.swift", "struct SubtitleCueLayout:", "private struct SettingsColumnLayout"),
]))
fixture = fixture.replace("// FONT_LIFECYCLE", block("MPVController.swift", "  private var needsSubtitleFont",
                                                    "  /// Reapplies global subtitle preferences"))
fixture = fixture.replace("// OPTIONS", block("MPVController.swift", "    let subOverrideHandler:",
                                             "    setUserOption(PK.subAlignX,"))
fixture = fixture.replace("// SAMPLE", block("PlaybackSettingsWindowController.swift",
                                             "  private static func sampleCommand(", "  private func refreshDevices("))

with tempfile.TemporaryDirectory(prefix="subtitle-style-") as folder:
    root = Path(folder)
    header = root / "mpv.h"
    header.write_text("#include <mpv/client.h>\n#include <mpv/render.h>\n")
    source = root / "fixture.swift"
    source.write_text(fixture)
    (root / "caption.srt").write_text("1\n00:00:00,000 --> 00:00:02,000\nLook at the water.  Смотри на воду.\n")
    # A gray ramp shows white text, dark edges and the solid box on the same frame.
    row = bytes(50 + x * 135 // 1280 for x in range(1280))
    frame = row * 720 + bytes([128]) * (640 * 360 * 2)
    (root / "frame.y4m").write_bytes(b"YUV4MPEG2 W1280 H720 F1:1 Ip A1:1 C420jpeg\n" + (b"FRAME\n" + frame) * 2)
    binary = root / "styles"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path",
                    os.environ.get("SWIFT_MODULE_CACHE_PATH", str(root / "modules")),
                    "-I", repo / "deps/include", "-import-objc-header", header,
                    app / "SubtitleStyles.swift", app / "MPVOption.swift", source,
                    library / "libmpv.2.dylib", "-Xlinker", "-rpath", "-Xlinker", library,
                    "-o", binary], check=True)
    subprocess.run([binary, root, app / "DefaultPreferences.plist", *sys.argv[1:]], check=True, timeout=50)
