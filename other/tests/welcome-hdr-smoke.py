#!/usr/bin/env python3
"""Decode signal bars through FFmpeg, the card cache and offscreen Metal."""
from pathlib import Path
import subprocess
import tempfile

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
    (out / "services.swift").write_text(stubs)
    (out / "bridge.h").write_text('#import <Cocoa/Cocoa.h>\n#import "FFmpegController.h"\n')
    (out / "decoder.m").write_text('''#import "FFmpegController.m"
void YINAFFmpegLogDebug(const char *s) {}
void YINAFFmpegLogWarning(const char *s) {}
void YINAFFmpegLogError(const char *s) { fprintf(stderr, "%s\\n", s); }
''')
    run("xcrun", "clang", "-fobjc-arc", "-I", "yina", "-I", "deps/include",
        "-c", out / "decoder.m", "-o", out / "decoder.o")
    run("xcrun", "swiftc", "-parse-as-library", "-module-cache-path", cache, "-I", "yina",
        "-import-objc-header", out / "bridge.h", out / "services.swift",
        *["yina/" + f + ".swift" for f in ("AppEnvironment", "ThumbnailCache", "CacheManager", "ShowFolder",
                                            "OSCExtendedDynamicRange", "ShowCarousel", "ShowCarouselRenderer",
                                            "ShowFolderShelfView")],
        "other/tests/welcome-hdr-smoke.swift", out / "decoder.o",
        *["deps/lib/lib" + f + ".dylib" for f in ("avcodec.63", "avformat.63", "avutil.61", "swscale.10")],
        "-framework", "Accelerate", "-Xlinker", "-rpath", "-Xlinker", repo / "deps/lib", "-o", out / "probe")
    for transfer, codes in (("smpte2084", [300, 509, 608, 723]), ("arib-std-b67", [257, 590, 809, 940])):
        a, b, c, d = codes
        bars = f"if(lt(X,W/4),{a},if(lt(X,W/2),{b},if(lt(X,3*W/4),{c},{d})))"
        run("ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
            f"nullsrc=size=480x270:rate=12:duration=1,format=yuv420p10le,geq=lum='{bars}':cb=512:cr=512,"
            f"setparams=range=limited:color_primaries=bt2020:color_trc={transfer}:colorspace=bt2020nc",
            "-c:v", "ffv1", out / (transfer + ".mkv"))
    run(out / "probe", out, "--clean-start")
