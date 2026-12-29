#!/usr/bin/env python3
"""Exercise production close checkpoint ordering with delayed engine replies."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "yina/PlayerCore.swift").read_text()
start = source.index("  private func savePlaybackPosition(")
end = source.index("\n  func getGeometry()", start)
method = source[start:end].replace("  private func savePlaybackPosition(", "  func savePlaybackPosition(", 1)
stub = r'''
import Foundation
enum WelcomeMovieDiscovery {
  static func recordPlayback(url: URL, position: Double?, duration: Double?, completed: Bool) {}
}
enum ShowCardPicture { static let properties = ["brightness", "contrast", "saturation", "gamma", "hue"] }
enum WelcomeArtworkRequest {
  static var stops: [Double] = []
  static let videoProperties: [String] = []
  static func canCapture(_ values: [String: Any]) -> Bool { false }
  static func cacheClosingFrame(url: URL, key: String, position: Double, duration: Double?, capture: Bool?) {
    stops.append(position)
  }
}
struct VideoTime { var second: Double; init(second: Double) { self.second = second }; init(_ value: Double) { second = value } }
struct Media: Equatable { let serial: Int }
extension Engine {
  func closingCardCapture(forMedia identity: Media) -> Bool { fatalError("Unknown color metadata") }
}
struct Checkpoint { var generation: UInt64 = 0 }
struct Transport { var generation: UInt64 = 1; var eof = false; var media: Media? = Media(serial: 1) }
enum MPVProperty { static let path = "path", timePos = "time-pos", duration = "duration" }
enum Preference {
  enum Key { case iinaLastPlayedFilePath, iinaLastPlayedFilePosition }
  static var savedURL: URL?, savedPosition: Double?
  static func url(for key: Key) -> URL? { savedURL }
  static func double(for key: Key) -> Double { savedPosition ?? 0 }
  static func set(_ value: URL, for key: Key) { savedURL = value }
  static func set(_ value: Double, for key: Key) { savedPosition = value }
}
struct State { var loaded = true }
final class Info {
  var state = State(), currentURL: URL? = URL(fileURLWithPath: "/fixture/a.mp4")
  var videoPosition: VideoTime? = VideoTime(second: 6), videoDuration: VideoTime? = VideoTime(second: 30)
  var justStartedFile = false
  var mpvMd5: String? = "fixture"
  var picture: [String: Any] = [:]
  func rememberCardPicture(_ values: [String: Any] = [:]) { picture = values }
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
  var closingProgressDirectory: URL?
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
  var renamedResume: (url: URL, position: Double)?
  let info = Info(), mpv = Engine(), sharedShow: Shared? = nil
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
    core.mpv.properties["contrast"] = 12
    core.savePlaybackPosition { done = true }
    core.transport.media = nil // stop invalidates UI transport before the engine replies
    core.mpv.asyncClient.flush?(0)
    core.mpv.reply()
    precondition(core.info.picture["contrast"] as? Int == 12)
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

    let unavailable = Core()
    unavailable.mpv.properties.removeValue(forKey: "time-pos")
    unavailable.savePlaybackPosition {}
    unavailable.mpv.asyncClient.flush?(0)
    unavailable.mpv.reply()
    precondition(unavailable.mpv.asyncClient.commands.isEmpty,
                 "An unavailable final time must leave the observed bookmark intact")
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
    precondition(WelcomeArtworkRequest.stops == [18, 18],
                 "Only confirmed engine positions may replace the Welcome picture")
    let quitting = Core()
    let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    quitting.mpv.closingProgressDirectory = directory
    var stopped = false
    quitting.savePlaybackPosition(background: true) { stopped = true }
    quitting.mpv.asyncClient.flush?(0)
    quitting.mpv.reply()
    precondition(!stopped && quitting.mpv.asyncClient.commands.isEmpty)
    Utility.allowWrite.signal()
    let deadline = Date(timeIntervalSinceNow: 2)
    while !stopped && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    let result = try! String(contentsOf: directory.appendingPathComponent("FIXTURE"), encoding: .utf8)
    precondition(stopped && result == "start=18.0\n" && quitting.mpv.asyncClient.commands.count == 1)
    print("PASS: quit returns before disk access and drains the fallback before the final writer")
    print("PASS: final engine position, stale reply fencing, EOF, disabled resume and close/quit overlap")
  }
}
'''
with tempfile.TemporaryDirectory(prefix="yina-close-position-", dir="/private/tmp") as directory:
    scratch = Path(directory)
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    fixture = scratch / "fixture.swift"
    utility_source = (root / "yina/Utility.swift").read_text()
    i = utility_source.index("  static func saveClosingProgress(")
    writer = utility_source[i:utility_source.index("\n  }", i) + len("\n  }")]
    gated = writer.replace("    let file =", """    precondition(!Thread.isMainThread)
    if seconds == 6 { precondition(allowWrite.wait(timeout: .now() + 2) == .success) }
    let file =""")
    fixture.write_text(stub + method + test + "\nenum Utility {\nstatic let allowWrite = DispatchSemaphore(value: 0)\n" + gated +
                       "\nstatic func playbackProgressFromWatchLater(_ key: String, in directory: URL) -> VideoTime? { nil }\n}")
    binary = scratch / "probe"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", str(scratch / "modules")),
                    str(fixture), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)

# Repeat the production close method against bundled libmpv and reopen the same
# generated file in a new core. All outputs live in the excluded scratch dir.
import hashlib
with tempfile.TemporaryDirectory(prefix="yina-close-mpv-", dir="/private/tmp") as directory:
    scratch = Path(directory)
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    media = scratch / "episode-1.y4m"
    # Eight frames per second makes the fractional stop positions exact frame boundaries.
    frame = b"FRAME\n" + bytes(16 * 16 + 2 * 8 * 8)
    media.write_bytes(b"YUV4MPEG2 W16 H16 F8:1 Ip A1:1 C420jpeg\n" + frame * (30 * 8))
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
  func loadFile(_ path: String, options: [String: String], completion: @escaping (Int32) -> Void) {
    let start = options["start"].map { ["replace", "-1", "start=" + $0] } ?? []
    command(["loadfile", path] + start, completion: completion)
  }
}
final class Engine {
  var closingProgressDirectory: URL?
  let asyncClient = Client()
  var pending: (([String: Any]) -> Void)?
  func getStringsAsync(_ names: [String], completion: @escaping ([String: String]) -> Void) {
    var values: [String: String] = [:]
    for name in names {
      if let value = mpv_get_property_string(asyncClient.handle, name) {
        values[name] = String(cString: value)
        mpv_free(value)
      }
    }
    completion(values)
  }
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
  static func open(_ path: String, watch: String, fallback: Core? = nil) -> OpaquePointer {
    let handle = mpv_create()!
    for (key, value) in ["config": "no", "load-scripts": "no", "vo": "null", "ao": "null",
                         "pause": "yes", "keep-open": "always", "save-position-on-quit": "yes",
                         "watch-later-dir": watch] {
      precondition(mpv_set_option_string(handle, key, value) >= 0)
    }
    precondition(mpv_initialize(handle) >= 0)
    if let fallback {
      fallback.mpv.asyncClient.handle = handle
      fallback.loadWithResumeFallback(path, generation: fallback.transport.generation) { precondition($0 >= 0) }
    } else {
    precondition(mpv_command_string(handle, "loadfile \"\(path)\"") >= 0)
    }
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
    core.info.mpvMd5 = CommandLine.arguments[3]
    precondition(core.info.mpvMd5 != nil)
    let checkpoint = URL(fileURLWithPath: watch).appendingPathComponent(core.info.mpvMd5!)
    // mpv can keep per-file options without saving a start position.
    try! "aid=1\n".write(to: checkpoint, atomically: true, encoding: .utf8)
    let reopened = open(path, watch: watch, fallback: core)
    let resumed = position(reopened)
    precondition(abs(resumed - 18) < 0.1, "Actual \(resumed). Normal close must reopen at the final engine position")
    precondition(mpv_set_property_string(reopened, "save-position-on-quit", "no") >= 0)
    precondition(mpv_command_string(reopened, "stop") >= 0)
    mpv_terminate_destroy(reopened)
    precondition(!FileManager.default.fileExists(atPath: watch + "/" + core.info.mpvMd5!))
    try! "start=12.000000\n".write(to: checkpoint, atomically: true, encoding: .utf8)
    core.renamedResume = (core.info.currentURL!, 23.5)
    let native = open(path, watch: watch, fallback: core)
    precondition(abs(position(native) - 12) < 0.1, "A valid native position takes precedence, including a rewind")
    precondition(mpv_set_property_string(native, "save-position-on-quit", "no") >= 0)
    precondition(mpv_command_string(native, "stop") >= 0)
    mpv_terminate_destroy(native)
    let consumed = open(path, watch: watch, fallback: core)
    precondition(abs(position(consumed) - 18) < 0.1, "Missing native checkpoint must use the final close position")
    mpv_terminate_destroy(consumed)
    if FileManager.default.fileExists(atPath: checkpoint.path) { try! FileManager.default.removeItem(at: checkpoint) }
    Preference.savedURL = nil
    core.renamedResume = (core.info.currentURL!, 19.375)
    let renamed = open(path, watch: watch, fallback: core)
    precondition(abs(position(renamed) - 19.375) < 0.01 && core.renamedResume == nil)
    mpv_terminate_destroy(renamed)
    // Close while mpv is stalled, then close another episode before returning.
    func stalledClose(_ episode: String, key: String, at seconds: Double) {
      let stalled = Core()
      stalled.info.currentURL = URL(fileURLWithPath: episode)
      stalled.info.videoPosition = VideoTime(seconds)
      stalled.info.mpvMd5 = key
      stalled.mpv.closingProgressDirectory = URL(fileURLWithPath: watch)
      stalled.savePlaybackPosition {}
      // Simulate termination before flushLatest or the final time-pos reply.
    }
    let other = path + ".second.y4m"
    try! FileManager.default.copyItem(atPath: path, toPath: other)
    try! "start=2.000000\naid=1\n".write(to: checkpoint, atomically: true, encoding: .utf8)
    stalledClose(path, key: core.info.mpvMd5!, at: 19.375)
    stalledClose(other, key: CommandLine.arguments[4], at: 8.625)
    for (episode, key, expected) in [(path, core.info.mpvMd5!, 19.375), (other, CommandLine.arguments[4], 8.625)] {
      let fresh = Core()
      fresh.info.currentURL = URL(fileURLWithPath: episode)
      fresh.info.mpvMd5 = key
      let recovered = open(episode, watch: watch, fallback: fresh)
      let actual = position(recovered)
      precondition(abs(actual - expected) < 0.01, "Stalled close reopened at \(actual), expected \(expected)")
      mpv_terminate_destroy(recovered)
    }
    print("PASS: native rewind, missing and options-only checkpoints, and exact stalled-close recovery across two files")
  }
}
'''
    fixture = scratch / "real.swift"
    start = source.index("  private func loadWithResumeFallback(")
    fallback = source[start:source.index("\n  }", start) + len("\n  }")].replace("private func", "func", 1)
    utility_source = (root / "yina/Utility.swift").read_text()
    i = utility_source.index("  static func playbackProgressFromWatchLater(")
    reader = utility_source[i:utility_source.index("\n  }", i) + len("\n  }")]
    utility = "enum Utility { static var watchLaterURL: URL { fatalError() }\n" + reader + "\n" + writer + "\n}"
    fixture.write_text(utility + "\n" + real_stub + method + "\n" + fallback + real_test)
    binary = scratch / "real"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path", os.environ.get("SWIFT_MODULE_CACHE_PATH", str(scratch / "modules")),
                    "-I", str(root / "deps/include"), "-import-objc-header", str(header), str(root / "yina/StreamReader.swift"), str(root / "yina/PlaybackResume.swift"), str(fixture),
                    str(root / "deps/lib/libmpv.2.dylib"), "-Xlinker", "-rpath", "-Xlinker",
                    str(root / "deps/lib"), "-o", str(binary)], check=True)
    subprocess.run([str(binary), str(media), str(watch), hashlib.md5(str(media).encode()).hexdigest().upper(), hashlib.md5((str(media) + ".second.y4m").encode()).hexdigest().upper()], check=True, timeout=15)
