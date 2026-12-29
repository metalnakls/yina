#!/usr/bin/env python3
"""Required offscreen checks for a signed app, before install or publication."""
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

repo = Path(__file__).resolve().parents[2]
tests = repo / "other/tests"
app = Path(sys.argv[1]).resolve()
contents = app / "Contents"
derived = app.parents[3]
if app.parent.name != "Release" or app.parents[1].name != "Products" or app.parents[2].name != "Build":
    raise SystemExit("Pass the built Release app in DerivedData")
if not subprocess.check_output(["tmutil", "isexcluded", derived], text=True).startswith("[Excluded]"):
    raise SystemExit("Use excluded DerivedData for playback checks")
frameworks = contents / "Frameworks"
resources = contents / "Resources"
if not (resources / "default.metallib").is_file() or (resources / "ShowCarousel.metal").exists():
    raise SystemExit("Package only the compiled Welcome shader library")
lib = frameworks / "libmpv.2.dylib"
info = plistlib.loads((contents / "Info.plist").read_bytes())
defaults = plistlib.loads((contents / "Resources/DefaultPreferences.plist").read_bytes())
if defaults["defaultCacheSize"] != 153600 or defaults["secPrefech"] != 60:
    raise SystemExit("Unexpected packaged playback cache defaults")
binary = (contents / "MacOS" / info["CFBundleExecutable"]).read_bytes()
if any(token in binary for token in (b"GuideWindowController", b"iina.io/highlights", b"showHighlights:")):
    raise SystemExit("Highlights is still compiled into the player")
del binary

def run(*args, timeout=120):
    subprocess.run(args, cwd=repo, check=True, timeout=timeout)

with tempfile.TemporaryDirectory(prefix="playback-", dir=derived) as folder:
    tmp = Path(folder)
    cache = derived / "ModuleCache.noindex"
    os.environ.update(TMPDIR=folder, SWIFT_MODULE_CACHE_PATH=str(cache), PYTHONOPTIMIZE="")
    print("Playback checks for", info["CFBundleShortVersionString"], flush=True)
    run("xcrun", "clang", "-O2", "-I", repo / "deps/include", tests / "playback-benchmark.c",
        lib, "-Wl,-rpath," + str(frameworks), "-o", tmp / "bench")
    (tmp / "watch").mkdir()
    clips = [tmp / "one.y4m", tmp / "two.y4m"]
    for i, clip in enumerate(clips):
        with clip.open("wb") as file:
            file.write(b"YUV4MPEG2 W320 H180 F24:1 Ip A1:1 C420jpeg\n")
            for n in range(120):
                file.write(b"FRAME\n" + bytes([16 + i * 64 + n]) * 57600 + bytes([128]) * 28800)
    run(tmp / "bench", tmp / "watch", *clips)
    run("xcrun", "swiftc", "-module-cache-path", cache, "-parse-as-library", "yina/PlayerState.swift",
        "yina/PlaybackTransport.swift", tests / "playback-transport-smoke.swift", "-o", tmp / "transport")
    run(tmp / "transport")
    run("xcrun", "swiftc", "-module-cache-path", cache, "-parse-as-library", "yina/PiPTransitionState.swift",
        tests / "pip-transition-state-smoke.swift", "-o", tmp / "pip-state")
    run(tmp / "pip-state")
    run("xcrun", "swiftc", "-module-cache-path", cache, "-parse-as-library",
        "yina/AppEnvironment.swift", "yina/PlaybackHistory.swift", "yina/ShowFolder.swift",
        "yina/WelcomeMovieDiscovery.swift", tests / "welcome-movie-discovery-smoke.swift", "-o", tmp / "discovery")
    run(tmp / "discovery", "--clean-start")
    for name in ("command-resume", "welcome-episode-resume", "welcome-open-io", "media-preparation",
                 "short-file-fullscreen",
                 "playback-checkpoint-policy", "playback-close-position",
                 "playback-crash-recovery", "mpv-quit-acceptance", "remote-playback-recovery", "pip-transition"):
        print("Checking", name, flush=True)
        run(sys.executable, tests / (name + "-smoke.py"), timeout=240)
print("Playback checks passed")
