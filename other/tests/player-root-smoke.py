#!/usr/bin/env python3
"""Compile and exercise the production SwiftUI player surface in an unseen window."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "yina/MainWindow.swift").read_text()
view = source[source.index("/// Hosts the video beneath AppKit"):]
with tempfile.TemporaryDirectory(prefix="yina-player-root-", dir="/private/tmp") as directory:
    scratch = Path(directory)
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    production = scratch / "PlayerRoot.swift"
    production.write_text("import Cocoa\nimport SwiftUI\n" + view)
    binary = scratch / "probe"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(scratch / "modules"),
                    str(production), str(root / "other/tests/player-root-smoke.swift"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=30)
