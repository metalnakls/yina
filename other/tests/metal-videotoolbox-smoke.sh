#!/bin/bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TEST_DIR="$(mktemp -d /tmp/yina-videotoolbox.XXXXXX)"
trap 'rm -rf "$TEST_DIR"' EXIT
LIBRARY="${YINA_TEST_MPV_LIBRARY:-$REPO_DIR/deps/lib/libmpv.2.dylib}"
rpaths=(-Wl,-rpath,"$(dirname "$LIBRARY")")
if [[ "$(dirname "$LIBRARY")" != "$REPO_DIR/deps/lib" ]]; then
  rpaths+=(-Wl,-rpath,"$REPO_DIR/deps/lib")
fi
clang -fobjc-arc -I "$REPO_DIR/deps/include" "$REPO_DIR/other/metal-deps/metal-smoke.m" \
  "$LIBRARY" "${rpaths[@]}" \
  -framework AppKit -framework Metal -framework QuartzCore -o "$TEST_DIR/probe"
if [[ "${1:-}" == --chroma ]]; then
  for size in 3840x1740 4096x2160 1920x1080; do
    "$TEST_DIR/probe" "av://lavfi:testsrc2=size=$size:duration=1" --chroma
  done
  exit 0
fi
ffmpeg -hide_banner -loglevel error -f lavfi -i 'testsrc2=size=640x360:rate=24:duration=5' \
  -c:v libx264 -pix_fmt yuv420p -y "$TEST_DIR/h264.mkv"
ffmpeg -hide_banner -loglevel error -f lavfi -i 'testsrc2=size=640x360:rate=24:duration=5' \
  -vf format=yuv420p10le -c:v libx265 -preset ultrafast -x265-params log-level=error -y "$TEST_DIR/hevc10.mkv"
ffmpeg -hide_banner -loglevel error -f lavfi -i 'testsrc2=size=640x360:rate=24:duration=5' \
  -c:v mpeg2video -y "$TEST_DIR/software.mkv"
probe=("$TEST_DIR/probe")
if [[ -n "${YINA_TEST_CACHE_COUNTER:-}" ]]; then
  probe=(env "DYLD_INSERT_LIBRARIES=$YINA_TEST_CACHE_COUNTER" "${probe[@]}")
fi
"${probe[@]}" "$TEST_DIR/h264.mkv" videotoolbox
YINA_TEST_WINDOW_SCREENSHOT=1 "${probe[@]}" "$TEST_DIR/hevc10.mkv" videotoolbox
"${probe[@]}" "$TEST_DIR/software.mkv" no
