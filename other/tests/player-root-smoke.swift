import Cocoa
import SwiftUI

@main struct PlayerRootSmoke {
  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                          styleMask: [.titled, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.minSize = NSSize(width: 285, height: 120)
    let video = VideoBackdropView()
    let container = NSView()
    container.translatesAutoresizingMaskIntoConstraints = false
    video.documentView = container
    NSLayoutConstraint.activate([
      container.leadingAnchor.constraint(equalTo: video.contentView.leadingAnchor),
      container.trailingAnchor.constraint(equalTo: video.contentView.trailingAnchor),
      container.topAnchor.constraint(equalTo: video.contentView.topAnchor),
      container.bottomAnchor.constraint(equalTo: video.contentView.bottomAnchor)
    ])
    let placeholder = PiPPlaceholderState()
    let overlay = PlayerOverlayCanvas()
    let host = NSHostingView(rootView: PlayerRootView(videoBackdrop: video, pipPlaceholder: placeholder, overlay: overlay))
    host.sizingOptions = []
    host.safeAreaRegions = []
    window.contentView = host
    let content = window.contentView!
    content.layoutSubtreeIfNeeded()
    precondition(video.window === window, "Video must attach before renderer initialization")
    func layout() {
      content.layoutSubtreeIfNeeded()
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
      content.layoutSubtreeIfNeeded()
    }
    for size in [NSSize(width: 640, height: 360), NSSize(width: 360, height: 640),
                 NSSize(width: 285, height: 507), NSSize(width: 800, height: 450)] {
      window.setContentSize(size)
      layout()
      precondition(abs(content.bounds.width - size.width) < 1 && abs(content.bounds.height - size.height) < 1,
                   "SwiftUI root must not impose a minimum playback size")
      precondition(video.window === window, "Video surface must attach to the player window")
      precondition(abs(video.bounds.width - size.width) < 1 && abs(video.bounds.height - size.height) < 1,
                   "Video surface must fill the window")
      precondition(abs(container.bounds.width - size.width) < 1 && abs(container.bounds.height - size.height) < 1,
                   "Native video container must fill the viewport")
    }
    let hit = content.hitTest(NSPoint(x: content.bounds.midX, y: content.bounds.midY))
    precondition(hit === video || hit?.isDescendant(of: video) == true, "Hidden PiP placeholder must not intercept video input")
    let button = NSButton(title: "control", target: nil, action: nil)
    button.translatesAutoresizingMaskIntoConstraints = false
    overlay.addSubview(button)
    let preferred = button.widthAnchor.constraint(equalToConstant: 460)
    preferred.priority = .dragThatCannotResizeWindow
    NSLayoutConstraint.activate([
      preferred,
      button.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, constant: -32),
      button.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 16),
      button.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -16),
      button.heightAnchor.constraint(equalToConstant: 30)
    ])
    layout()
    let controlPoint = content.superview!.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button)
    let controlHit = content.hitTest(controlPoint)
    precondition(controlHit === button || controlHit?.isDescendant(of: button) == true,
                 "Native controls must receive events through the SwiftUI overlay")
    placeholder.isVisible = true
    layout()
    button.isHidden = true
    let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: bitmap)
    var brightRows = Set<Int>()
    for y in 0..<bitmap.pixelsHigh {
      for x in 0..<bitmap.pixelsWide {
        if let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
           max(pixel.redComponent, pixel.greenComponent, pixel.blueComponent) > 0.4 {
          brightRows.insert(y)
        }
      }
    }
    let center = bitmap.pixelsHigh / 2
    precondition(brightRows.contains { abs($0 - center) < 15 }, "PiP symbol must be centered")
    precondition(brightRows.contains { $0 > center + 45 }, "PiP hint must render below the symbol")
    button.isHidden = false
    let placeholderHit = content.hitTest(NSPoint(x: content.bounds.midX, y: content.bounds.midY))
    precondition(placeholderHit !== video && placeholderHit?.isDescendant(of: video) != true,
                 "Visible PiP placeholder must cover the viewport")
    placeholder.isVisible = false
    content.layoutSubtreeIfNeeded()
    let restoredHit = content.hitTest(NSPoint(x: content.bounds.midX, y: content.bounds.midY))
    precondition(restoredHit === video || restoredHit?.isDescendant(of: video) == true,
                 "Closing PiP must return input to the video")
    let detached = NSView()
    container.addSubview(detached)
    let pip = NSViewController()
    pip.view = NSView()
    pip.view.addSubview(detached)
    precondition(detached.superview === pip.view, "PiP must take the same video view")
    window.setContentSize(NSSize(width: 360, height: 640))
    layout()
    precondition(detached.superview === pip.view, "SwiftUI layout must not reclaim a PiP-owned video")
    container.addSubview(detached)
    precondition(detached.superview === container, "Video must reattach to its original viewport")
    window.setContentSize(NSSize(width: 285, height: 507))
    layout()
    precondition(abs(content.bounds.width - 285) < 1, "Overlay constraints must not widen a portrait window")
    precondition(button.frame.width <= 253, "Overlay controls must yield to the viewport")
    precondition(!window.isVisible, "The fixture must never display a window")
    print("PASS: SwiftUI surface sizing, portrait resizing and video reattachment")
  }
}
