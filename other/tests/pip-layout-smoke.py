#!/usr/bin/env python3
"""Exercise the production PiP initializer and host layout against system PIP."""
import pathlib
import subprocess
import sys
import tempfile

repo = pathlib.Path(__file__).resolve().parents[2]
source = (repo / "yina/VideoPIPViewController.swift").read_text()
source = source[:source.index("\nenum PiPSubtitleGeometry {")]

with tempfile.TemporaryDirectory(prefix="yina-pip-layout-") as directory:
    directory = pathlib.Path(directory)
    production = directory / "VideoPIPViewController.swift"
    production.write_text(source)
    main_source = (repo / "yina/MainWindowController.swift").read_text()
    factory_start = main_source.index("  private func makePiPController(")
    factory_end = main_source.index("\n  private func isCurrentPiPController", factory_start)
    harness = directory / "harness.swift"
    harness.write_text((repo / "other/tests/pip-layout-smoke.swift").read_text().replace(
        "  // PRODUCTION_CONTROLLER_FACTORY", main_source[factory_start:factory_end]))
    binary = directory / "pip-layout"
    subprocess.run(["xcrun", "swiftc", "-O", "-module-cache-path", str(directory / "modules"),
                    "-I", str(repo / "yina/PiPBridge"), "-F", "/System/Library/PrivateFrameworks",
                    "-framework", "PIP", str(production),
                    str(harness), "-o", str(binary)],
                   check=True)
    if "--compile-only" not in sys.argv:
        subprocess.run([str(binary)], check=True, timeout=30)
