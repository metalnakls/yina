#!/usr/bin/env python3
"""Exercise the production immediate-open and fullscreen synchronization paths."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "yina/PlayerCore.swift").read_text()


def method(signature, source=source):
    start = source.index(signature)
    opening = source.index("{", start)
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{": depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0: return source[start:index + 1]
    raise AssertionError(signature)


present = method("private func presentOpeningWindow(")
fullscreen_changed = method("func fullscreenChanged(")
check_unsynced = method("private func checkUnsyncedWindowOptions(")
controller = (root / "yina/MainWindowController.swift").read_text()
toolbar = method("func setWindowToolbar()", controller)
presentation = method("func window(_ window: NSWindow, willUseFullScreenPresentationOptions", controller)
assert "duration < Self.shortFileLoopThreshold" in source
assert "configureLoopModeForLoadedFile(shouldLoop: isManuallyOpenedShortFile)" in source
assert "isManuallyOpenedShortFile && !requestedOpeningFullscreen" in source

swift = r'''
import AppKit

enum MPVOption { enum Window { static let fullscreen = "fullscreen"; static let ontop = "ontop" } }
enum Preference {
  enum Key { case fullScreenWhenOpen, showExtensions, disableAnimations, compactUI }
  static var fullScreenWhenOpen = true
  static func bool(for key: Key) -> Bool { key == .fullScreenWhenOpen ? fullScreenWhenOpen : key == .showExtensions }
}
enum Utility {
  enum Media { case audio }
  static let supportedFileExt: [Media: [String]] = [.audio: ["wav"]]
}
struct NSWorkspace {
  static var shared = NSWorkspace()
  var accessibilityDisplayShouldReduceMotion = false
}
struct MockWelcome {
  var opensCardDirectly = false
  func ownsCardOpen(_ owner: PlayerCoreHarness, token: UInt64) -> Bool { token == 1 }
  func stageCardOpen(_ owner: PlayerCoreHarness, token: UInt64) -> Int? { 1 }
}
struct AppDelegate {
  static var shared = AppDelegate()
  var initialWindow: MockWelcome?
}
struct PlaybackState { var active = true }
final class PlaybackInfo { var state = PlaybackState() }
struct Transport { var isOpening = true }
enum StubValue { case flag(Bool) }
final class StubMPV {
  private(set) var flags = [String: Bool]()
  func setAsync(_ name: String, _ value: StubValue) { if case .flag(let value) = value { flags[name] = value } }
}
final class NativeWindow { var isVisible = false; var title = "" }
final class StubWindow {
  enum FS {
    case windowed, fullscreen, animating(toFullscreen: Bool)
    var isFullscreen: Bool {
      switch self { case .windowed: false; case .fullscreen: true; case .animating(let target): target }
    }
  }
  enum PiP { case notInPIP, inPIP }
  var window: NativeWindow? = NativeWindow()
  var fsState = FS.windowed
  var hasPendingPiPEntry = false
  var pipStatus = PiP.notInPIP
  var pendingShow = true
  var welcomePlayback: Int?
  func beginWelcomePlayback(_ source: Int) { welcomePlayback = source }
  var loaded = true
  var isOntop = false
  var toggleCount = 0
  var shows = 0
  func showWindow(_ sender: Any) { shows += 1; window?.isVisible = true }
  func toggleWindowFullScreen() {
    toggleCount += 1
    switch fsState {
    case .windowed: fsState = .animating(toFullscreen: true)
    case .fullscreen: fsState = .animating(toFullscreen: false)
    case .animating: break
    }
  }
  func setWindowFloatingOnTop(_ value: Bool, updateOnTopStatus: Bool) { isOntop = value }
}
final class PlayerCoreHarness {
  let mainWindow = StubWindow()
  let info = PlaybackInfo()
  let mpv = StubMPV()
  var transport = Transport()
  var requestedOpeningFullscreen = false
  var disableWindowAnimation = false
  var mediaPreparationPending = false
  var presentedPreparation: UInt64?
  var mediaPreparationGeneration: UInt64 = 1
  var keepCurrentFileWindowed = false
  func recordMediaOpeningStage(_ stage: String) {}
  func publishPlaybackActivity() {}
  __PRESENT__
  __FULLSCREEN__
  __SYNC__
  func present(_ url: URL) { presentOpeningWindow(url) }
  func sync(_ fs: Bool) { checkUnsyncedWindowOptions(fullscreen: fs, ontop: false) }
}
// Exercise the actual selector through AppKit's delegate protocol. An isolated
// layer tree cannot tell us whether the system pinned the whole toolbar.
final class PlayerWindow: NSWindowController, NSWindowDelegate {
  enum Status { case hidden }
  struct Sidebar { var status = Status.hidden }
  struct Sidebars { let leadingSidebar = Sidebar() }
  let sidebars = Sidebars()
  let fsState = StubWindow.FS.fullscreen
  __TOOLBAR__
  __PRESENTATION__
}
NSApplication.shared.setActivationPolicy(.prohibited)
let film = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 450),
                    styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                    backing: .buffered, defer: false)
let controller = PlayerWindow(window: film)
film.delegate = controller
controller.setWindowToolbar()
film.contentView?.superview?.layoutSubtreeIfNeeded()
let button = film.standardWindowButton(.closeButton)!
precondition(!film.isVisible && film.toolbar != nil && film.toolbarStyle == .unified)
precondition(button.superview!.bounds.height >= 52 && button.frame.midY >= 26)
let proposed: NSApplication.PresentationOptions = [.fullScreen, .autoHideMenuBar, .autoHideDock]
let options = film.delegate!.window!(film, willUseFullScreenPresentationOptions: proposed)
precondition(options == proposed.union(.autoHideToolbar), "A pinned toolbar leaves a strip over the film")
let plain = film.delegate!.window!(film, willUseFullScreenPresentationOptions: .fullScreen)
precondition(plain.contains([.fullScreen, .autoHideToolbar]))
precondition(film.titlebarAppearsTransparent && film.titlebarSeparatorStyle == .none && !film.isVisible)
print("PASS: native fullscreen toolbar keeps full controls and requests rollover")
let short = PlayerCoreHarness()
short.present(URL(fileURLWithPath: "/tmp/short.mkv"))
precondition(short.mainWindow.shows == 1 && short.mainWindow.window?.title == "short.mkv")
precondition(short.requestedOpeningFullscreen && short.mainWindow.toggleCount == 1,
             "short videos must follow fullscreen-on-open before file loading")
short.sync(false)
short.fullscreenChanged(false)
precondition(short.mainWindow.toggleCount == 1, "stale mpv fullscreen state reversed startup")
short.mainWindow.fsState = .fullscreen
short.fullscreenChanged(true)
short.mainWindow.toggleWindowFullScreen()
short.fullscreenChanged(false)
precondition(short.mainWindow.toggleCount == 2, "manual fullscreen exit was reversed")
short.mainWindow.fsState = .windowed
short.fullscreenChanged(false)
precondition(short.mainWindow.toggleCount == 2, "finished manual exit was reversed")
short.transport.isOpening = false
short.fullscreenChanged(true)
precondition(short.mainWindow.toggleCount == 3, "later manual enter stopped working")
AppDelegate.shared.initialWindow = MockWelcome()
let card = PlayerCoreHarness()
card.mediaPreparationPending = true
card.presentedPreparation = 1
card.present(URL(fileURLWithPath: "/tmp/card.mkv"))
precondition(card.mainWindow.shows == 0 && card.presentedPreparation == nil)
card.mediaPreparationPending = false
card.present(URL(fileURLWithPath: "/tmp/card.mkv"))
card.fullscreenChanged(true)
precondition(card.mainWindow.shows == 1 && card.mainWindow.welcomePlayback != nil && card.mainWindow.toggleCount == 0)
AppDelegate.shared.initialWindow = MockWelcome(opensCardDirectly: true)
Preference.fullScreenWhenOpen = false
let direct = PlayerCoreHarness()
direct.mediaPreparationPending = true
direct.present(URL(fileURLWithPath: "/tmp/direct.mkv"))
precondition(direct.mainWindow.shows == 0)
direct.mediaPreparationPending = false
direct.present(URL(fileURLWithPath: "/tmp/direct.mkv"))
precondition(direct.mainWindow.shows == 1 && direct.mainWindow.welcomePlayback == nil && direct.mainWindow.toggleCount == 1)
let unrelated = PlayerCoreHarness()
unrelated.mediaPreparationGeneration = 2
unrelated.present(URL(fileURLWithPath: "/tmp/unrelated.mkv"))
precondition(unrelated.mainWindow.toggleCount == 0)
Preference.fullScreenWhenOpen = true
AppDelegate.shared.initialWindow = MockWelcome()
let motion = PlayerCoreHarness()
motion.disableWindowAnimation = true
motion.present(URL(fileURLWithPath: "/tmp/card.mkv"))
precondition(motion.mainWindow.welcomePlayback == nil && motion.mainWindow.toggleCount == 1)
AppDelegate.shared.initialWindow = nil
let pip = PlayerCoreHarness()
pip.mainWindow.hasPendingPiPEntry = true
pip.present(URL(fileURLWithPath: "/tmp/clip.mkv"))
precondition(pip.mainWindow.shows == 0 && pip.mainWindow.toggleCount == 0, "pending PiP showed a source window")
pip.mainWindow.hasPendingPiPEntry = false
pip.mainWindow.pipStatus = .inPIP
pip.present(URL(fileURLWithPath: "/tmp/clip.mkv"))
precondition(pip.mainWindow.shows == 0 && pip.mainWindow.toggleCount == 0, "active PiP showed a source window")
Preference.fullScreenWhenOpen = false
let windowed = PlayerCoreHarness()
windowed.present(URL(fileURLWithPath: "/tmp/clip.mkv"))
precondition(windowed.mainWindow.shows == 1 && windowed.mainWindow.toggleCount == 0)
print("PASS: immediate open honors fullscreen, PiP and later manual transitions; short-file looping remains")
'''.replace("__PRESENT__", present).replace("__FULLSCREEN__", fullscreen_changed).replace("__SYNC__", check_unsynced)
swift = swift.replace("__TOOLBAR__", toolbar).replace("__PRESENTATION__", presentation)

with tempfile.TemporaryDirectory(prefix="yina-fullscreen-smoke-", dir="/private/tmp") as directory:
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    subprocess.run(["tmutil", "isexcluded", directory], check=True)
    path = Path(directory) / "main.swift"
    path.write_text(swift)
    binary = Path(directory) / "probe"
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", directory, str(path), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
