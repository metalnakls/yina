#!/usr/bin/env python3
"""Verify screenshot pixels and clipboard payloads without launching yina or touching the clipboard."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
lib = Path(os.environ.get("YINA_TEST_MPV_LIBRARY", root / "deps/lib/libmpv.2.dylib"))


def section(file, start, end):
    source = (root / "yina" / (file + ".swift")).read_text()
    first = source.index(start)
    return source[first:source.index(end, first)]


fixture = r'''
import Cocoa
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
for (name, value) in ["vo":"null", "audio":"no", "config":"no", "load-scripts":"no",
                      "pause":"yes", "screenshot-sw":"yes", "screenshot-format":"jpg",
                      "screenshot-dir":CommandLine.arguments[1], "screenshot-template":"image-%n"] {
  precondition(mpv_set_option_string(handle, name, value) >= 0)
}
precondition(mpv_initialize(handle) >= 0)
func command(_ args: [String]) {
  let strings = args.map { strdup($0) }
  defer { strings.forEach { free($0) } }
  var pointers = strings.map { UnsafePointer<CChar>($0) } + [nil]
  precondition(mpv_command_async(handle, 1, &pointers) >= 0)
}
func wait(_ id: mpv_event_id) -> mpv_event {
  while true {
    let event = mpv_wait_event(handle, 5)!.pointee
    precondition(event.event_id != MPV_EVENT_NONE && event.error >= 0, "mpv event \(event.event_id) error \(event.error)")
    if event.event_id == id { return event }
  }
}
for (transfer, hdr) in [("smpte2084", true), ("arib-std-b67", true), ("bt709", false)] {
  let prim = hdr ? "bt2020" : "bt709", matrix = hdr ? "bt2020nc" : "bt709"
  let graph = "nullsrc=size=192x96:duration=1,format=yuv420p10le," +
    "geq=lum='if(lt(X,64),300,if(lt(X,128),609,723))':cb=512:cr=512," +
    "setparams=range=limited:color_primaries=\(prim):color_trc=\(transfer):colorspace=\(matrix)"
  command(["loadfile", "av://lavfi:" + graph])
  _ = wait(MPV_EVENT_PLAYBACK_RESTART)
  let gamma = mpv_get_property_string(handle, "video-params/gamma")!
  player.sourceIsHDR = ["pq", "hlg"].contains(String(cString: gamma))
  mpv_free(gamma)
  precondition(player.sourceIsHDR == hdr)
  precondition(player.mpv!.screenshotSettings().software)
  player.mpv!.supportsMidtones = true
  precondition(player.mpv!.screenshotSettings().software == !hdr)
  player.mpv!.supportsMidtones = false
  command(["screenshot", "subtitles"])
  let saved = Controller.screenshotURL(from: wait(MPV_EVENT_COMMAND_REPLY))!
  precondition(saved.pathExtension == (hdr ? "png" : "jpg"))
  if !hdr { continue }
  let item = Utility.screenshotPasteboardItem(at: saved) as! NSPasteboardItem
  guard let payload = item.data(forType: .png) else { fatalError("Missing PNG data. Available \(item.types)") }
  let file = try Data(contentsOf: saved)
  precondition(payload == file)
  let source = CGImageSourceCreateWithData(payload as CFData, nil)!
  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
  precondition(image.bitsPerComponent == 16 && image.colorSpace?.isHDR() == true)
  let context = CGContext(data: nil, width: 192, height: 96, bitsPerComponent: 32, bytesPerRow: 192*16,
    space: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!,
    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGBitmapInfo.floatComponents.rawValue |
                CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.draw(image, in: CGRect(x: 0, y: 0, width: 192, height: 96))
  let pixels = context.data!.assumingMemoryBound(to: Float.self)
  let values = [32, 96, 160].map { pixels[4*(48*192+$0)+1] }
  precondition(values[0] < values[1] && values[1] < values[2] && values[2] > 1, "clipped \(values)")
  print(transfer, values)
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
    (path / "bridge.h").write_text("#include <mpv/client.h>\n")
    subprocess.run(["xcrun", "swiftc", "-D", "IINA_ENABLE_METAL_RENDERER", "-I", root / "deps/include",
                    "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", path / "modules"),
                    "-import-objc-header", path / "bridge.h", root / "yina/MPVNode.swift", path / "main.swift",
                    lib, "-Xlinker", "-rpath", "-Xlinker", lib.parent, "-o", path / "probe"], check=True)
    subprocess.run([path / "probe", path], check=True, timeout=30)
