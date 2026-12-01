#!/usr/bin/env python3
"""Compile, link and execute the FFmpeg C-to-Swift logging boundary."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="yina-ffmpeg-logger-", dir="/private/tmp") as directory:
    scratch = Path(directory)
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    stub = scratch / "Logger.swift"
    stub.write_text('''
import Foundation
struct Logger {
  enum Level { case debug, error, warning }
  enum Sub {}
  static func makeSubsystem(_ name: String, _ icons: [String]) -> String { name }
  static func log(_ message: String, level: Level = .debug, subsystem: String) {
    print("\\(level):\\(subsystem):\\(message)")
  }
}
''')
    harness = scratch / "main.c"
    harness.write_text('''
#include "FFmpegLogger.h"
int main(void) {
  YINAFFmpegLogDebug("debug fixture");
  YINAFFmpegLogError("error fixture");
  YINAFFmpegLogWarning("warning fixture");
  return 0;
}
''')
    obj = scratch / "main.o"
    binary = scratch / "probe"
    subprocess.run(["xcrun", "clang", "-Wall", "-Wextra", "-Werror", "-I", str(root / "yina"),
                    "-c", str(harness), "-o", str(obj)], check=True)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-warnings-as-errors", "-module-cache-path",
                    str(scratch / "modules"), str(stub), str(root / "yina/FFmpegLogger.swift"),
                    str(obj), "-o", str(binary)], check=True)
    output = subprocess.check_output([str(binary)], text=True).splitlines()
    assert output == ["debug:ffmpeg:debug fixture", "error:ffmpeg:error fixture", "warning:ffmpeg:warning fixture"], output
    print("PASS: FFmpeg logging C ABI and Swift levels")
