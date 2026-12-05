import AppKit
import ScreenCaptureKit

private final class FilmWindow: NSWindow, NotchFullscreenHosting {
  let notchFullscreen = NotchFullscreen()
}

@MainActor private final class FullscreenProbe: NSObject, NSApplicationDelegate, NSWindowDelegate {
  private var window: FilmWindow?
  private var screen: NSScreen?
  private var originalFrame = CGRect.zero
  private var originalLevel = NSWindow.Level.normal
  private var failures: [String] = []
  private var entered = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    guard let screen = NSScreen.screens.first(where: { $0.auxiliaryTopLeftArea != nil }) else {
      failures.append("No display with a camera housing")
      finish()
    }
    self.screen = screen
    let frame = CGRect(x: screen.frame.midX - 175, y: screen.frame.midY - 125, width: 350, height: 250)
    let window = FilmWindow(contentRect: frame,
                            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
    self.window = window
    window.delegate = self
    window.title = "Fullscreen test"
    window.isReleasedWhenClosed = false
    window.collectionBehavior = [.fullScreenPrimary]
    window.backgroundColor = .systemTeal
    window.contentView?.wantsLayer = true
    window.contentView?.layer?.backgroundColor = NSColor.systemTeal.cgColor
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
    originalFrame = window.frame
    originalLevel = window.level
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      window.notchFullscreen.prepare(window: window, eligible: true, enabled: true)
      window.toggleFullScreen(nil)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 14) { [weak self] in
      self?.failures.append("Timed out waiting for fullscreen callbacks")
      self?.finish()
    }
  }

  func windowDidEnterFullScreen(_ notification: Notification) {
    guard !entered, let window, let screen else { return }
    entered = true
    window.notchFullscreen.update(window: window, eligible: true, enabled: true)
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(3))
      print("expanded \(window.frame), display \(screen.frame), level \(window.level.rawValue), active Space \(window.isOnActiveSpace)")
      if window.frame != screen.frame || window.level <= .mainMenu {
        failures.append("Window did not cover the fullscreen menu strip")
      }
      if CommandLine.arguments.contains("--sample") {
        for x in [screen.frame.midX - screen.frame.width / 4, screen.frame.midX + screen.frame.width / 4] {
          await checkPixel(at: x, on: screen)
        }
      }
      window.notchFullscreen.update(window: window, eligible: true, enabled: false)
      if !NotchFullscreen.isNativeTile(window.frame, screen: screen.frame, inset: screen.safeAreaInsets.top)
          || window.level != originalLevel {
        failures.append("Turning off full display height did not restore the native tile: \(window.frame), level \(window.level.rawValue)")
      }
      window.toggleFullScreen(nil)
    }
  }

  private func checkPixel(at x: CGFloat, on screen: NSScreen) async {
    guard let primary = NSScreen.screens.first else { return }
    let y = primary.frame.maxY - screen.frame.maxY + screen.safeAreaInsets.top / 2
    do {
      let image = try await SCScreenshotManager.captureImage(in: CGRect(x: x, y: y, width: 3, height: 3))
      let bitmap = NSBitmapImageRep(cgImage: image)
      let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
      print("sample at \(x), \(y): \(String(describing: color))")
      if let color, color.greenComponent - color.redComponent > 0.1 { return }
      failures.append("Expected teal video beside the camera at x=\(x)")
    } catch {
      failures.append("Screen capture failed: \(error.localizedDescription)")
    }
  }

  func windowWillExitFullScreen(_ notification: Notification) {
    if let window { window.notchFullscreen.restore(window: window, leavingSpace: true) }
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    if window?.frame != originalFrame { failures.append("Fullscreen exit did not restore the window frame") }
    finish()
  }

  private func finish() -> Never {
    if let window {
      window.notchFullscreen.restore(window: window, leavingSpace: true)
      window.close()
    }
    failures.forEach { print($0) }
    exit(failures.isEmpty ? 0 : 1)
  }
}

@main struct NotchTest {
  @MainActor static func main() {
    let frame = CGRect(x: -1512, y: 30, width: 1512, height: 982)
    let native = CGRect(x: -1512, y: 30, width: 1512, height: 945)
    guard NotchFullscreen.isNativeTile(native, screen: frame, inset: 37),
          !NotchFullscreen.isNativeTile(native, screen: frame, inset: 0),
          !NotchFullscreen.isNativeTile(native.insetBy(dx: 100, dy: 0), screen: frame, inset: 37),
          NotchFullscreen.installForPlayer() else {
      print("Fullscreen geometry or AppKit hook check failed")
      exit(1)
    }
    guard CommandLine.arguments.contains("--live") else { return }
    let app = NSApplication.shared
    let probe = FullscreenProbe()
    app.delegate = probe
    app.setActivationPolicy(.regular)
    withExtendedLifetime(probe) { app.run() }
  }
}
