import AppKit
import SwiftUI

// Isolate preference storage from the user's defaults. The controls and transport are production types.
enum AppEnvironment {
  static let domain = "yina-controls-\(UUID())"
  static let defaults = UserDefaults(suiteName: domain)!
}
enum Preference {
  enum Key: String {
    case disableAnimations, showSeekingThrobber, showBufferingThrobber, oscDissolveAppearDuration, oscDissolveDisappearDuration, oscDissolveBlurRadius
  }
  static func float(for key: Key) -> Float { AppEnvironment.defaults.float(forKey: key.rawValue) }
  static func bool(for key: Key) -> Bool { AppEnvironment.defaults.bool(forKey: key.rawValue) }
}
typealias PK = Preference.Key
enum OSCDesignMetrics { static let floatingHorizontalInset: CGFloat = 8; static let dockedTransportSpacing: CGFloat = 16 }
extension NSColor { static var mainSliderLoopKnob: NSColor { .systemGray } }

private let scale = 4
private struct Raster {
  let side: Int
  let pixels: [Float]

  init(points: CGFloat, draw: (CGContext) -> Void) {
    side = Int((points * CGFloat(scale)).rounded(.up))
    let width = side
    var buffer = [Float](repeating: 0, count: width * width * 4)
    buffer.withUnsafeMutableBytes { storage in
      let context = CGContext(data: storage.baseAddress, width: width, height: width,
        bitsPerComponent: 32, bytesPerRow: width * 16, space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        bitmapInfo: CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue |
          CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
      draw(context)
    }
    pixels = buffer
  }

  @MainActor init(content: some View, points: CGFloat) {
    let renderer = ImageRenderer(content: content)
    renderer.colorMode = .extendedLinear
    renderer.allowedDynamicRange = .high
    self.init(points: points) { context in
      renderer.render(rasterizationScale: CGFloat(scale)) { _, draw in draw(context) }
    }
  }

  var peak: Float {
    stride(from: 0, to: pixels.count, by: 4).map { pixels[$0] }.max()!
  }

  func ink(at white: Float) -> Set<Int> {
    Set((0..<(side * side)).filter { index in
      let p = index * 4
      return (0..<3).allSatisfy { pixels[p + $0] >= white * 0.75 }
    })
  }

  func center(of ink: Set<Int>) -> CGPoint {
    precondition(!ink.isEmpty, "Missing glyph")
    let xs = ink.map { $0 % side }, ys = ink.map { $0 / side }
    return CGPoint(x: CGFloat(xs.min()! + xs.max()! + 1) / CGFloat(2 * scale),
                   y: CGFloat(ys.min()! + ys.max()! + 1) / CGFloat(2 * scale))
  }
}

// SwiftUI supplies the real primitive action. The fixture can press it without opening a window.
@MainActor private final class Press { var perform: (() -> Void)? }
private struct ActionProbe: PrimitiveButtonStyle {
  let press: Press
  func makeBody(configuration: Configuration) -> some View {
    press.perform = configuration.trigger
    // Giving the label a frame forces SwiftUI to resolve the primitive style.
    return configuration.label.frame(width: 48, height: 48)
  }
}

@main private struct PlaybackControlTest {
  static let media = PlaybackTransport.Media(serial: 1, playlistEntry: 1)

  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    defer { AppEnvironment.defaults.removePersistentDomain(forName: AppEnvironment.domain) }
    AppEnvironment.defaults.register(defaults: ["showSeekingThrobber": true, "disableAnimations": true])

    let controls = PlaybackControls()
    var transport = PlaybackTransport()
    precondition(controls.button == .ready(.play))
    precondition(transport.fileStarted(media, pauseWhenOpen: false) && transport.fileLoaded(media) && transport.outputReady())
    controls.update(from: transport)
    precondition(controls.button == .ready(.pause))

    do {
      let view = PlaybackButton(controls: controls) {
        transport.setPaused(!transport.effectivePaused)
        controls.update(from: transport)
      }
      let host = PlaybackButtonHost(rootView: view)
      let before = host.fittingSize
      let press = Press()
      let probe = NSHostingView(rootView: view.button.buttonStyle(ActionProbe(press: press)))
      precondition(probe.fittingSize.width > 0)
      guard let activate = press.perform else { fatalError("SwiftUI did not expose a Button action") }
      activate()
      precondition(controls.button == .ready(.play))
      precondition(transport.observeSeek(media))
      controls.update(from: transport)
      precondition(controls.button == .seeking(.play))
      activate()
      precondition(controls.button == .seeking(.pause) && host.fittingSize == before)
      precondition(!transport.observeRestart(.init(serial: 0, playlistEntry: 0)))
      controls.update(from: transport)
      precondition(controls.button == .seeking(.pause))
      precondition(transport.observeRestart(media))
      controls.update(from: transport)
      precondition(controls.button == .ready(.pause) && host.fittingSize == before)
      controls.update(from: transport, buffering: true)
      precondition(controls.button == .buffering(.pause) && host.fittingSize == before)
      controls.update(from: transport, cache: true)
      precondition(controls.button == .cache(.pause))
      precondition(controls.button.displayed(showSeeking: true, showBuffering: false) == .ready(.pause))
      controls.update(from: transport)
    }

    do {
      for appearance in [ColorScheme.light, .dark] {
        for white: CGFloat in [1, 4] {
          let view = PlaybackButton(controls: controls, headroom: white, togglePlayback: {})
          let host = PlaybackButtonHost(rootView: view)
          let size = host.fittingSize
          let arrow = arrowPeak(appearance: appearance, headroom: white)
          var marks: [Set<Int>] = []
          var centers: [CGPoint] = []
          for state in [PlaybackButtonState.ready(.play), .ready(.pause), .seeking(.pause)] {
            transport.setPaused(state.action == .play)
            if state.showsActivity { _ = transport.observeSeek(media) } else { _ = transport.observeRestart(media) }
            controls.update(from: transport)
            precondition(controls.button == state && host.fittingSize == size && size.width == size.height)
            let raster = Raster(content: view.environment(\.colorScheme, appearance), points: size.width)
            precondition(abs(raster.peak - Float(white)) < 0.04 && abs(raster.peak - arrow) < 0.04,
                         "Wrong foreground in OSC, \(appearance), \(state), headroom \(white): \(raster.peak), arrow \(arrow)")
            let ink = raster.ink(at: Float(white))
            let center = raster.center(of: ink)
            precondition(abs(center.x - size.width / 2) <= 1 && abs(center.y - size.height / 2) <= 1,
                         "Glyph sits off center: \(state), \(center) in \(size)")
            marks.append(ink)
            centers.append(center)
          }
          precondition(Set(marks).count == 3, "Play, Pause and Seeking must have distinct outlines")
          for ready in marks.prefix(2) {
            precondition(marks[2].intersection(ready).count < ready.count / 2,
                         "The previous glyph is still visible under the spinner")
          }
          // A preference change during a seek reveals the current transport action immediately.
          AppEnvironment.defaults.set(false, forKey: Preference.Key.showSeekingThrobber.rawValue)
          let hidden = Raster(content: view.environment(\.colorScheme, appearance), points: size.width)
          precondition(hidden.ink(at: Float(white)) == marks[1] && controls.button == .seeking(.pause))
          AppEnvironment.defaults.set(true, forKey: Preference.Key.showSeekingThrobber.rawValue)
          AppEnvironment.defaults.set(false, forKey: Preference.Key.disableAnimations.rawValue)
          let animated = Raster(content: view.environment(\.colorScheme, appearance), points: size.width)
          let animatedCenter = animated.center(of: animated.ink(at: Float(white)))
          precondition(abs(animated.peak - Float(white)) < 0.04 && abs(animatedCenter.y - size.height / 2) <= 1)
          AppEnvironment.defaults.set(true, forKey: Preference.Key.disableAnimations.rawValue)
          print("OSC \(appearance) headroom \(white): centers \(centers), transport white \(arrow)")
        }
      }
    }
    checkFloatingOSC()
    checkDockedOSC()
    checkChapterMarks()
    checkHostedButtons()
    checkSeekingTransition()
    AppEnvironment.defaults.set(4, forKey: Preference.Key.oscDissolveAppearDuration.rawValue)
    AppEnvironment.defaults.set(5, forKey: Preference.Key.oscDissolveDisappearDuration.rawValue)
    AppEnvironment.defaults.set(80, forKey: Preference.Key.oscDissolveBlurRadius.rawValue)
    precondition(PlaybackControlStyle.Visibility.appearing.duration == 0)
    precondition(!PlaybackControlStyle.Visibility.usesBlur(duration: 0))
    AppEnvironment.defaults.set(false, forKey: Preference.Key.disableAnimations.rawValue)
    precondition(PlaybackControlStyle.Visibility.appearing.duration == 0.75)
    precondition(PlaybackControlStyle.Visibility.disappearing.duration == 1)
    precondition(PlaybackControlStyle.Visibility.hiddenBlurRadius == 48)
    transport.beginStop()
    controls.update(from: transport)
    precondition(controls.button == .ready(.play))
    print("PASS: transport actions across seeks, stable sizing, rendered glyph position and SDR/HDR foreground")
  }

  @MainActor static func checkFloatingOSC() {
    for width: CGFloat in [20, 200, 460] {
      for percent: Double in [0, 25, 50, 100] {
        let x = OSCTimelineGeometry.x(for: percent, width: width, knobWidth: 16)
        precondition(abs(OSCTimelineGeometry.percent(at: x, width: width, knobWidth: 16) - percent) < 0.001)
      }
      precondition(OSCTimelineGeometry.percent(at: -100, width: width, knobWidth: 16) == 0)
      precondition(OSCTimelineGeometry.percent(at: width + 100, width: width, knobWidth: 16) == 100)
    }
    for appearance in [ColorScheme.light, .dark] {
      let size = CGSize(width: 16, height: 16)
      do {
        let slider = Slider(value: .constant(0.5))
          .modifier(PlaybackSliderThumb(fraction: 0.5, size: size, headroom: 4))
          .frame(width: 100, height: 32).environment(\.colorScheme, appearance)
        let raster = Raster(content: slider, points: 100)
        precondition(abs(raster.peak - 4) < 0.04, "Playback thumb must render at display headroom, got \(raster.peak) for \(size)")
        precondition(abs(raster.center(of: raster.ink(at: 4)).x - 50) < 1)
      }
    }
    let state = OSCTimelineState()
    state.percent = 40
    state.elapsed = "1:20"
    state.remaining = "-2:00"
    state.knobSize = NSSize(width: 16, height: 16)
    let controls = PlaybackControls()
    let view = FloatingOSCTransport(playback: PlaybackButton(controls: controls, togglePlayback: {}),
                                    timeline: state, actions: OSCTimelineActions(seek: { _ in }, editingChanged: { _ in }, toggleTime: {},
                                    moveLoop: { _, _ in }, hover: { _, _ in }, setPrecision: { _ in }))
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 50),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: image)
    precondition(image.pixelsWide > 0 && image.pixelsHigh > 0 && !window.isVisible)
    var visiblePixels = 0
    var timelinePixels = 0
    for y in 0..<image.pixelsHigh {
      for x in 0..<image.pixelsWide {
        var pixel = [Int](repeating: 0, count: image.samplesPerPixel)
        image.getPixel(&pixel, atX: x, y: y)
        if pixel.prefix(3).allSatisfy({ $0 > 100 }) {
          visiblePixels += 1
          if x > image.pixelsWide / 3 && x < image.pixelsWide * 2 / 3 { timelinePixels += 1 }
        }
      }
    }
    precondition(visiblePixels > 20 && timelinePixels > 5, "The SwiftUI playback row must render its timeline")
    print("PASS: SwiftUI floating transport renders with native slider")
  }

  @MainActor static func checkChapterMarks() {
    let actions = OSCTimelineActions(seek: { _ in }, editingChanged: { _ in }, toggleTime: {},
                                     moveLoop: { _, _ in }, hover: { _, _ in }, setPrecision: { _ in })
    for docked in [false, true] {
      let slider = NSSlider()
      slider.controlSize = docked ? .small : .regular
      slider.sizeToFit()
      let state = OSCTimelineState()
      state.knobSize = (slider.cell as! NSSliderCell).knobRect(flipped: slider.isFlipped).size
      state.elapsed = "1:20"
      state.remaining = "1:20"
      let view = OSCTimelineView(timeline: state, actions: actions, docked: docked)
        .frame(width: 360, height: 40).background(Color(white: 0.12)).environment(\.colorScheme, .dark)
      let host = NSHostingView(rootView: view)
      let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.borderless], backing: .buffered, defer: false)
      window.contentView = host
      func track() -> [CGFloat] {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.035))
        host.layoutSubtreeIfNeeded()
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        return (0..<image.pixelsWide).map { x in
          image.colorAt(x: x, y: image.pixelsHigh / 2)!.usingColorSpace(.extendedSRGB)!.redComponent
        }
      }
      for headroom: CGFloat in [1, 4] {
        state.headroom = headroom
        state.percent = 50
        state.chapters = []
        let plain = track()
        state.chapters = [0.25, 0.49, 0.5, 0.51, 0.75]
        let marked = track()
        let change = zip(marked, plain).map(-)
        let middle = change.count / 2
        let radius = Int(state.knobSize.width / 2 * window.backingScaleFactor)
        precondition(change[..<(middle - radius)].min()! < -0.05, "Played marks should darken the bright track")
        precondition(change[(middle + radius)...].max()! > 0.05, "Upcoming marks should brighten the dim track")
        precondition(change[(middle - radius)..<(middle + radius)].allSatisfy { abs($0) < 0.01 },
                     "Chapter marks must leave the entire playhead clear")
        state.percent = 75
        let advanced = track()
        state.chapters = []
        let after = zip(advanced, track()).map(-)
        precondition(after[(middle - radius)..<(middle + radius)].min()! < -0.05,
                     "A covered mark must reappear in the played color as the thumb moves away")
        precondition(after[(middle + radius)...].allSatisfy { abs($0) < 0.01 },
                     "The next chapter mark must move behind the thumb")
      }
    }
    print("PASS: floating and docked chapter contrast and playhead occlusion in SDR and HDR")
  }

  @MainActor static func checkDockedOSC() {
    let timeline = OSCTimelineState()
    timeline.percent = 40
    timeline.elapsed = "1:20"
    timeline.remaining = "-2:00"
    timeline.knobSize = NSSize(width: 14, height: 14)
    let state = OSCDockedState(volumeRange: 100...400)
    state.leftImage = NSImage(systemSymbolName: "backward.fill", accessibilityDescription: nil)
    state.rightImage = NSImage(systemSymbolName: "forward.fill", accessibilityDescription: nil)
    state.toolbar = [OSCToolbarItem(id: 1, image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)!, label: "Settings")]
    let left = NSButton()
    let right = NSButton()
    let actions = OSCTimelineActions(seek: { _ in }, editingChanged: { _ in }, toggleTime: {},
                                     moveLoop: { _, _ in }, hover: { _, _ in }, setPrecision: { _ in })
    let view = DockedOSCTransport(playback: PlaybackButton(controls: PlaybackControls(), togglePlayback: {}),
      timeline: timeline, timelineActions: actions, state: state, leftPressureButton: left, rightPressureButton: right,
      arrow: { _ in }, toolbarAction: { _ in }, toggleMute: {}, setVolume: { _ in }, volumeHover: { _ in })
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 50),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: image)
    precondition(image.pixelsWide > 0 && image.pixelsHigh > 0 && !window.isVisible)
    print("PASS: SwiftUI docked transport renders with timeline, toolbar, and volume")
  }

  /// Attaching the host supplies the actual display backing scale before AppKit rasterizes it.
  @MainActor static func checkHostedButtons() {
    do {
      let states: [PlaybackButtonState] = [.ready(.play), .ready(.pause), .seeking(.pause)]
      let controls = states.map { state in
        var transport = PlaybackTransport()
        _ = transport.fileStarted(media, pauseWhenOpen: state.action == .play)
        _ = transport.fileLoaded(media)
        _ = transport.outputReady()
        if state.showsActivity { _ = transport.observeSeek(media) }
        let control = PlaybackControls()
        control.update(from: transport)
        return control
      }
      let samples = HStack(spacing: 0) {
        ForEach(controls.indices, id: \.self) { index in
          PlaybackButton(controls: controls[index], togglePlayback: {})
            .frame(width: 40, height: 40)
        }
      }.background(Color(white: 0.28))
      let host = NSHostingView(rootView: samples)
      let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.borderless], backing: .buffered, defer: false)
      window.contentView = host
      host.layoutSubtreeIfNeeded()
      let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
      host.cacheDisplay(in: host.bounds, to: bitmap)
      precondition(!window.isVisible)
      let side = bitmap.pixelsWide / controls.count
      var peaks: [Int] = []
      for index in controls.indices {
        var peak = 0
        // The central square excludes the glass rim around the symbol.
        for y in (side / 3)..<(side * 2 / 3) {
          for x in (side / 3)..<(side * 2 / 3) {
            var pixel = [Int](repeating: 0, count: bitmap.samplesPerPixel)
            bitmap.getPixel(&pixel, atX: side * index + x, y: y)
            peak = max(peak, min(pixel[0], pixel[1], pixel[2]))
          }
        }
        peaks.append(peak)
      }
      print("AppKit OSC at \(window.backingScaleFactor)×: \(peaks)")
      let tolerance = window.backingScaleFactor >= 2 ? 2 : 16 // Thin strokes have partial pixel coverage at 1×.
      precondition(peaks[0] == 255 && peaks.allSatisfy { 255 - $0 <= tolerance }, "Hosted glyph lost its foreground")
    }
  }

  /// Reuse the same mounted control. Creating a fresh view per state cannot catch an animation leaking into Play.
  @MainActor static func checkSeekingTransition() {
    AppEnvironment.defaults.set(false, forKey: Preference.Key.disableAnimations.rawValue)
    let controls = PlaybackControls()
    var transport = PlaybackTransport()
    _ = transport.fileStarted(media, pauseWhenOpen: true)
    _ = transport.fileLoaded(media)
    _ = transport.outputReady()
    controls.update(from: transport)
    let button = PlaybackButton(controls: controls, togglePlayback: {})
    let host = NSHostingView(rootView: button.frame(width: 40, height: 40).background(Color.black))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    func ink(after delay: Double) -> Set<Int> {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: delay))
      host.layoutSubtreeIfNeeded()
      let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
      host.cacheDisplay(in: host.bounds, to: rep)
      var lit = Set<Int>()
      for y in 0..<rep.pixelsHigh {
        for x in 0..<rep.pixelsWide {
          var pixel = [Int](repeating: 0, count: rep.samplesPerPixel)
          rep.getPixel(&pixel, atX: x, y: y)
          if pixel[0] > 24 { lit.insert(y * rep.pixelsWide + x) }
        }
      }
      return lit
    }
    let play = ink(after: 0.04)
    precondition(!play.isEmpty)
    _ = transport.observeSeek(media)
    controls.update(from: transport)
    let first = ink(after: 0.05)
    let next = ink(after: 0.17)
    precondition(!first.isEmpty && !next.isEmpty && first != play && next != play,
                 "Seeking must replace Play with native activity in the same mounted button")
    _ = transport.observeRestart(media)
    controls.update(from: transport)
    precondition(ink(after: 0.04) == play && ink(after: 0.22) == play, "Activity motion carried into the play symbol")
    transport.setPaused(false)
    controls.update(from: transport)
    let pause = ink(after: 0.05)
    precondition(!pause.isEmpty && pause != play && ink(after: 0.16) == pause)
    precondition(!window.isVisible)
    AppEnvironment.defaults.set(true, forKey: Preference.Key.disableAnimations.rawValue)
  }

  @MainActor static func arrowPeak(appearance: ColorScheme, headroom: CGFloat) -> Float {
    let frame = NSRect(x: 0, y: 0, width: 32, height: 32)
    let arrow = OSCButton(frame: frame)
    arrow.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
    arrow.image = NSImage(systemSymbolName: "forward.fill", accessibilityDescription: nil)
    arrow.setQuickTimeStyle(true)
    arrow.extendedDynamicRangeHeadroom = headroom
    return Raster(points: frame.width) { context in
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
      arrow.effectiveAppearance.performAsCurrentDrawingAppearance { arrow.draw(arrow.bounds) }
      NSGraphicsContext.restoreGraphicsState()
    }.peak
  }
}
