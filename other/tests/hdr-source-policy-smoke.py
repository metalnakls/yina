#!/usr/bin/env python3
"""Run production HDR classification and option policy without launching yina."""
import pathlib
import subprocess
import tempfile

source = pathlib.Path("yina/VideoView.swift").read_text()
start = source.index("private struct HDRPlaybackPolicy")
classification = source[start:source.index("extension VideoView", start)]
start = source.index("  private func setToneMappingForHDR(passthrough: Bool) {")
end = source.index("\n  /// Return the output peak", start)
policy = source[start:end].replace("private func", "func", 1)

start = source.index('    let transfer = edrSourceMetadata[MPVProperty.videoParamsGamma]')
end = source.index('\n#else', start)
transfer_policy = "  func applyTransfer() {\n" + source[start:end] + "\n  }\n"

harness = r'''
import Foundation

enum Level { case warning, error }
enum MPVProperty {
  static let videoParamsGamma = "gamma", videoParamsPrimaries = "primaries", videoParamsSigPeak = "peak"
}
enum MPVOption {
  enum GPURendererOptions {
    static let inverseToneMapping = "inverse", targetPeak = "peak", toneMapping = "algorithm", targetTrc = "transfer"
  }
}
enum Preference {
  enum Key { case enableToneMapping, toneMappingAlgorithm }
  enum ToneMappingAlgorithmOption { case auto }
  static func bool(for key: Key) -> Bool { true }
  static func `enum`<T>(for key: Key) -> T { ToneMappingAlgorithmOption.auto as! T }
}
final class MPV {
  var gamma: String?
  var primaries: String?
  var options: [String: String] = [:]
  init(_ gamma: String?, _ primaries: String?) { self.gamma = gamma; self.primaries = primaries }
  func getString(_ name: String) -> String? { name == "gamma" ? gamma : primaries }
  func getDouble(_ name: String) -> Double { 4 }
  func setFlag(_ name: String, _ value: Bool) { options[name] = value ? "yes" : "no" }
  func setString(_ name: String, _ value: String) { options[name] = value }
  func setStringToDefault(_ name: String) { options[name] = "default" }
}
final class Player {
  var mpv: MPV?
  init(_ mpv: MPV) { self.mpv = mpv }
}
final class Probe {
  let player: Player
  var lowPowerMode = false
  var edrSourceMetadata: [String: String] = [:]
  init(_ gamma: String?, _ primaries: String?) {
    player = Player(MPV(gamma, primaries))
    edrSourceMetadata[MPVProperty.videoParamsGamma] = gamma
    edrSourceMetadata[MPVProperty.videoParamsPrimaries] = primaries
  }
  func setRenderFlag(_ name: String, _ value: Bool) { player.mpv!.setFlag(name, value) }
  func setRenderString(_ name: String, _ value: String) { player.mpv!.setString(name, value) }
  func setRenderOptionToDefault(_ name: String) { player.mpv!.setStringToDefault(name) }
  func logHDR(_ value: String, level: Level = .warning) { }
  func toneMappingTargetPeak() -> String { "1600" }
''' + policy + transfer_policy + r'''
}
for (gamma, primaries) in [("pq", "bt.2020"), ("pq", "bt.709"),
                           ("hlg", "bt.2020"), ("hlg", "unknown")] {
  let probe = Probe(gamma, primaries)
  precondition(HDRPlaybackPolicy(transfer: gamma, displaySupportsEDR: true, enabled: true, expandSDR: true, lowPower: false)?.output == .nativeHDR, "HDR transfer must never enter SDR expansion")
  // Simulate a previous SDR-to-EDR source, then switch to native HDR.
  probe.player.mpv!.options = ["inverse": "yes", "peak": "1600", "algorithm": "reinhard"]
  probe.setToneMappingForHDR(passthrough: true)
  let nativePQ = ["inverse": "no", "peak": "auto", "algorithm": "clip"]
  precondition(probe.player.mpv!.options == (gamma == "pq" ? nativePQ :
    ["inverse": "no", "peak": "default", "algorithm": "default"]))
  probe.lowPowerMode = true
  probe.setToneMappingForHDR(passthrough: true)
  precondition(probe.player.mpv!.options == (gamma == "pq" ? nativePQ :
    ["inverse": "no", "peak": "auto", "algorithm": "auto"]))
  probe.applyTransfer()
  precondition(probe.player.mpv!.options["transfer"] == gamma, "Metal needs an explicit source PQ/HLG transfer")
}
for transfer: String? in [nil, "", "unknown", "auto"] {
  precondition(HDRPlaybackPolicy(transfer: transfer, displaySupportsEDR: true, enabled: true,
                                 expandSDR: true, lowPower: false) == nil)
}
for enabled in [false, true] {
  for supportsEDR in [false, true] {
    for lowPower in [false, true] {
      for expandSDR in [false, true] {
        for hdr in [false, true] {
          let policy = HDRPlaybackPolicy(transfer: hdr ? "pq" : "bt.1886", displaySupportsEDR: supportsEDR,
                                         enabled: enabled, expandSDR: expandSDR, lowPower: lowPower)!
          precondition(policy.sourceIsHDR == hdr)
          precondition(policy.available == (supportsEDR && (hdr || (expandSDR && !lowPower))))
          precondition((policy.output == .nativeHDR) == (hdr && supportsEDR && enabled))
          precondition((policy.output == .expandedSDR) == (!hdr && supportsEDR && enabled && expandSDR && !lowPower))
        }
      }
    }
  }
}
let fallback = Probe("pq", "bt.2020")
fallback.setToneMappingForHDR(passthrough: false)
precondition(fallback.player.mpv!.options["inverse"] == "no")
precondition(fallback.player.mpv!.options["peak"] == "1600", "HDR-to-SDR mapping must remain available")
print("PASS: HDR classification, SDR-to-HDR transition reset, native passthrough and SDR-display fallback")
'''
with tempfile.TemporaryDirectory(prefix="yina-hdr-policy-") as directory:
    root = pathlib.Path(directory)
    swift = root / "main.swift"
    binary = root / "probe"
    swift.write_text(classification + harness)
    subprocess.run(["xcrun", "swiftc", "-D", "IINA_ENABLE_METAL_RENDERER", "-module-cache-path", str(root / "modules"),
                    str(swift), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
