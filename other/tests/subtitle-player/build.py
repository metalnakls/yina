#!/usr/bin/env python3
"""Build only the standalone subtitle preview. The player's dependencies stay intact."""
from pathlib import Path
import argparse
import json
import plistlib
import re
import shlex
import shutil
import subprocess

src = Path(__file__).resolve().parent
repo = src.parents[2]
build = repo / "build"
studio = build / "subtitle-adaptive-probe"
name = "Adaptive subtitles"
frameworks = Path("/Applications/yina.app/Contents/Frameworks")
lib = "libplacebo.387.dylib"
p = argparse.ArgumentParser(description=__doc__)
p.add_argument("step", choices=["renderer", "app", "sign"])
p.add_argument("--objects", type=Path, help="Prepared patched libplacebo Meson build")
p.add_argument("--movie", type=Path, default=studio / "Water.mov")
p.add_argument("--stage", action="store_true", help="Build and sign without touching a running preview")
opt = p.parse_args()


def run(*args, cwd=repo):
    subprocess.run(args, cwd=cwd, check=True)


def read(*args, cwd=repo):
    return subprocess.check_output(args, cwd=cwd, text=True)


def replace(text, before, after):
    if text.count(before) != 1:
        raise SystemExit("Wrong libplacebo revision for " + before)
    return text.replace(before, after)


def renderer(folder):
    # Use two fresh objects from the prepared tree. Do not change that tree,
    # its Ninja state, the installed player or any dependency in deps/.
    folder = folder.resolve()
    commands = json.loads((folder / "compile_commands.json").read_text())
    edits = {}
    for basename in ("renderer.c", "swapchain.m"):
        unit, = [x for x in commands if Path(x["file"]).name == basename]
        original = (folder / unit["file"]).resolve()
        text = original.read_text()
        if basename == "renderer.c":
            before = "        // Draw parts"
            text = replace(text, before, """
        extern bool caption_draw(pl_tex, const struct pl_overlay *);
        if (overlays == target->overlays && !target->icc &&
            tf.mat.m[0][0] == 1 && tf.mat.m[1][1] == 1 &&
            !tf.mat.m[0][1] && !tf.mat.m[1][0] && !tf.c[0] && !tf.c[1] &&
            caption_draw(fbo, &ol)) continue;
""" + before)
        else:
            before = "static void metal_sw_destroy"
            text = replace(text, before, '#include "Overlay.inc"\n\n' + before)
            before = "    p->cur_drawable = (void *) CFBridgingRetain(drawable);"
            text = replace(text, before, before + "\n    caption_frame = sw;")
            before = "        [cmd presentDrawable:drawable];"
            text = replace(text, before, """
        caption_frame = NULL;
        id layer = (__bridge id)p->params.layer;
        if ([layer respondsToSelector:@selector(willPresent:texture:)])
            [layer willPresent:cmd texture:drawable.texture];
""" + before)
        generated = studio / basename
        generated.write_text(text)
        obj = studio / (basename + ".o")
        args = shlex.split(unit["command"])
        args = [x for x in args[:args.index("-MD")] if x]
        run(*args, "-iquote", original.parent, "-iquote", src,
            "-o", obj, "-c", generated, cwd=folder)
        edits[unit["output"]] = obj
    link = shlex.split(read("ninja", "-t", "commands", "src/" + lib, cwd=folder).splitlines()[-1])
    if link[:3] != ["c++", "-o", "src/" + lib] or not all(link.count(o) == 1 for o in edits):
        raise SystemExit("Unexpected libplacebo link inputs")
    run("c++", "-o", studio / lib, *[edits.get(a, a) for a in link[3:] if not a.startswith("-Wl,-rpath,")], cwd=folder)


def bundle():
    if not opt.movie.is_file() or not (studio / lib).is_file():
        raise SystemExit("Supply the clean HDR movie and build the isolated renderer first")
    info, resources, dylibs = root / "Contents", root / "Contents/Resources", root / "Contents/Frameworks"
    for d in (info / "MacOS", resources, dylibs):
        d.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(studio / lib, dylibs / lib)
    shutil.copyfile(src / "Exposure.metal", resources / "Exposure.metal")
    run("xcrun", "swiftc", "-O", "-swift-version", "5", "-parse-as-library",
        "-module-cache-path", build / "ModuleCache.noindex", "-I", repo / "deps/include",
        "-import-objc-header", src / "Player.h", *sorted(src.glob("*.swift")),
        dylibs / lib, frameworks / "libmpv.2.dylib",
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        "-Xlinker", "-rpath", "-Xlinker", frameworks,
        "-o", info / "MacOS" / name)
    icons = studio / "icons"
    icons.mkdir(exist_ok=True)
    icon = repo / "yina/AppIcon.icon"
    if not (icons / "Assets.car").exists() or any(
            path.stat().st_mtime > (icons / "Assets.car").stat().st_mtime for path in icon.rglob("*")):
        run("xcrun", "actool", "--compile", icons, "--platform", "macosx", "--minimum-deployment-target",
            "27.0", "--target-device", "mac", "--app-icon", "AppIcon", "--output-partial-info-plist",
            studio / "icon.plist", icon)
    shutil.copyfile(icons / "Assets.car", resources / "Assets.car")
    shutil.copyfile(src / "Water.srt", resources / "Water.srt")
    (resources / "Sample.srt").write_text((src / "Water.srt").read_text().replace("00:00:06,000", "23:59:59,999"))
    shutil.copyfile(opt.movie, resources / "Water.mov")
    defaults = plistlib.loads((repo / "yina/DefaultPreferences.plist").read_bytes())
    keys = {"sub-font": "subTextFont", "sub-font-size": "subTextSize", "sub-blur": "subBlur",
            "sub-color": "subTextColorString", "sub-outline-size": "subBorderSize",
            "sub-outline-color": "subBorderColorString", "sub-shadow-offset": "subShadowSize",
            "sub-back-color": "subShadowColorString", "sub-pos": "subPos"}
    (resources / "Garamond.plist").write_bytes(plistlib.dumps({k: str(defaults[v]) for k, v in keys.items()}))
    (info / "Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleName=name, CFBundleDisplayName=name, CFBundleExecutable=name,
        CFBundleIdentifier="tsmc.yina.subtitles", CFBundlePackageType="APPL",
        CFBundleIconName="AppIcon", LSMinimumSystemVersion="27.0",
        NSHighResolutionCapable=True, NSPrincipalClass="NSApplication",
        CFBundleVersion=read("git", "rev-list", "--count", "HEAD").strip(),
        CFBundleShortVersionString=(repo / "VERSION").read_text().strip())))
    (studio / "preview.entitlements").write_bytes(plistlib.dumps({
        "com.apple.security.app-sandbox": True,
        "com.apple.security.files.user-selected.read-only": True
    }))


def sign():
    identity, = re.findall(r'^readonly DEFAULT_SIGN_IDENTITY="([0-9A-F]{40})"',
                           (repo / "other/build_install.sh").read_text(), re.M)
    if identity not in read("security", "find-identity", "-v", "-p", "codesigning"):
        raise SystemExit("The development identity for yina is unavailable")
    cmd = ["codesign", "--force", "--sign", identity, "--options", "runtime"]
    run(*cmd, root / "Contents/Frameworks" / lib)
    run(*cmd, "--entitlements", studio / "preview.entitlements", root)
    run("codesign", "--verify", "--deep", "--strict", "--verbose=2", root)
    run("codesign", "--display", "--verbose=2", root)
    print(root)


root = (studio / "stage" if opt.stage else build) / (name + ".app")
if "Excluded" not in read("tmutil", "isexcluded", build):
    raise SystemExit("Use the checkout's prepared build directory")
studio.mkdir(exist_ok=True)
if opt.step == "renderer":
    if opt.objects is None:
        p.error("--objects must name the libplacebo Meson build")
    renderer(opt.objects)
elif opt.step == "app":
    bundle()
else:
    sign()
