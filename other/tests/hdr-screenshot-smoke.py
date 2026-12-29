#!/usr/bin/env python3
"""Check the software fallback or use --metal with the patched renderer. No live clipboard."""
import argparse
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
lib = Path(os.environ.get("YINA_TEST_MPV_LIBRARY", root / "deps/lib/libmpv.2.dylib"))
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--metal", action="store_true", help="Exercise the actual offscreen Metal renderer and Midtones.")
args = parser.parse_args()


def section(file, start, end):
    source = (root / "yina" / (file + ".swift")).read_text()
    first = source.index(start)
    return source[first:source.index(end, first)]


fixture = r'''
import Cocoa
import Metal
import QuartzCore
import UniformTypeIdentifiers

enum YINAError: Error { case unsupportedMPVNodeFormat(UInt32) }
enum Preference {
  enum Key { case screenshotFormat, enableAdvancedSettings, useUserDefinedConfDir }
  static func bool(for key: Key) -> Bool { false }
  static func `enum`(for key: Key) -> ScreenshotFormat { .jpg }
  // FORMAT
}
enum MPVOption { enum Screenshot { static let screenshotFormat = "screenshot-format", screenshotSw = "screenshot-sw" } }
enum Utility {
  // ITEM
}
class Player {
  lazy var mpv: Controller? = Controller(self)
  var info: Player { self }
  // SOURCE
}
class Controller {
  unowned let player: Player
  init(_ player: Player) { self.player = player }
  var supportsMidtones = false
  enum Value { case string(String), flag(Bool) }
  func userOptionsContains(_ option: String) -> Bool { false }
  func setAsync(_ name: String, _ value: Value) {
    let text: String
    switch value {
    case .string(let format): text = format
    case .flag(let enabled): text = enabled ? "yes" : "no"
    }
    precondition(mpv_set_property_string(handle, name, text) >= 0)
  }
  // CAPTURE
}

let handle = mpv_create()!
defer { mpv_terminate_destroy(handle) }
let player = Player()
let metal = CommandLine.arguments.contains("--metal")
for (name, value) in ["vo":metal ? "libmpv" : "null", "audio":"no", "config":"no", "load-scripts":"no",
                      "pause":"yes", "screenshot-sw":"yes", "screenshot-format":"jpg",
                      "screenshot-dir":CommandLine.arguments[1], "screenshot-template":"image-%n"] {
  precondition(mpv_set_option_string(handle, name, value) >= 0)
}
precondition(mpv_initialize(handle) >= 0)
let layer = metal ? CAMetalLayer() : nil
var render: OpaquePointer?
if let layer {
  layer.device = MTLCreateSystemDefaultDevice()!
  layer.drawableSize = CGSize(width: 96, height: 48)
  var initParams = mpv_metal_init_params(layer: Unmanaged.passUnretained(layer).toOpaque(),
    metal_device: Unmanaged.passUnretained(layer.device! as AnyObject).toOpaque())
  var advanced: Int32 = 1
  "metal".withCString { api in
    withUnsafeMutablePointer(to: &initParams) { initPtr in
      withUnsafeMutablePointer(to: &advanced) { advancedPtr in
        var params = [mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: api)),
                      mpv_render_param(type: MPV_RENDER_PARAM_METAL_INIT_PARAMS, data: initPtr),
                      mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL, data: advancedPtr), mpv_render_param()]
        precondition(mpv_render_context_create(&render, handle, &params) >= 0)
      }
    }
  }
  precondition(mpv_set_property_string(handle, "midtones", "0") >= 0, "Requires updated Metal libmpv")
  player.mpv!.supportsMidtones = true
}
defer { if let render { mpv_render_context_free(render) } }
func draw() {
  guard let render else { return }
  autoreleasepool {
    var params = [mpv_render_param()]
    precondition(mpv_render_context_render(render, &params) >= 0)
  }
}
func command(_ args: [String]) {
  let strings = args.map { strdup($0) }
  defer { strings.forEach { free($0) } }
  var pointers = strings.map { UnsafePointer<CChar>($0) } + [nil]
  precondition(mpv_command_async(handle, 1, &pointers) >= 0)
}
func wait(_ id: mpv_event_id) -> mpv_event {
  let deadline = Date(timeIntervalSinceNow: 8)
  while Date() < deadline {
    if let render, mpv_render_context_update(render) != 0 { draw() }
    let event = mpv_wait_event(handle, 0.005)!.pointee
    precondition(event.error >= 0, "mpv event \(event.event_id) error \(event.error)")
    if event.event_id == id { return event }
  }
  fatalError("mpv timed out waiting for \(id)")
}
func capture(_ hdr: Bool) throws -> [Float] {
  draw()
  command(["screenshot", "subtitles"])
  let saved = Controller.screenshotURL(from: wait(MPV_EVENT_COMMAND_REPLY))!
  precondition(saved.pathExtension == (hdr ? "png" : "jpg"))
  if !hdr { return [] }
  let item = Utility.screenshotPasteboardItem(at: saved) as! NSPasteboardItem
  guard let payload = item.data(forType: .png) else { fatalError("Missing PNG data. Available \(item.types)") }
  let file = try Data(contentsOf: saved)
  precondition(payload == file)
  let source = CGImageSourceCreateWithData(payload as CFData, nil)!
  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
  precondition(image.width == 192 && image.height == 96)
  precondition(image.bitsPerComponent == 16 && image.colorSpace?.isHDR() == true)
  let context = CGContext(data: nil, width: 192, height: 96, bitsPerComponent: 32, bytesPerRow: 192*16,
    space: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!,
    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGBitmapInfo.floatComponents.rawValue |
                CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.draw(image, in: CGRect(x: 0, y: 0, width: 192, height: 96))
  let pixels = context.data!.assumingMemoryBound(to: Float.self)
  return [24, 72, 120, 168].map { pixels[4*(48*192+$0)+1] }
}
for (transfer, hdr) in [("smpte2084", true), ("arib-std-b67", true), ("bt709", false)] {
  let prim = hdr ? "bt2020" : "bt709", matrix = hdr ? "bt2020nc" : "bt709"
  let graph = "nullsrc=size=192x96:duration=1,format=yuv420p10le," +
    "geq=lum='if(lt(X,48),64,if(lt(X,96),300,if(lt(X,144),509,723)))':cb=512:cr=512," +
    "setparams=range=limited:color_primaries=\(prim):color_trc=\(transfer):colorspace=\(matrix)"
  command(["loadfile", "av://lavfi:" + graph])
  _ = wait(MPV_EVENT_PLAYBACK_RESTART)
  let gamma = mpv_get_property_string(handle, "video-params/gamma")!
  player.sourceIsHDR = ["pq", "hlg"].contains(String(cString: gamma))
  if metal {
    precondition(mpv_set_property_string(handle, "target-trc", hdr ? String(cString: gamma) : "auto") >= 0)
    precondition(mpv_set_property_string(handle, "target-prim", hdr ? "bt.2020" : "auto") >= 0)
  }
  mpv_free(gamma)
  precondition(player.sourceIsHDR == hdr)
  precondition(player.mpv!.screenshotSettings().software == !(metal && hdr))
  let values = try capture(hdr)
  if !hdr { continue }
  precondition(values[0] < 0.0001 && values[1] < values[2] && values[2] < values[3] && values[3] > 1, "clipped \(values)")
  print(transfer, values)
  if metal && transfer == "smpte2084" {
    var previous = values
    for amount in [50, 100, 0] {
      precondition(mpv_set_property_string(handle, "midtones", String(amount)) >= 0)
      let next = try capture(true)
      if amount == 0 {
        precondition(next == values, "Reset did not restore the PQ signal")
      } else {
        precondition(next[0] == values[0] && next[1] > previous[1] && next[2] > previous[2])
        precondition(abs(next[3] - values[3]) < 0.01, "Changed a protected highlight")
      }
      print("Midtones", amount, next)
      previous = next
    }
  }
}
if metal {
  precondition(mpv_observe_property(handle, 2, "midtones-current", MPV_FORMAT_INT64) >= 0)
  func set(_ option: String, _ value: Int) {
    precondition(mpv_set_property_string(handle, option, String(value)) >= 0)
  }
  func current() -> Int {
    var amount: Int64 = -1
    precondition(mpv_get_property(handle, "midtones-current", MPV_FORMAT_INT64, &amount) >= 0)
    return Int(amount)
  }
  func expectPaused(_ expected: Int) {
    draw()
    let deadline = Date(timeIntervalSinceNow: 2)
    while Date() < deadline {
      if mpv_render_context_update(render!) != 0 { draw() }
      let event = mpv_wait_event(handle, 0.005)!.pointee
      precondition(event.error >= 0)
      guard event.event_id == MPV_EVENT_PROPERTY_CHANGE, event.reply_userdata == 2,
            let property = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
            property.format == MPV_FORMAT_INT64,
            property.data?.load(as: Int64.self) == Int64(expected) else { continue }
      precondition(current() == expected)
      return
    }
    fatalError("No paused meter update for \(expected)")
  }
  func step() -> Int {
    // The playback clock can advance before the new picture arrives.
    let present = UInt64(MPV_RENDER_FRAME_INFO_PRESENT.rawValue)
    let reused = UInt64(MPV_RENDER_FRAME_INFO_REDRAW.rawValue | MPV_RENDER_FRAME_INFO_REPEAT.rawValue)
    command(["frame-step"])
    let deadline = Date(timeIntervalSinceNow: 2)
    repeat {
      if mpv_render_context_update(render!) != 0 {
        var info = mpv_render_frame_info()
        withUnsafeMutablePointer(to: &info) { ptr in
          let param = mpv_render_param(type: MPV_RENDER_PARAM_NEXT_FRAME_INFO, data: ptr)
          precondition(mpv_render_context_get_info(render!, param) >= 0)
        }
        draw()
        if info.flags & (present | reused) == present { return current() }
      }
      precondition(mpv_wait_event(handle, 0.002)!.pointee.error >= 0)
    } while Date() < deadline
    fatalError("Frame step timed out")
  }

  for (transfer, target) in [("smpte2084", "pq"), ("arib-std-b67", "hlg"), ("bt709", "auto")] {
    let hdr = target != "auto"
    let prim = hdr ? "bt2020" : "bt709", matrix = hdr ? "bt2020nc" : "bt709"
    // Dark, one bright flash, dark, sustained daylight, then dark again.
    // Keep 1/12 of the image for a protected highlight and true black.
    let scene = "if(eq(N,2)+between(N,5,8),680,205)"
    let graph = "nullsrc=size=192x96:duration=2:rate=24,format=yuv420p10le," +
      "geq=lum='if(between(X,20,27),64,if(between(X,164,171),723,\(scene)))':cb=512:cr=512," +
      "setparams=range=limited:color_primaries=\(prim):color_trc=\(transfer):colorspace=\(matrix)"
    command(["loadfile", "av://lavfi:" + graph])
    _ = wait(MPV_EVENT_PLAYBACK_RESTART)
    precondition(mpv_set_property_string(handle, "target-trc", target) >= 0)
    precondition(mpv_set_property_string(handle, "target-prim", hdr ? "bt.2020" : "auto") >= 0)
    player.sourceIsHDR = hdr
    set("midtones", 19)
    set("midtones-auto", 1)
    draw()
    let dark = current()
    precondition((50...100).contains(dark), "\(transfer) dark frame \(dark)")
    if target == "pq" {
      let automatic = try capture(true)
      precondition(current() == dark)
      set("midtones", dark)
      set("midtones-auto", 0)
      let manual = try capture(true)
      precondition(automatic == manual, "Screenshot and applied Midtones differ")
      set("midtones", 19)
    }
    set("midtones-limit", 27)
    set("midtones-auto", 2)
    expectPaused(27)
    set("midtones-limit", 0)
    expectPaused(0)
    set("midtones-auto", 0)
    expectPaused(19)
    set("midtones-auto", 1)
    draw()
    let levels = [current()] + (1...11).map { _ in step() }
    print("Auto", transfer, levels)
    precondition(levels[0...4].allSatisfy { $0 == dark }, "Reacted to one flash \(levels)")
    precondition(levels[6...8].allSatisfy { $0 == 0 } && levels[10] == dark, "Missed cut \(levels)")
    set("midtones-auto", 0)
    set("midtones-limit", 50)
    set("midtones", 0)
  }
}
print("PASS: HDR screenshot, intact PNG payload and SDR format restoration")
'''
fixture = fixture.replace("// FORMAT", section("Preference", "  enum ScreenshotFormat:", "  enum HardwareDecoderOption:")
                          .replace("InitializingFromKey, ", "").replace("Preference.integer(for: key)", "0"))
fixture = fixture.replace("// SOURCE", section("PlaybackInfo", "  var sourceIsHDR =", "  var hdrAvailable:"))
fixture = fixture.replace("// ITEM", section("Utility", "  static func screenshotPasteboardItem", "\n  /// Make sure"))
fixture = fixture.replace("// CAPTURE", section("MPVController", "  private func screenshotSettings", "  private var readAheadSeconds")
                          .replace("private func screenshotSettings", "func screenshotSettings"))
with tempfile.TemporaryDirectory(prefix="yina-hdr-screenshot-") as temp:
    path = Path(temp)
    (path / "main.swift").write_text(fixture)
    (path / "bridge.h").write_text("#include <mpv/client.h>\n#include <mpv/render.h>\n#include <mpv/render_mtl.h>\n")
    search = [arg for folder in dict.fromkeys([lib.parent, root / "deps/lib"])
              for arg in ("-Xlinker", "-rpath", "-Xlinker", folder)]
    subprocess.run(["xcrun", "swiftc", "-D", "IINA_ENABLE_METAL_RENDERER", "-I", root / "deps/include",
                    "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", path / "modules"),
                    "-import-objc-header", path / "bridge.h", root / "yina/MPVNode.swift", path / "main.swift",
                    lib, *search, "-o", path / "probe"], check=True)
    subprocess.run([path / "probe", path] + (["--metal"] if args.metal else []), check=True, timeout=30)
