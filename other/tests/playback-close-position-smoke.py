#!/usr/bin/env python3
"""Exercise production close checkpoint ordering with delayed engine replies."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "yina/PlayerCore.swift").read_text()
start = source.index("  private func savePlaybackPosition(")
end = source.index("\n  func getGeometry()", start)
method = source[start:end].replace("  private func savePlaybackPosition(", "  func savePlaybackPosition(", 1)
stub = r'''
import Foundation
struct VideoTime { var second: Double }
struct Media: Equatable { let serial: Int }
struct Checkpoint { var generation: UInt64 = 0 }
struct Transport { var eof = false; var media: Media? = Media(serial: 1) }
enum MPVProperty { static let path = "path", timePos = "time-pos", duration = "duration" }
enum Preference {
  enum Key { case iinaLastPlayedFilePath, iinaLastPlayedFilePosition }
  static var savedURL: URL?, savedPosition: Double?
  static func set(_ value: URL, for key: Key) { savedURL = value }
  static func set(_ value: Double, for key: Key) { savedPosition = value }
}
struct State { var loaded = true }
final class Info {
  var state = State(), currentURL: URL? = URL(fileURLWithPath: "/fixture/a.mp4")
  var videoPosition: VideoTime? = VideoTime(second: 6), videoDuration: VideoTime? = VideoTime(second: 30)
  var cached: Double?
  func setCachedVideoDurationAndProgress(_ path: String, _ value: (duration: Double?, progress: Double?)) { cached = value.progress }
}
@MainActor final class Shared {
  var generationToken = 1
  var saved: Double?
  func saveFinal(media: URL?, position: Double?, duration: Double?, sourceGeneration: Int) { saved = position }
}
final class Client {
  var flush: ((Int32) -> Void)?
  var commands: [[String]] = []
  func flushLatest(completion: @escaping (Int32) -> Void) { flush = completion }
  func command(_ args: [String], completion: @escaping (Int32) -> Void = { _ in }) { commands.append(args); completion(0) }
}
final class Engine {
  let asyncClient = Client()
  var properties: [String: Any] = ["path": "/fixture/a.mp4", "time-pos": 18.0, "duration": 30.0]
  var pending: (([String: Any]) -> Void)?
  func getPropertiesAsync(_ names: [String], forMedia identity: Media, completion: @escaping ([String: Any]) -> Void) {
    pending = { values in completion(values.filter { names.contains($0.key) }) }
  }
  func reply() { pending?(properties); pending = nil }
}
enum Logger { enum Level { case warning } }
final class Core {
  let info = Info(), mpv = Engine(), sharedShow = MainActor.assumeIsolated { Shared() }
  var playbackCheckpoint = Checkpoint()
  var transport = Transport(), cachedSavePositionOnQuit = true, isWaitingForRemoteMedia = false
  func finishSubtitleDissolve() {}
  func log(_ text: String, level: Logger.Level) {}
'''
test = r'''
}
@main enum Test {
  static func main() {
    let core = Core()
    var done = false
    core.savePlaybackPosition { done = true }
    core.transport.media = nil // stop invalidates UI transport before the engine replies
    core.mpv.asyncClient.flush?(0)
    core.mpv.reply()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    precondition(done, "Final save must finish after its engine barrier")
    precondition(Preference.savedPosition == 18 && core.info.cached == 18,
                 "Close fallback must use the final engine position, not stale UI time")
    precondition(core.mpv.asyncClient.commands == [["write-watch-later-config"]])
    Preference.savedPosition = nil
    let old = Core()
    old.savePlaybackPosition {}
    old.mpv.asyncClient.flush?(0)
    old.info.currentURL = URL(fileURLWithPath: "/fixture/b.mp4")
    old.playbackCheckpoint.generation += 1
    old.mpv.reply()
    precondition(Preference.savedPosition == nil && old.mpv.asyncClient.commands.isEmpty,
                 "Late replies must not save a replacement file")

    let completed = Core()
    completed.transport.eof = true
    completed.savePlaybackPosition {}
    precondition(completed.mpv.asyncClient.flush == nil && Preference.savedPosition == nil,
                 "Finished files must not recreate a close checkpoint")

    let disabled = Core()
    disabled.cachedSavePositionOnQuit = false
    disabled.savePlaybackPosition {}
    precondition(disabled.mpv.asyncClient.flush == nil && Preference.savedPosition == nil,
                 "Disabled resume must not save a checkpoint")

    let remote = Core()
    remote.isWaitingForRemoteMedia = true
    remote.info.videoPosition = VideoTime(second: 12)
    remote.savePlaybackPosition {}
    precondition(Preference.savedPosition == 12 && remote.mpv.asyncClient.flush == nil,
                 "Disconnected remote sessions must keep their last confirmed recovery position")
    Preference.savedPosition = nil

    let closing = Core()
    closing.savePlaybackPosition {}
    closing.info.state.loaded = false
    closing.savePlaybackPosition {} // app quit while the close save is pending
    precondition(Preference.savedPosition == nil, "Quit must not write an obsolete UI sample")
    closing.mpv.asyncClient.flush?(0)
    closing.mpv.reply()
    precondition(Preference.savedPosition == 18 && closing.mpv.asyncClient.commands.count == 1,
                 "The original close save must survive an overlapping quit")
    print("PASS: final engine position, stale reply fencing, EOF, disabled resume and close/quit overlap")
  }
}
'''
with tempfile.TemporaryDirectory(prefix="yina-close-position-", dir="/private/tmp") as directory:
    scratch = Path(directory)
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    fixture = scratch / "fixture.swift"
    fixture.write_text(stub + method + test)
    binary = scratch / "probe"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(scratch / "modules"),
                    str(fixture), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)

# Repeat the production close method against bundled libmpv and reopen the same
# generated file in a new core. All outputs live in the excluded scratch dir.
import wave
with tempfile.TemporaryDirectory(prefix="yina-close-mpv-", dir="/private/tmp") as directory:
    scratch = Path(directory)
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    media = scratch / "fixture.wav"
    with wave.open(str(media), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(8000)
        audio.writeframes(bytes(30 * 8000 * 2))
    watch = scratch / "watch_later"
    watch.mkdir()
    header = scratch / "mpv.h"
    header.write_text("#include <mpv/client.h>\n")
    engine = r'''
final class Client {
  var handle: OpaquePointer!
  var flush: ((Int32) -> Void)?
  func flushLatest(completion: @escaping (Int32) -> Void) { flush = completion }
  func command(_ args: [String], completion: @escaping (Int32) -> Void = { _ in }) {
    completion(mpv_command_string(handle, args.joined(separator: " ")))
  }
}
final class Engine {
  let asyncClient = Client()
  var pending: (([String: Any]) -> Void)?
  func getPropertiesAsync(_ names: [String], forMedia identity: Media, completion: @escaping ([String: Any]) -> Void) {
    let handle = asyncClient.handle!
    var result: [String: Any] = [:]
    if let path = mpv_get_property_string(handle, "path") {
      result["path"] = String(cString: path); mpv_free(path)
    }
    for key in ["time-pos", "duration"] {
      var value = 0.0
      if mpv_get_property(handle, key, MPV_FORMAT_DOUBLE, &value) >= 0 { result[key] = value }
    }
    pending = { _ in completion(result) }
  }
  func reply() { pending?([:]); pending = nil }
}
'''
    real_stub = stub[:stub.index("final class Client {")] + engine + stub[stub.index("enum Logger {"):]
    real_test = r'''
}
@main enum Test {
  static func open(_ path: String, watch: String) -> OpaquePointer {
    let handle = mpv_create()!
    for (key, value) in ["config": "no", "load-scripts": "no", "vo": "null", "ao": "null",
                         "pause": "yes", "keep-open": "always", "save-position-on-quit": "yes",
                         "watch-later-dir": watch] {
      precondition(mpv_set_option_string(handle, key, value) >= 0)
    }
    precondition(mpv_initialize(handle) >= 0)
    precondition(mpv_command_string(handle, "loadfile \"\(path)\"") >= 0)
    waitForRestart(handle)
    return handle
  }
  static func waitForRestart(_ handle: OpaquePointer) {
    let deadline = Date(timeIntervalSinceNow: 5)
    while Date() < deadline {
      if mpv_wait_event(handle, 0.05)!.pointee.event_id == MPV_EVENT_PLAYBACK_RESTART { return }
    }
    fatalError("No playback restart")
  }
  static func position(_ handle: OpaquePointer) -> Double {
    var value = 0.0
    precondition(mpv_get_property(handle, "time-pos", MPV_FORMAT_DOUBLE, &value) >= 0)
    return value
  }
  static func main() {
    let path = CommandLine.arguments[1], watch = CommandLine.arguments[2]
    let handle = open(path, watch: watch)
    precondition(mpv_command_string(handle, "seek 18 absolute+exact") >= 0)
    waitForRestart(handle)
    let core = Core()
    core.info.currentURL = URL(fileURLWithPath: path)
    core.info.videoPosition = VideoTime(second: 6) // delayed UI observation
    core.mpv.asyncClient.handle = handle
    var finished = false
    core.savePlaybackPosition { finished = true }
    core.transport.media = nil
    core.mpv.asyncClient.flush?(0)
    core.mpv.reply()
    precondition(finished && abs((Preference.savedPosition ?? 0) - 18) < 0.1)
    precondition(mpv_command_string(handle, "stop") >= 0)
    mpv_terminate_destroy(handle)
    let reopened = open(path, watch: watch)
    let resumed = position(reopened)
    precondition(abs(resumed - 18) < 0.1, "Normal close must reopen at the final engine position")
    mpv_terminate_destroy(reopened)
    print("PASS: bundled libmpv normal stop and new-core reopen at final position")
  }
}
'''
    fixture = scratch / "real.swift"
    fixture.write_text(real_stub + method + real_test)
    binary = scratch / "real"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(scratch / "modules"),
                    "-I", str(root / "deps/include"), "-import-objc-header", str(header), str(fixture),
                    str(root / "deps/lib/libmpv.2.dylib"), "-Xlinker", "-rpath", "-Xlinker",
                    str(root / "deps/lib"), "-o", str(binary)], check=True)
    subprocess.run([str(binary), str(media), str(watch)], check=True, timeout=15)
