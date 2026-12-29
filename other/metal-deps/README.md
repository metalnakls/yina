# Metal dependency stack

This directory pins upstream mpv 0.42.0 and libplacebo 7.387.0, with replayable
patches carrying the native Metal integration and YINA's audio/VideoToolbox fixes.
Vulkan is disabled in both libraries; the custom Vulkan render API and backend
are removed from our patch. The existing OpenGL libmpv fallback remains available.
The portable upstream trees still contain other platforms' declarations and
compile-time Vulkan headers/stubs; no Vulkan/MoltenVK runtime is used by YINA.

Run on Apple Silicon with the macOS 27.2 SDK and the pinned Rust toolchain installed:

```sh
IINA_METAL_BUILD_ROOT="$PWD/build/metal-deps/release-042" other/metal-deps/build.sh
```

Use a fresh root for this migration: the old patched source checkout is retained
and must not be reset over local changes. Repeating the build accepts only clean
or exactly patched pinned sources. The script:

- rejects non-arm64 hosts, SDK drift, and Homebrew version drift;
- checks out exact mpv, libplacebo, libplacebo-submodule, and libdovi commits;
- applies `libplacebo-metal.patch` and `mpv-metal-macos.patch` against the release commits;
- builds arm64/min-macOS-27 libdovi, libplacebo, and libmpv;
- enables both OpenGL and Metal libmpv render APIs plus both VideoToolbox paths;
- runs all libplacebo and mpv tests and a real CAMetalLayer playback smoke; and
- packages the complete transitive dylib closure with `@rpath` install names; and
- verifies every packaged Mach-O is arm64 with a macOS 27 minimum.

The build prefix is `$IINA_METAL_BUILD_ROOT/prefix`; the relocatable dylib closure
is `$IINA_METAL_BUILD_ROOT/package/lib` (the default root is `build/metal-deps`). The script does not overwrite `deps/` or install
an application. `manifest.json` records the primary-source hashes
for FFmpeg, shaderc, and SPIRV-Cross; `homebrew.lock` records the exact bottles
and transitive versions used by the build. The update records the current supporting
FFmpeg 9.1, shaderc 2026.4 and SPIRV-Cross 1.4.363.0 inputs. Dependency drift
fails closed. Rust is selected by `target.rustToolchainVersion`; the builder
never installs a toolchain or replaces the caller's HOME.

The pinned cargo-c release emits a shared libdovi that Xcode 27 rejects for a
malformed `LINKEDIT` string pool. The builder links cargo-c's valid arm64 static
archive into libplacebo instead. No libdovi dylib is shipped.

After copying the complete packaged closure into `deps/lib`, regenerate the
Xcode link and Copy Dylibs phases from the package inventory. This excludes
obsolete libraries left by an earlier dependency build without deleting them:

```sh
ruby other/metal-deps/update-xcode-libraries.rb build/metal-deps/package/lib
```

The shared Xcode configuration enables `IINA_ENABLE_METAL_RENDERER` for app
builds. Compiling without this condition selects the OpenGL fallback.

## Playback shader cache

The Metal swapchain asks the host layer for `plMetalShaderCacheDirectory` at
creation. yina supplies `MetalShaders` under its caches directory. Callers
without the property keep their existing behavior. An explicit libplacebo GPU
cache takes precedence.

The Metal backend stores translated shader source and compute threadgroup
sizes in libplacebo's checksummed cache files. Hits skip shaderc and
SPIRV-Cross. A serial utility queue also archives each compiled pipeline.
The binary key includes the GPU and raster layout. On a hit the renderer
loads the archived library and requires Metal to match the full descriptor.
On a miss it compiles the translation and replaces the archive atomically.
If Metal rejects cached source, the renderer evicts it and translates again.

Bump the format discriminator in `pass_cache_signature` when changing the
payload or translation rules. The app trims the combined cache to 128 files
and 8 MiB on first use in each process. New entries can take the cache
past those limits until the next launch.

Rebuild libplacebo from the pinned patch for this change to take effect.
An older prepared dylib accepts the same layer and leaves the cache unused.

## Direct VideoToolbox on Metal

The pinned experimental `libmpv_gpu_next` backend originally exposed an empty
hardware-device list and accepted only software image planes. Consequently,
`hwdec=auto` selected `videotoolbox-copy` even without video filters. The local
patch initializes mpv's hardware-decoder interop against the libplacebo RA,
advertises supported hardware formats, and keeps a mapper alive with each queued
frame. CVMetalTextureCache imports the decoder's CVPixelBuffer planes; native
Metal wraps those textures with `pl_metal_wrap` rather than the Vulkan-oriented
`PL_HANDLE_MTL_TEX` import interface. No CPU plane upload is performed for these
hardware frames. Software decoding and explicitly requested copy-back remain
available when needed. Explicit screenshots may still read frames back to CPU.

Mapper cleanup precedes hardware-device/RA teardown. The patch also corrects the
RA wrapper destructor to leave allocation disposal to `ra_free`, avoiding a
double free once the importer uses that lifecycle.

`bash other/tests/metal-videotoolbox-smoke.sh` generates H.264, 10-bit HEVC and
MPEG-2 fixtures. It asserts `hwdec-current=videotoolbox` for the first two and
software fallback for MPEG-2, renders sixty frames per file, checks software and
renderer screenshots, and tears each context down. The direct-decoder assertion
failed with `videotoolbox-copy` before this patch. This establishes the removal of
copy-back for supported playback, not a measured percentage of total app RAM.

## Picture adjustments and HDR screenshots

The libmpv Metal backend exposes `midtones` from 0 to 100. Zero skips the
hook. The hook operates in linear light after Dolby Vision reshaping and
color conversion, before subtitles and OSD. A single gain for all channels
preserves chromaticity. The gain returns to unity at 600 nits for native HDR
and at diffuse white for SDR. The player remembers it alongside gamma in
mpv's default watch-later list.

`midtones-auto` selects manual strength (0), automatic lift (1) or automatic
lift capped by `midtones-limit` (2). The ceiling defaults to 50. All three
options are per video. The read-only `midtones-current` reports the integer
strength applied to the last successful presentation. The renderer signals
changes even on paused redraws. A screenshot reuses the current lift.

With either automatic mode active the renderer samples a 40 × 24 grid on
the decoded luma plane once per new frame. It reads VideoToolbox surfaces
under a read-only lock and handles planar and semiplanar software YUV.
The input is a brightness estimate before color conversion. It combines
the average with the 85th percentile, skipping signal black. Unsupported
planes use the scene average in PQ when available and otherwise stay
neutral. PQ, HLG and SDR have separate response curves. A large change must
persist for two frames. Smaller changes follow presentation time. Seeking
resets the meter. The manual mode bypasses sampling.

With advanced render control, the same renderer can write a 16-bit RGB
screenshot from the queued HDR planes. This retains Dolby Vision reshaping
and the selected picture adjustments. Normal shots use the source display
size. Window shots use the output size. Subtitle and OSD flags remain separate.
The output is tagged PQ or HLG. A still does not carry a Dolby Vision stream.
Other formats fall back to mpv's software capture.

Rebuild libmpv with the updated patch. Its public headers are unchanged.
The app checks for `option-info/midtones/name` at initialization and retains
the software path on older libraries.

### Verifying the picture

Run `python3 other/tests/hdr-screenshot-smoke.py --metal` from the checkout
with `YINA_TEST_MPV_LIBRARY` set to the patched libmpv. It creates a half-size
offscreen target, reads source-size PNGs and measures the decoded samples.
At 50 the 100-nit step should reach about 152 nits. Black and the 1000-nit
step stay fixed. Returning to zero restores the original samples.
Generated PQ, HLG and SDR sequences exercise single flashes and cuts. The
check compares automatic and manual captures at the same strength, changes
the ceiling on pause and verifies the observed value against the renderer.

For native PQ the app requests `target-peak=auto` and `tone-mapping=clip`.
The PQ target can carry 10,000 nits. A lower explicit peak or SDR output
would make the same clip setting truncate highlights. Keep those paths
separate. ColorSync handles the display's available range.

The table shows the pre-compositor Metal output in nits for a 10-bit PQ
staircase with the pinned libdovi Profile 8 test metadata. This fixture
uses identity reshaping and a mastering black point of 0.005 nits. The
automatic mapper changes low levels by an amount that depends on that
black point. These numbers are specific to the fixture.

| Input | Automatic mapper | Native PQ | Midtones 50 | Midtones 100 |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 0 | 0 | 0 | 0 |
| 1 | 0.77 | 0.98 | 1.47 | 1.94 |
| 10 | 8.86 | 10.04 | 17.01 | 23.90 |
| 100 | 90.45 | 99.77 | 152.47 | 202.42 |
| 1000 | 940 | 992 | 992 | 992 |
| 4000 | 3906 | 3977 | 3977 | 3977 |

## Update validation and source provenance

The original native integration came from lhc70000/mpv `97179bce` and
lhc70000/libplacebo `a9629687`. The patches are now relative to the official
release commits recorded in the manifest. Upstream D3D11 parameter IDs 21/22
remain intact; our Metal initialization parameter is 23. Copy rebuilt headers
and libraries together. See [upstream review](../../docs/history/dependency-upstream-review-2026-11-08.md)
for porting decisions and validation requirements.

The test scripts accept `YINA_TEST_MPV_LIBRARY` for isolated package validation;
the audio-driver fixture also accepts `YINA_TEST_MPV_SOURCE`. Do not infer real
system PiP behavior from an ordinary replacement NSWindow: the actual PiP host
can report itself occluded while visibly presenting video.

## Native Dolby Atmos audio

YINA's AVFoundation output uses AVPlayer for E-AC-3 JOC on eligible macOS outputs.
The compressed resource-loader integration is adapted from [mpv-build's Apple audio patches](https://github.com/edde746/mpv-build/tree/9de3e20b86a7af260e9c7c4c16258729fa77d38a/patches/mpv/pool).
The in-memory loader retains the original Dolby frames and a bounded read window.
The output reports its device playhead and drains the final audio before EOF.
The existing sample-buffer renderer handles PCM.

Quick Settings checks the selected output with the optional AudioToolbox spatial preferences query
[used by WebKit](https://github.com/WebKit/WebKit/blob/main/Source/WebCore/platform/audio/mac/SpatialAudioPlaybackHelperMac.cpp).
If the query is unavailable or the selected track lacks the Atmos profile the control stays hidden.

Run the muted playback regression against a video of at least 20 seconds containing E-AC-3 JOC audio.

```sh
clang -fobjc-arc -I deps/include other/tests/mpv-atmos-smoke.m -Ldeps/lib -lmpv.2 \
  -Wl,-rpath,"$PWD/deps/lib" -framework Foundation -framework CoreFoundation -o /tmp/yina-atmos-smoke
/tmp/yina-atmos-smoke "$ATMOS_FIXTURE"
```
