#!/usr/bin/env python3
"""Compile the PiP boundary and inspect system selectors without opening windows."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="yina-pip-boundary-", dir="/private/tmp") as directory:
    scratch = Path(directory)
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    include = root / "yina/PiPBridge"
    binary = scratch / "probe"
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                    "-I", str(include), "-F", "/System/Library/PrivateFrameworks",
                    "-framework", "Cocoa", "-framework", "PIP",
                    str(root / "other/tests/pip-boundary-smoke.m"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
    subprocess.run(["xcrun", "swiftc", "-typecheck", "-warnings-as-errors",
                    "-module-cache-path", str(scratch / "modules"), "-I", str(include),
                    "-F", "/System/Library/PrivateFrameworks",
                    str(root / "other/tests/pip-boundary-smoke.swift")], check=True)
    print("PASS: strict Swift import and delegate surface")
