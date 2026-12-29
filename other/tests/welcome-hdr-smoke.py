#!/usr/bin/env python3
"""Decode signal bars through FFmpeg, the card cache and offscreen Metal.

Optional --dolby pairs use an eight-stripe clip and its neutral 16-bit PQ
player screenshot. The fixtures and the screenshots stay outside the repo.
"""
import argparse
from pathlib import Path
import subprocess
import tempfile

options = argparse.ArgumentParser(description=__doc__)
options.add_argument("--dolby", nargs=2, type=Path, action="append", default=[], metavar=("CLIP", "PNG"))
references = [arg for pair in options.parse_args().dolby for arg in ("--dolby", *(p.resolve(strict=True) for p in pair))]

repo = Path(__file__).resolve().parents[2]
build = repo / "build"
cache = build / "ModuleCache.noindex"
if not subprocess.check_output(["tmutil", "isexcluded", build], text=True).startswith("[Excluded]"):
    raise SystemExit("Use the existing excluded local build directory")


def run(*args):
    subprocess.run(args, cwd=repo, check=True, timeout=90)


with tempfile.TemporaryDirectory(dir=build, prefix="welcome-hdr-") as folder:
    out = Path(folder)
    # Reuse the cache fixture's app services but link the real FFThumbnail.
    stubs = (repo / "other/tests/cache-regression-smoke.swift").read_text().split("@main enum")[0]
    stubs = stubs[:stubs.index("enum AppEnvironment")] + stubs[stubs.index("enum FloatingPointByteCountFormatter"):]
    stubs = stubs[:stubs.index("final class FFThumbnail")] + stubs[stubs.index("extension Data"):]
    stubs = stubs.replace('FileManager.default.temporaryDirectory.appendingPathComponent("yina-cache-tests-\\(UUID())")',
                          'URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("cache")')
    stubs = stubs.replace("case maxThumbnailPreviewCacheSize",
                          "case maxThumbnailPreviewCacheSize, recordPlaybackHistory, enableHdrSupport")
    stubs = stubs.replace("enum Preference {", "enum Preference { static func bool(for key: Key) -> Bool { true }")
    controller = (repo / "yina/InitialWindowController.swift").read_text()
    request = controller[controller.index("final class WelcomeArtworkRequest:"):controller.index("class InitialWindowContentView:")]
    (out / "services.swift").write_text(stubs + """
@MainActor final class HistoryController {
  static let shared = HistoryController()
  var outstanding = 0
  func beginArtworkSave() -> @MainActor () -> Void {
    outstanding += 1
    var waiting = true
    return {
      if waiting { waiting = false; self.outstanding -= 1 }
    }
  }
}
""" + request)
    (out / "bridge.h").write_text('#import <Cocoa/Cocoa.h>\n#import "FFmpegController.h"\n')
    (out / "decoder.m").write_text('''#import "FFmpegController.m"
void YINAFFmpegLogDebug(const char *s) {}
void YINAFFmpegLogWarning(const char *s) {}
void YINAFFmpegLogError(const char *s) { fprintf(stderr, "%s\\n", s); }
''')
    run("xcrun", "clang", "-fobjc-arc", "-I", "yina", "-I", "deps/include",
        "-c", out / "decoder.m", "-o", out / "decoder.o")
    run("xcrun", "swiftc", "-parse-as-library", "-D", "IINA_ENABLE_METAL_RENDERER",
        "-module-cache-path", cache, "-I", "yina",
        "-import-objc-header", out / "bridge.h", out / "services.swift",
        *["yina/" + f + ".swift" for f in ("AppEnvironment", "ThumbnailCache", "CacheManager", "ShowFolder",
                                            "OSCExtendedDynamicRange", "ShowCarousel", "ShowCarouselRenderer",
                                            "ShowFolderShelfView", "WelcomeCardPlayback")],
        "other/tests/welcome-hdr-smoke.swift", out / "decoder.o",
        *["deps/lib/lib" + f + ".dylib" for f in ("avcodec.63", "avformat.63", "avutil.61", "swscale.10")],
        "-framework", "Accelerate", "-Xlinker", "-rpath", "-Xlinker", repo / "deps/lib", "-o", out / "probe")
    for transfer, codes in (("smpte2084", [300, 509, 608, 723]), ("arib-std-b67", [257, 590, 809, 940])):
        a, b, c, d = codes
        bars = f"if(lt(X,W/4),{a},if(lt(X,W/2),{b},if(lt(X,3*W/4),{c},{d})))"
        reversed_bars = f"if(lt(X,W/4),{d},if(lt(X,W/2),{c},if(lt(X,3*W/4),{b},{a})))"
        run("ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
            f"nullsrc=size=480x270:rate=12:duration=1,format=yuv420p10le,geq=lum='if(lt(N,6),{bars},{reversed_bars})':cb=512:cr=512,"
            f"setparams=range=limited:color_primaries=bt2020:color_trc={transfer}:colorspace=bt2020nc",
            "-c:v", "ffv1", out / (transfer + ".S01E01.mkv"))
    run(out / "probe", out, "--clean-start", *references)
    # A second process must show the newer frame with only the disk cache.
    for transfer in ("smpte2084", "arib-std-b67"):
        clip = out / (transfer + ".S01E01.mkv")
        clip.rename(clip.with_suffix(".offline"))
    run(out / "probe", out, "--clean-start", "--relaunch", *references)
