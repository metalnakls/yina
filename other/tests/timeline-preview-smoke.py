#!/usr/bin/env python3
"""Drive hover geometry and the production preview worker with windowless libmpv video."""
import os
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
source = (repo / "yina/FloatingOSCTransport.swift").read_text()
geometry = source[source.index("enum OSCTimelineGeometry"):source.index("/// A presentation snapshot")]
controller = (repo / "yina/MainWindowController.swift").read_text()
hover = controller[controller.index("  private func updateTimePreviewAndThumbnail("):controller.index("  private func updateTimePreview(")]
assert "fraction = OSCTimelineGeometry.fraction(" in hover and "updateTimePreview(fraction)" in hover
assert "OSCTimelineGeometry.previewSeconds(fraction: fraction" in hover and "renderPreview(player: player, seconds: seconds)" in hover

# Replace only the display surface. Keep the real event loop, cancellation, property queries and seeks.
source = (repo / "yina/ThumbnailPeekView.swift").read_text()
visibility = source[source.index("  override var isHidden:"):source.index("  func renderPreview(")]
worker = source[source.index("final class MPVPreviewRenderer"):source.rindex("#endif")]
worker = worker[:worker.index("      var metal =")] + """      let result = preview_create(&context, core)
""" + worker[worker.index("      guard result >= 0 else { close(); return false }"):]
worker = worker.replace("var parameters = [mpv_render_param()]", "").replace(
    "mpv_render_context_render(context, &parameters) >= 0", "preview_render(context) >= 0")
header = r'''
#include <mpv/client.h>
#include <mpv/render.h>
static inline int preview_create(mpv_render_context **context, mpv_handle *core) {
  mpv_render_param params[] = {{MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW}, {0}};
  return mpv_render_context_create(context, core, params);
}
static inline int preview_render(mpv_render_context *context) {
  int size[] = {64, 36};
  size_t stride = 64 * 4;
  unsigned char pixels[64 * 36 * 4] __attribute__((aligned(64))) = {0};
  mpv_render_param params[] = {
    {MPV_RENDER_PARAM_SW_SIZE, size}, {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
    {MPV_RENDER_PARAM_SW_STRIDE, &stride}, {MPV_RENDER_PARAM_SW_POINTER, pixels}, {0}
  };
  int result = mpv_render_context_render(context, params);
  return result < 0 || pixels[18 * stride + 32 * 4] < 80 ? -1 : 0;
}
'''
probe = r'''
final class CleanupCounter {
  var count = 0
  func cancel() { count += 1 }
}
final class Preview: NSView {
  let previewRenderer: CleanupCounter? = CleanupCounter()
  var previewGeneration: UInt64 = 0
  var previewSeconds: Double?
  // VISIBILITY
}
let preview = Preview()
preview.isHidden = true
let initial = preview.previewRenderer!.count
for _ in 0..<1000 { preview.isHidden = true }
precondition(preview.previewRenderer!.count == initial)
preview.previewSeconds = 12
preview.isHidden = true
precondition(preview.previewSeconds == nil && preview.previewRenderer!.count == initial + 1)
preview.isHidden = false
preview.isHidden = true
precondition(preview.previewRenderer!.count == initial + 2)
print("PASS: 1000 hidden events schedule no cleanup, pending and visible previews cancel once")
let renderer = MPVPreviewRenderer(layer: CAMetalLayer())
func check(_ seconds: Double, success: Bool = true) {
  let done = DispatchSemaphore(value: 0)
  let start = ProcessInfo.processInfo.systemUptime
  renderer.request(path: CommandLine.arguments[1], seconds: seconds, options: [:]) { result in
    precondition(result == success, "Unexpected result at \(seconds): \(result)")
    done.signal()
  }
  precondition(done.wait(timeout: .now() + (success ? 8 : 2)) == .success, "Stuck preview at \(seconds)")
  print("Preview \(seconds)s: \(success), elapsed \(ProcessInfo.processInfo.systemUptime - start)s")
}
for width: CGFloat in [240, 410, 900] {
  for p in [0.0, 1, 25, 50, 90, 100] {
    let x = OSCTimelineGeometry.x(for: p, width: width, knobWidth: 10)
    let f = OSCTimelineGeometry.fraction(at: x, width: width, knobWidth: 10)
    precondition(abs(f - p / 100) < 1e-8)
    let t = OSCTimelineGeometry.previewSeconds(fraction: f, duration: 2700, frameRate: 24)
    precondition(abs(t - min(27 * p, 2700 - 1.0 / 24)) < 1e-8)
  }
}
precondition(OSCTimelineGeometry.previewSeconds(fraction: 1, duration: 0.01, frameRate: nil) == 0)
for fraction in [0.5, 0, 0.75, 1] {
  check(OSCTimelineGeometry.previewSeconds(fraction: fraction, duration: 10, frameRate: 24))
}
check(500, success: false)
check(5)
print("PASS: normalized time and previews, last frame, rejected EOF, decoder reuse")
'''
with tempfile.TemporaryDirectory(prefix="yina-hover-") as tmp:
    root = Path(tmp)
    video = root / "generated.y4m"
    video.write_bytes(b"YUV4MPEG2 W64 H36 F24:1 Ip A1:1 C420jpeg\n" +
                      (b"FRAME\n" + bytes([128]) * (64 * 36 * 3 // 2)) * 240)
    (root / "preview.h").write_text(header)
    (root / "main.swift").write_text("import AppKit\n" + geometry + worker + probe.replace("// VISIBILITY", visibility))
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", str(root / "modules")),
                    "-I", str(repo / "deps/include"), "-import-objc-header", str(root / "preview.h"),
                    str(root / "main.swift"), str(repo / "deps/lib/libmpv.2.dylib"),
                    "-Xlinker", "-rpath", "-Xlinker", str(repo / "deps/lib"), "-o", str(root / "probe")], check=True)
    subprocess.run([str(root / "probe"), str(video)], check=True, timeout=30)
