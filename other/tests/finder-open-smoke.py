#!/usr/bin/env python3
"""Exercise production launch routing and the Finder callback with recording boundaries.

Run from the repository root: python3 other/tests/finder-open-smoke.py
"""
import os
import pathlib
import subprocess
import tempfile

source = pathlib.Path("yina/AppDelegate.swift").read_text()
start = source.index("  func application(_ sender: NSApplication, openFiles filenames: [String]) {")
end = source.index("\n  /// Method to opt-in to secure restorable state.", start)
callback = source[start:end]
start = source.index("  func applicationDidFinishLaunching(")
end = source.index("  private func routeInitialWindow(", start)
launch = source[start:end]
assert launch.index("routeInitialWindow(") < launch.index("getReady()") < launch.index("startUpdater()")
assert "Timer.scheduledTimer" not in launch and "ShowCarouselRenderer.welcome" not in source
route = source[end:source.index("  func applicationDidBecomeActive(", end)]
action = source[source.index("  private func showWelcomeWindow("):source.index("  func applicationShouldAutomaticallyLocalize")]
action = action.replace(".$history", "")

harness = r'''
import Cocoa

let IINA_ENABLE_PLUGIN_SYSTEM = false
enum JavascriptPlugin {
  static var disabledMessages = 0
  static func showDisabledMessage() { disabledMessages += 1 }
}

final class RecordingApplication: NSApplication {
  var replies: [NSApplication.DelegateReply] = []
  override func reply(toOpenOrPrint reply: NSApplication.DelegateReply) {
    replies.append(reply)
  }
}

enum PlayerCore {
  static let activeOrNew = Resume()
  class Resume {
    var opened: [URL] = []
    func openURLsAsync(_ urls: [URL], history: [Entry]) { opened += urls }
  }
  static var batches: [[URL]] = []
  static var result: Int? = 1
  static var pending: [() -> Void] = []
  static func openURLsAsync(_ urls: [URL], completion: @escaping (Int?) -> Void) {
    batches.append(urls)
    let answer = result
    pending.append { completion(answer) }
  }
  static func finish() {
    let callbacks = pending
    pending.removeAll()
    callbacks.forEach { $0() }
  }
}
final class SettingsWindow {
  static let plugins = SettingsWindow()
  var packages: [URL] = []
  func installPlugin(localPackageURL: URL) { packages.append(localPackageURL) }
}
enum Utility {
  static var alerts: [String] = []
  static func showAlert(_ key: String) { alerts.append(key) }
}
enum Preference {
  enum Key { case actionAfterLaunch }
  enum ActionAfterLaunch: Int { case welcomeWindow, openPanel, none }
  static var action = ActionAfterLaunch.welcomeWindow
  static func integer(for key: Key) -> Int { action.rawValue }
}
enum AppEnvironment { static var isCleanStart = false }
struct Entry {
  let url: URL
  func detachedCopy() -> Entry { self }
}
final class HistoryController {
  static let shared = HistoryController()
  var entries: [Entry] = []
  func withLock<T>(_ body: ([Entry]) -> T) -> T { body(entries) }
}
final class AppDelegate: NSObject, NSApplicationDelegate {
  var handledOpenRequest = false
  var resumeOnLaunch = false
  var pendingURL: String?
  var isTerminating = false
  struct CLI { var isCommandLine = false }
  var commandLineStatus = CLI()
  var windows: [String] = []
  func menuNewWindow(_ sender: Any) { windows.append("welcome") }
  func openFile(_ sender: Any) { windows.append("panel") }
  func launch(_ ordinary: Bool? = true) {
    let info = ordinary.map { [NSApplication.launchIsDefaultUserInfoKey: NSNumber(value: $0)] }
    routeInitialWindow(Notification(name: NSApplication.didFinishLaunchingNotification, userInfo: info))
  }
  var isReady = false
  var shouldIgnoreOpenFile = false
  var readyCount = 0
  func getReady() { readyCount += 1; isReady = true }
''' + callback + route + action + r'''
}

// Drain the next main turn without waiting for a timer or activating a window.
func drain() {
  var finished = false
  DispatchQueue.main.async { finished = true }
  while !finished { _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
}

let app = RecordingApplication.shared as! RecordingApplication
app.setActivationPolicy(.prohibited)
let delegate = AppDelegate()
app.delegate = delegate
let files = ["/tmp/first clip.mp4", "/tmp/second clip.mkv"]

// Routing is immediate, but AppKit receives a reply only after asynchronous validation.
delegate.application(app, openFiles: files)
precondition(PlayerCore.batches == [files.map { URL(fileURLWithPath: $0) }])
delegate.launch()
precondition(delegate.handledOpenRequest && delegate.readyCount == 1)
precondition(app.replies.isEmpty, "Finder was acknowledged before validation finished")
PlayerCore.finish()
precondition(app.replies == [.success])
delegate.application(app, openFiles: [files[0]])
precondition(PlayerCore.batches.count == 2 && PlayerCore.batches[1].count == 1)
precondition(delegate.readyCount == 1)
PlayerCore.finish()

// CLI suppression consumes exactly one request, without retaining stale filenames.
delegate.shouldIgnoreOpenFile = true
delegate.application(app, openFiles: files)
precondition(!delegate.shouldIgnoreOpenFile && PlayerCore.batches.count == 2)
delegate.application(app, openFiles: [files[1]])
precondition(PlayerCore.batches.last == [URL(fileURLWithPath: files[1])])
PlayerCore.finish()

let beforePlugin = PlayerCore.batches.count
delegate.application(app, openFiles: ["/tmp/example.iinaplgz"])
precondition(SettingsWindow.plugins.packages.isEmpty && JavascriptPlugin.disabledMessages == 1)
precondition(PlayerCore.batches.count == beforePlugin && app.replies.last == .failure)

PlayerCore.result = 0
delegate.application(app, openFiles: ["/tmp/unsupported.exe"])
PlayerCore.finish()
precondition(app.replies.last == .failure && Utility.alerts == ["nothing_to_open"])
PlayerCore.result = nil // Blu-ray/playlist requests are handled without a count.
delegate.application(app, openFiles: ["/tmp/playlist.m3u"])
PlayerCore.finish()
precondition(app.replies.last == .success)
delegate.application(app, openFiles: [])
precondition(app.replies.count == 8 && app.replies.last == .success)

let welcome = AppDelegate(), unknown = AppDelegate(), nonDefault = AppDelegate()
welcome.launch()
precondition(welcome.windows == ["welcome"], "An ordinary launch must show Welcome synchronously")
unknown.launch(nil)
nonDefault.launch(false)
let lateLink = AppDelegate(), lateFinder = AppDelegate()
lateLink.launch(false)
lateLink.pendingURL = "yina://open"
lateFinder.launch(false)
lateFinder.application(app, openFiles: [files[0]])
let cli = AppDelegate(), link = AppDelegate(), quitting = AppDelegate()
cli.commandLineStatus.isCommandLine = true
cli.launch()
link.pendingURL = "yina://open"
link.launch()
quitting.launch(nil)
quitting.isTerminating = true
let command = AppDelegate(), lateFile = AppDelegate()
let latest = URL(fileURLWithPath: files[1])
HistoryController.shared.entries = [Entry(url: latest)]
command.resumeOnLaunch = true
command.launch()
precondition(unknown.windows.isEmpty && nonDefault.windows.isEmpty && PlayerCore.activeOrNew.opened.isEmpty)
drain()
precondition(nonDefault.windows == ["welcome"], "A false hint alone must not leave the app windowless")
precondition(PlayerCore.activeOrNew.opened == [latest])
lateFile.resumeOnLaunch = true
lateFile.launch()
lateFile.application(app, openFiles: [files[0]])
drain()
precondition(welcome.windows == ["welcome"] && unknown.windows == ["welcome"])
precondition([delegate, lateFinder, lateLink, cli, link, quitting, command, lateFile].allSatisfy { $0.windows.isEmpty })
precondition(PlayerCore.activeOrNew.opened == [latest], "A late explicit open must suppress Command-resume")
PlayerCore.finish()

let clean = AppDelegate(), empty = AppDelegate(), none = AppDelegate()
AppEnvironment.isCleanStart = true
clean.resumeOnLaunch = true
clean.launch(false)
drain()
precondition(clean.windows == ["welcome"] && PlayerCore.activeOrNew.opened == [latest])
AppEnvironment.isCleanStart = false
HistoryController.shared.entries = []
Preference.action = .openPanel
empty.resumeOnLaunch = true
empty.launch()
precondition(empty.windows.isEmpty)
drain()
precondition(empty.windows == ["panel"])
Preference.action = .none
none.launch()
drain()
precondition(none.windows.isEmpty)
print("PASS: immediate and deferred Welcome, explicit opens, CLI, Command-resume, launch preferences and Finder replies")
'''

with tempfile.TemporaryDirectory(prefix="yina-finder-open-") as temp:
    swift = pathlib.Path(temp) / "main.swift"
    binary = pathlib.Path(temp) / "finder-open-smoke"
    swift.write_text(harness)
    cache = os.environ.get("SWIFT_MODULE_CACHE_PATH", str(pathlib.Path(temp) / "ModuleCache"))
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", cache,
                    str(swift), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=15)
