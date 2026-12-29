// xcrun swiftc -parse-as-library yina/PlaybackSliderThumb.swift yina/PlaybackSettingsView.swift other/tests/playback-settings-smoke.swift -o /tmp/yina-settings-smoke
import AppKit
import SwiftUI

@Observable private final class TestTransport { var playing = false }

@MainActor private final class GainPress {
  var perform: (() -> Void)?
  var enabled: Bool?
}
private struct GainActionProbe: PrimitiveButtonStyle {
  let press: GainPress
  func makeBody(configuration: Configuration) -> some View {
    GainActionProbeBody(configuration: configuration, press: press)
  }
}
private struct GainActionProbeBody: View {
  @Environment(\.isEnabled) private var isEnabled
  let configuration: PrimitiveButtonStyleConfiguration
  let press: GainPress
  var body: some View {
    press.enabled = isEnabled
    press.perform = configuration.trigger
    return configuration.label.frame(width: 48, height: 48)
  }
}

private struct LiveEQCurve: View {
  @ObservedObject var model: PlaybackSettingsModel
  var body: some View {
    PlaybackEQCurve(headroom: 1, bass: model.gain(0), mid: model.gain(1), treble: model.gain(2))
  }
}

@main
struct PlaybackSettingsSmoke {
  @MainActor static func main() throws {
    let darkRender = CommandLine.arguments.contains("--dark-render")
    let isolatedHome = FileManager.default.temporaryDirectory.appendingPathComponent("yina-settings-fixture-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: isolatedHome, withIntermediateDirectories: true)
    setenv("CFFIXED_USER_HOME", isolatedHome.path, 1)
    defer { try? FileManager.default.removeItem(at: isolatedHome) }
    _ = NSApplication.shared
    precondition(!NSScreen.screens.isEmpty,
                 "Run this native panel fixture with WindowServer access; restoration checks require a display")
    NSApp.appearance = NSAppearance(named: darkRender ? .darkAqua : .aqua)
    do {
      let picture = PlaybackSettingsModel(styles: [], overrides: [])
      var amounts: [Int] = []
      var modes: [MidtonesMode] = []
      var limits: [Int] = []
      picture.perform = {
        switch $0 {
        case .midtones(let amount): amounts.append(amount)
        case .midtonesMode(let mode): modes.append(mode)
        case .midtonesLimit(let limit): limits.append(limit)
        default: break
        }
      }
      let cards = PlaybackSettingsCards(model: picture, isPlaying: { false })
      let plain = NSHostingView(rootView: cards.videoColumn).fittingSize
      picture.toggleMidtones()
      precondition(amounts.isEmpty)
      var state = PlaybackSettingsSnapshot()
      state.hasMedia = true
      state.midtones = 0
      picture.receive(state)
      picture.toggleMidtones()
      picture.setEditing(true)
      picture.midtonesBinding.wrappedValue = 37.2
      picture.midtonesBinding.wrappedValue = 37.1
      picture.midtonesBinding.wrappedValue = .nan
      picture.receive(state)
      picture.setEditing(false)
      for control in MidtonesControl.allCases {
        picture.midtonesControl = control
        let size = NSHostingView(rootView: cards.videoColumn).fittingSize
        precondition(size.width == plain.width && size.height == plain.height + 72)
        precondition(picture.snapshot.midtones == 37)
      }
      picture.toggleMidtones()
      picture.toggleMidtones()
      picture.midtonesBinding.wrappedValue = 110
      picture.resetImage()
      precondition(amounts == [50, 37, 0, 37, 100, 0])
      picture.toggleMidtonesMode(.automatic)
      precondition(modes.isEmpty, "Older engines have no Auto buttons")
      state.midtones = 37
      state.midtonesMode = .manual
      state.currentMidtones = 81
      picture.receive(state)
      picture.midtonesControl = .button
      precondition(picture.usesMidtonesButton)
      picture.toggleMidtonesMode(.automatic)
      picture.midtonesBinding.wrappedValue = 18
      precondition(!picture.usesMidtonesButton && picture.displayedMidtones == 81)
      precondition(picture.snapshot.midtones == 37 && limits.isEmpty)
      picture.toggleMidtonesMode(.limited)
      precondition(picture.midtonesBinding.wrappedValue == 50)
      picture.setEditing(true)
      picture.midtonesBinding.wrappedValue = 26.6
      state.midtonesMode = .limited
      state.currentMidtones = 20
      picture.receive(state)
      picture.setEditing(false)
      precondition(picture.displayedMidtones == 20 && picture.midtonesBinding.wrappedValue == 27)
      let size = NSHostingView(rootView: cards.videoColumn).fittingSize
      precondition(size.width == plain.width && size.height == plain.height + 106)
      picture.toggleMidtonesMode(.limited)
      precondition(picture.usesMidtonesButton && picture.midtonesBinding.wrappedValue == 37)
      picture.toggleMidtonesMode(.automatic)
      picture.resetImage()
      precondition(modes == [.automatic, .limited, .manual, .automatic, .manual])
      precondition(limits == [27, 50] && picture.snapshot.midtones == 0)
      print("PASS: Midtones control layouts, exclusive automatic modes, ceiling and reset")
      if CommandLine.arguments.contains("--midtones") { return }
    }
    for name in ["drop.fill", "chart.xyaxis.line", "sun.max.fill", "sun.horizon.fill", "person.spatialaudio.fill", "chevron.left", "chevron.right", "dots", "curve"] {
      for headroom: CGFloat in [1, 4] {
        let badge = ["sun.max.fill", "person.spatialaudio.fill"].contains(name)
        let content = Group {
          if badge { PlaybackFeatureBadge(symbol: name, enabled: true, headroom: headroom) }
          else if name == "dots" { PlaybackAudioDots(phase: 0.2, headroom: headroom) }
          else if name == "curve" { PlaybackEQCurve(headroom: headroom, bass: 0, mid: 0, treble: 0) }
          else { AdjustmentGlyph(symbol: name, headroom: headroom).font(.system(size: name.contains("arrow") || name.contains("chevron") ? 24 : 12)) }
        }.frame(width: 40, height: 40).environment(\.colorScheme, darkRender ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.allowedDynamicRange = .high
        renderer.colorMode = .extendedLinear
        var rgba = [Float](repeating: 0, count: 80 * 80 * 4)
        rgba.withUnsafeMutableBytes { pixels in
          let context = CGContext(data: pixels.baseAddress, width: 80, height: 80, bitsPerComponent: 32,
            bytesPerRow: 80 * 16, space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            bitmapInfo: CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue |
              CGImageAlphaInfo.premultipliedLast.rawValue)!
          context.scaleBy(x: 2, y: 2)
          renderer.render(rasterizationScale: 2) { _, draw in draw(context) }
        }
        if name == "person.spatialaudio.fill" {
          precondition(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil)
          let ink = (22..<58).flatMap { y in (22..<58).map { x in 4 * (y * 80 + x) } }
          precondition(ink.contains { rgba[$0 + 3] > 0.99 && rgba[$0] < 0.1 },
                       "The Atmos glyph must be visible inside its badge")
        }
        if name == "sun.max.fill" {
          let core = 4 * (40 * 80 + 40)
          precondition(rgba[core + 3] > 0.99 && rgba[core..<core + 3].allSatisfy { abs($0) < 0.01 },
                       "The filled sun must render opaque black inside the HDR-white circle")
        }
        let peak = stride(from: 0, to: rgba.count, by: 4).map { max(rgba[$0], rgba[$0 + 1], rgba[$0 + 2]) }.max()!
        precondition(abs(peak - Float(headroom)) < (name == "curve" ? 0.2 : 0.05), "Wrong HDR brightness for \(name): \(peak)")
      }
    }
    var guide = SubtitleCueLayout()
    guide.text = "Look at the water."
    // Bounding boxes from the bundled mpv rendered at 1280 × 720.
    for (font, size, bold, outline, left, right) in [
      ("Helvetica", 42.0, false, 2.5, 498.0, 782.0),
      ("Helvetica Neue", 58.0, true, 4.5, 428.0, 853.0)
    ] {
      guide.font = font; guide.size = size; guide.bold = bold; guide.outline = outline
      let frame = guide.frame(in: CGSize(width: 1280, height: 720))
      precondition(abs(frame.minX - left) < 4 && abs(frame.maxX - right) < 4)
    }
    // Bitchy SRT ink measured by the bundled mpv software renderer at 1206 × 678.
    guide.font = "AppleGaramond"
    guide.bold = false
    guide.outline = 0
    guide.size = 42
    guide.position = 0.85
    guide.videoSize = CGSize(width: 1916, height: 1076)
    guide.text = "I'm sorry, too."
    let windowed = guide.frame(in: CGSize(width: 1206, height: 678))
    precondition(abs(windowed.midY - 541.5) <= 5, "Subtitle center differs from windowed mpv ink: \(windowed)")
    let titles = ["Bitchy", "Classic Yellow", "White on Black", "Netflix", "Beefy", "Embedded"]
    let model = PlaybackSettingsModel(styles: titles.enumerated().map {
      PlaybackSettingsStyle(id: $0.offset, title: $0.element)
    }, overrides: [PlaybackSettingsChoice(id: 0, title: "No")])
    func dotPixels(at phase: Double) -> Set<Int> {
      let dots = PlaybackAudioDots(phase: phase).frame(width: 199, height: 70)
      guard let image = ImageRenderer(content: dots).cgImage else { fatalError("Missing dots") }
      let pixels = NSBitmapImageRep(cgImage: image)
      var lit: Set<Int> = []
      for x in 0..<pixels.pixelsWide {
        for y in 0..<pixels.pixelsHigh where (pixels.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
          lit.insert(y * pixels.pixelsWide + x)
        }
      }
      return lit
    }
    let first = dotPixels(at: 0), second = dotPixels(at: 0.25)
    precondition(!first.subtracting(second).isEmpty && !second.subtracting(first).isEmpty)
    var state = PlaybackSettingsSnapshot()
    state.hasMedia = true
    precondition(state.settingsCue.text == "yina subs.")
    state.subtitleID = 1
    state.cue.text = "Actual cue"
    precondition(!state.showsSubtitleSample && state.settingsCue.text == "Actual cue")
    state.cue.text = " "
    precondition(state.showsSubtitleSample)
    state.imageSubtitles = true
    precondition(!state.showsSubtitleSample)
    state.imageSubtitles = false
    state.hasSecondaryCaption = true
    precondition(!state.showsSubtitleSample)
    state.hasSecondaryCaption = false
    state.subtitleVisible = false
    precondition(state.showsSubtitleSample)
    state.subtitleVisible = true
    state.audioGains = [-3, -2, -1, 1, 2, 3, 4, 5, 6, 7]
    state.subtitleID = 1
    model.receive(state)
    var selectedStyle: Int?
    model.perform = { if case .style(let id) = $0 { selectedStyle = id } }
    model.cycleSubtitleStyle(-1)
    precondition(selectedStyle == 5 && model.snapshot.subtitleStyle == 5, "Style cycling did not wrap and apply")
    model.cycleSubtitleStyle(1)
    precondition(selectedStyle == 0 && model.snapshot.subtitleStyle == 0, "Style cycling did not return to first")
    var sentGains: [Double]?
    model.perform = { if case .equalizer(let gains) = $0 { sentGains = gains } }
    model.gainBinding(1).wrappedValue = 8
    precondition(sentGains == [-3, -2, -1, 8, 8, 8, 8, 5, 6, 7], "Editing mid erased another EQ band")
    do {
      let drag = PlaybackSettingsModel(styles: [], overrides: [])
      var publications = 0
      var actions: [[Double]] = []
      drag.perform = { if case .equalizer(let gains) = $0 { actions.append(gains) } }
      let observation = drag.objectWillChange.sink { publications += 1 }
      let mid = drag.gainBinding(1)
      for sample in 1...120 { mid.wrappedValue = Double(sample) / 10 }
      mid.wrappedValue = .nan
      precondition(publications == 12 && actions.count == 12)
      for (offset, gains) in actions.enumerated() {
        let value = Double(offset + 1)
        precondition(gains == [0, 0, 0, value, value, value, value, 0, 0, 0])
      }
      drag.resetAudio()
      drag.resetAudio()
      precondition(publications == 13 && actions.count == 13 && drag.gain(1) == 0)
      drag.snapshot.audioGains = [1, 0, -1, 2, -2, 3, -3, 4, 5, 6]
      mid.wrappedValue = 0
      precondition(actions.last == [1, 0, -1, 0, 0, 0, 0, 4, 5, 6])
      observation.cancel()
      print("PASS: 120 EQ samples produce 12 complete updates, custom gains and reset preserved")
    }
    model.setEditing(true)
    model.imageBinding(0).wrappedValue = 72
    state.subtitleVisible = false
    model.receive(state)
    precondition(model.snapshot.videoValues[0] == 72, "Delayed notification moved a dragged thumb")
    precondition(!model.snapshot.subtitleVisible, "Drag swallowed an unrelated setting change")
    model.setEditing(false)
    model.receive(state)
    precondition(model.snapshot.videoValues[0] == 0)

    let bounds = PlaybackSettingsPanel.self
    precondition((700...780).contains(bounds.preferredContentSize.width) &&
                 (600...900).contains(bounds.preferredContentSize.height), "Preferred panel is outside the intended range")
    precondition(bounds.minimumContentSize.width <= bounds.preferredContentSize.width &&
                 bounds.maximumContentSize.width >= bounds.preferredContentSize.width &&
                 bounds.minimumContentSize.height <= bounds.preferredContentSize.height &&
                 bounds.maximumContentSize.height >= bounds.preferredContentSize.height,
                 "Preferred panel is outside its resize bounds")
    let visible = NSSize(width: 1000, height: 1000)
    precondition(bounds.normalizedContentSize(NSSize(width: 400, height: 300), visibleSize: visible)
                 == bounds.minimumContentSize, "Tiny restored content did not normalize")
    precondition(bounds.normalizedContentSize(NSSize(width: 1400, height: 1400), visibleSize: visible)
                 == bounds.maximumContentSize, "Oversized restored content did not normalize")
    precondition(bounds.normalizedContentSize(bounds.preferredContentSize, visibleSize: visible)
                 == bounds.preferredContentSize, "Preferred size changed")
    precondition(bounds.normalizedContentSize(NSSize(width: 1400, height: 1400),
                                              visibleSize: NSSize(width: 660, height: 550))
                 == NSSize(width: 660, height: 550), "Small-display bounds not honored")

    // Exercise the production card's row measurement in an unshown player-sized window.
    let playerWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
                                styleMask: [.borderless], backing: .buffered, defer: false)
    let titled = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1206, height: 678),
                          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    titled.isReleasedWhenClosed = false
    titled.titlebarAppearsTransparent = true
    let alignmentHost = NSHostingView(rootView: PlaybackSettingsCards(model: model, isPlaying: { false }))
    alignmentHost.safeAreaRegions = []
    titled.contentView = alignmentHost
    state.cue = guide
    state.subtitleVisible = true
    model.receive(state)
    alignmentHost.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
    let chevron = allSubviews(alignmentHost).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "NextSubtitleStyle" }!
    let center = chevron.convert(chevron.bounds, to: alignmentHost).midY
    precondition(abs(center - 541.5) <= 5, "Windowed chevron at \(center) for mpv ink at 541.5")
    titled.close()
    state.cue = SubtitleCueLayout()
    func columnSizes(atmos: Bool) -> (audio: NSSize, video: NSSize) {
      state.atmosAvailable = atmos
      model.receive(state)
      let cards = PlaybackSettingsCards(model: model, isPlaying: { false })
      return (NSHostingView(rootView: cards.audioColumn).fittingSize,
              NSHostingView(rootView: cards.videoColumn).fittingSize)
    }
    let plain = columnSizes(atmos: false)
    let spatial = columnSizes(atmos: true)
    precondition(plain.video == spatial.video && plain.audio.width == spatial.audio.width &&
                 abs(spatial.audio.width - 198.8) < 1 && spatial.audio.height - plain.audio.height == 72,
                 "Only the left audio column should gain a full-width 66-point Atmos control and its spacing")
    let transport = TestTransport()
    state.audioTracks = [PlaybackSettingsChoice(id: 1, title: "Test surround audio track", locale: "ENG")]
    state.audioID = 1
    model.receive(state)
    var outsideClicks = 0
    state.atmosAvailable = true
    state.atmosEnabled = true
    model.receive(state)
    let cardHost = NSHostingView(rootView: PlaybackSettingsCards(model: model, dismissOutside: { outsideClicks += 1 }, displayHeadroom: { 4 }, isPlaying: { transport.playing }))
    cardHost.frame = NSRect(x: 0, y: 40, width: 900, height: 540)
    playerWindow.contentView!.addSubview(cardHost)
    cardHost.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    cardHost.layoutSubtreeIfNeeded()
    state.subtitleID = 1
    state.subtitleVisible = true
    state.cue.text = "Look at the water."
    model.receive(state)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    guard let nextStyle = allSubviews(cardHost).compactMap({ $0 as? NSButton }).first(where: {
      $0.accessibilityIdentifier() == "NextSubtitleStyle"
    }) else { fatalError("Missing subtitle style action") }
    precondition(nextStyle.bounds.width >= 190 && nextStyle.bounds.height >= 60)
    let emptyEdge = nextStyle.convert(NSPoint(x: nextStyle.bounds.maxX - 2, y: nextStyle.bounds.midY), to: playerWindow.contentView)
    precondition(playerWindow.contentView!.hitTest(emptyEdge) === nextStyle, "Invisible arrow target passed through to video")
    var cycled = false
    model.perform = { if case .style = $0 { cycled = true } }
    let windowPoint = nextStyle.convert(NSPoint(x: nextStyle.bounds.maxX - 2, y: nextStyle.bounds.midY), to: nil)
    func clickEvent(_ type: NSEvent.EventType) -> NSEvent {
      NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: playerWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    nextStyle.mouseDown(with: clickEvent(.leftMouseDown))
    nextStyle.mouseUp(with: clickEvent(.leftMouseUp))
    precondition(cycled && outsideClicks == 0, "Clicking the transparent target must cycle the style and keep settings open")
    func hit(inHost point: CGPoint) -> NSView? {
      let root = playerWindow.contentView!
      return root.hitTest(cardHost.convert(point, to: root))
    }
    guard let exposedVideo = hit(inHost: CGPoint(x: 450, y: 120)) as? SettingsVideoBackground.Background else {
      fatalError("Exposed video must own the window drag")
    }
    exposedVideo.mouseDown(with: clickEvent(.leftMouseDown))
    exposedVideo.mouseUp(with: clickEvent(.leftMouseUp))
    precondition(outsideClicks == 1)
    precondition(hit(inHost: CGPoint(x: 810, y: 240)) !== exposedVideo,
                 "Picture card sent its drag to the video")
    let trackScrolls = allSubviews(cardHost).compactMap { $0 as? NSScrollView }.filter {
      $0.horizontalScrollElasticity == .none && !$0.usesPredominantAxisScrolling
    }
    precondition(trackScrolls.count >= 3, "All three track cards must accept diagonal input")
    // The production control is a SwiftUI Button. Render each state in the
    // same small font as its former native control, without opening a window.
    for (gainState, expected) in [(PlaybackAutoGainState.off, "Auto Gain"),
                                  (.measuring(42), "Measuring loudness: 42%"),
                                  (.applied(5.76), "Auto Gain +5.8 dB"),
                                  (.unavailable, "Gain measurement unavailable")] {
      precondition(gainState.label == expected)
      let gain = AutoGainButton(state: gainState, enabled: true, tint: .white, action: {}).buttonStyle(.plain)
      guard let image = ImageRenderer(content: gain).cgImage else { fatalError("Auto Gain did not render") }
      precondition(image.width > 0 && image.height > 0)
      let old = NSButton(title: "", target: nil, action: nil)
      old.isBordered = false
      old.controlSize = .small
      switch gainState {
      case .off: old.image = NSImage(systemSymbolName: "speaker.wave.3", accessibilityDescription: nil); old.imagePosition = .imageOnly
      case .unavailable: old.image = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil); old.imagePosition = .imageOnly
      case .measuring(let percent): old.title = "\(percent)%"; old.imagePosition = .noImage
      case .applied(let value): old.title = String(format: "+%.1f dB", value); old.imagePosition = .noImage
      }
      let size = NSHostingView(rootView: gain).fittingSize
      precondition(abs(size.width - old.fittingSize.width) <= 0.5 && abs(size.height - old.fittingSize.height) <= 0.5,
                   "Auto Gain changed size for \(expected): \(size) vs \(old.fittingSize)")
    }
    let press = GainPress()
    var gainActions = 0
    model.perform = { if case .toggleAutoGain = $0 { gainActions += 1 } }
    let actionView = AutoGainButton(state: .off, enabled: true, tint: .white) {
      model.perform(.toggleAutoGain)
    }.buttonStyle(GainActionProbe(press: press))
    let actionHost = NSHostingView(rootView: actionView)
    precondition(actionHost.fittingSize.width > 0 && press.perform != nil)
    press.perform?()
    precondition(gainActions == 1 && press.enabled == true, "Auto Gain must dispatch exactly once")
    let disabledPress = GainPress()
    let disabledView = AutoGainButton(state: .off, enabled: false, tint: .white) {
      model.perform(.toggleAutoGain)
    }.buttonStyle(GainActionProbe(press: disabledPress))
    let disabledHost = NSHostingView(rootView: disabledView)
    precondition(disabledHost.fittingSize.width > 0 && disabledPress.enabled == false)
    precondition(gainActions == 1, "Disabled Auto Gain must not dispatch on render")
    precondition(trackScrolls.allSatisfy { $0.enclosingScrollView == nil }, "The settings grid must not scroll")
    for height in [405.0, 330, 540] {
      cardHost.setFrameSize(NSSize(width: 900, height: height))
      cardHost.layoutSubtreeIfNeeded()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
      cardHost.layoutSubtreeIfNeeded()
      for list in trackScrolls {
        precondition(cardHost.bounds.contains(list.convert(list.bounds, to: cardHost)), "Track list clipped")
      }
    }
    func renderedGrid() -> (dots: Set<Int>, bottomInset: CGFloat) {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
      cardHost.layoutSubtreeIfNeeded()
      let area = cardHost.bounds
      let bitmap = cardHost.bitmapImageRepForCachingDisplay(in: area)!
      cardHost.cacheDisplay(in: area, to: bitmap)
      let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
      var bytes = [UInt8](repeating: 0, count: width * height * 4)
      bytes.withUnsafeMutableBytes { pixels in
        let context = CGContext(data: pixels.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(bitmap.cgImage!, in: CGRect(x: 0, y: 0, width: width, height: height))
      }
      var dots = Set<Int>()
      var bottom = height
      for y in 0..<height {
        for x in 0..<width {
          let offset = 4 * (y * width + x)
          guard bytes[offset + 3] > 127 else { continue }
          bottom = min(bottom, height - 1 - y)
          let red = Int(bytes[offset])
          if x < width / 2 && Int(bytes[offset + 2]) > red + 40 && Int(bytes[offset + 1]) > red + 25 {
            dots.insert(y * width + x)
          }
        }
      }
      return (dots, CGFloat(bottom) * area.height / CGFloat(height))
    }
    let curveHost = NSHostingView(rootView: LiveEQCurve(model: model))
    curveHost.frame = CGRect(x: 0, y: 0, width: 199, height: 70)
    let curveWindow = NSWindow(contentRect: curveHost.frame, styleMask: .borderless, backing: .buffered, defer: false)
    curveWindow.contentView = curveHost
    model.gainBinding(2).wrappedValue = 0
    func curvePixels() -> Data {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
      curveHost.layoutSubtreeIfNeeded()
      let bitmap = curveHost.bitmapImageRepForCachingDisplay(in: curveHost.bounds)!
      curveHost.cacheDisplay(in: curveHost.bounds, to: bitmap)
      return bitmap.representation(using: .png, properties: [:])!
    }
    let flat = curvePixels()
    model.gainBinding(2).wrappedValue = 9
    precondition(curvePixels() != flat, "The same mounted EQ curve must redraw when gain changes")
    model.gainBinding(2).wrappedValue = 0
    precondition(curvePixels() == flat, "Resetting gain must restore the flat curve")
    curveWindow.contentView = nil
    let paused = renderedGrid()
    transport.playing = true
    let playing = renderedGrid(), later = renderedGrid()
    transport.playing = false
    let stopped = renderedGrid()
    print("grid pixels paused=\(paused.dots.count) playing=\(playing.dots.count) later=\(later.dots.count) stopped=\(stopped.dots.count) inset=\(paused.bottomInset)")
    precondition(playing.dots != later.dots && !paused.dots.isEmpty)
    precondition(!stopped.dots.isEmpty && stopped.dots == renderedGrid().dots && paused.bottomInset >= 8)
    precondition(!playerWindow.isVisible, "The geometry check must not show a window")
    for size in [CGSize(width: 1102, height: 620), CGSize(width: 620, height: 620), CGSize(width: 620, height: 1000)] {
      cardHost.setFrameSize(size)
      cardHost.layoutSubtreeIfNeeded()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
      let lists = allSubviews(cardHost).compactMap { $0 as? NSScrollView }
      precondition(lists.count == 3 && lists.allSatisfy { cardHost.bounds.contains($0.convert($0.bounds, to: cardHost)) },
                   "Both columns must remain present while resizing")
    }
    playerWindow.close()

    let panel = PlaybackSettingsPanel(model: model)
    func settle() {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
      panel.contentView?.layoutSubtreeIfNeeded()
    }
    func findScroll(_ view: NSView) -> NSScrollView? {
      if let scroll = view as? NSScrollView { return scroll }
      return view.subviews.lazy.compactMap(findScroll).first
    }
    precondition(panel.contentMinSize == bounds.minimumContentSize &&
                 panel.contentMaxSize == bounds.maximumContentSize, "Panel resize bounds missing")
    for width in [bounds.minimumContentSize.width, bounds.preferredContentSize.width,
                  bounds.maximumContentSize.width] {
      panel.setContentSize(NSSize(width: width, height: bounds.preferredContentSize.height))
      settle()
      let frame = panel.frame
      guard let scroll = findScroll(panel.contentView!) else { fatalError("Missing native scrolling") }
      let documentSize = scroll.documentView!.frame.size
      scroll.contentView.scroll(to: NSPoint(x: 0, y: 80))
      scroll.reflectScrolledClipView(scroll.contentView)
      let origin = scroll.contentView.bounds.origin
      for value in [-100.0, -9, 0, 9, 100] {
        model.imageBinding(0).wrappedValue = value
        model.gainBinding(0).wrappedValue = value / 10
        model.snapshot.subtitleStyle = value < 0 ? 0 : 5
        settle()
        precondition(panel.frame == frame, "A setting resized the window")
        precondition(scroll.documentView!.frame.size == documentSize, "Value changed content geometry")
        precondition(scroll.contentView.bounds.origin == origin, "Value changed scroll position")
      }
      panel.setFrameOrigin(NSPoint(x: panel.frame.minX + 40, y: panel.frame.minY + 40))
      settle()
      precondition(panel.frame.size == frame.size, "Moving changed the panel size")
    }
    func allSubviews(_ view: NSView) -> [NSView] {
      [view] + view.subviews.flatMap(allSubviews)
    }
    panel.setContentSize(bounds.preferredContentSize)
    settle()
    precondition(model.section == .video)
    model.section = .subtitles
    settle()
    model.section = .audio
    settle()
    let otherBands = Array(model.snapshot.audioGains[3...])
    model.gainBinding(0).wrappedValue = -7
    precondition(model.gain(0) == -7 && model.snapshot.audioGains[3...].elementsEqual(otherBands))
    model.resetAudio()
    precondition(model.snapshot.audioGains == Array(repeating: 0, count: 10))
    let noMedia = PlaybackSettingsSnapshot()
    model.receive(noMedia)
    settle()
    model.receive(state)
    settle()

    // AppKit autosave is exercised with unique keys under a temporary home.
    for stale in [NSSize(width: 400, height: 300), NSSize(width: 1400, height: 1400)] {
      let name = "YINAPlaybackSettingsFixture-\(UUID().uuidString)"
      let writer = NSPanel(contentRect: NSRect(origin: .zero, size: stale),
                           styleMask: [.titled, .resizable], backing: .buffered, defer: false)
      writer.setFrameAutosaveName(name)
      writer.saveFrame(usingName: name)
      let restored = PlaybackSettingsPanel(model: model)
      guard let saved = UserDefaults.standard.string(forKey: "NSWindow Frame \(name)") else {
        fatalError("AppKit did not persist the test frame")
      }
      restored.setFrame(from: saved)
      // AppKit may clamp setFrame(from:) immediately. On a real display, force
      // the legacy size to exercise our screen-aware migration as well.
      if !NSScreen.screens.isEmpty {
        restored.setFrame(writer.frame, display: false)
        let preNormalizationSize = restored.contentRect(forFrameRect: restored.frame).size
        if stale.width < bounds.minimumContentSize.width {
          precondition(preNormalizationSize.width < bounds.minimumContentSize.width,
                       "Tiny saved frame was not restored before normalization")
        } else {
          precondition(preNormalizationSize.width > bounds.maximumContentSize.width,
                       "Oversized saved frame was not restored before normalization")
        }
      }
      let oldTop = restored.frame.maxY
      restored.normalizeSavedFrame()
      let firstNormalized = restored.frame
      restored.normalizeSavedFrame()
      precondition(restored.frame == firstNormalized, "Restored frame normalization drifted")
      let size = restored.contentRect(forFrameRect: restored.frame).size
      precondition(size.width >= restored.contentMinSize.width - 1 &&
                   size.width <= restored.contentMaxSize.width + 1 &&
                   size.height >= restored.contentMinSize.height - 1 &&
                   size.height <= restored.contentMaxSize.height + 1,
                   "Restored frame escaped bounded content size")
      if let visible = restored.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
        precondition(restored.frame.minX >= visible.minX - 1 &&
                     restored.frame.maxX <= visible.maxX + 1 &&
                     restored.frame.minY >= visible.minY - 1 &&
                     restored.frame.maxY <= visible.maxY + 1,
                     "Restored frame escaped the visible screen")
        if oldTop <= visible.maxY && oldTop >= visible.minY + restored.frame.height {
          precondition(abs(restored.frame.maxY - oldTop) <= 1,
                       "Normalizing a saved frame moved its on-screen top")
        }
      }
      NSWindow.removeFrame(usingName: name)
    }

    for (name, appearance) in [(darkRender ? "dark" : "light",
                                darkRender ? NSAppearance.Name.darkAqua : .aqua)] {
      NSApp.appearance = NSAppearance(named: appearance)
      let capture = PlaybackSettingsPanel(model: model)
      capture.appearance = NSAppearance(named: appearance)
      capture.contentView?.appearance = NSAppearance(named: appearance)
      capture.setContentSize(bounds.preferredContentSize)
      if let scroll = findScroll(capture.contentView!) {
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
      }
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
      capture.contentView?.layoutSubtreeIfNeeded()
      let view = capture.contentView!
      guard let host = allSubviews(view).compactMap({ $0 as? PlaybackSettingsHostingView }).first else {
        fatalError("Capture omitted the native SwiftUI host")
      }
      precondition(host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == appearance,
                   "Capture host did not inherit \(name) appearance")
      model.setEditing(true)
      model.imageBinding(0).wrappedValue = 17
      for name in [NSAppearance.Name.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
                   .darkAqua, .aqua] {
        capture.appearance = NSAppearance(named: name)
        capture.contentView?.appearance = NSAppearance(named: name)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        capture.displayIfNeeded()
        host.displayIfNeeded()
        // macOS resolves contrast against the real accessibility preference. The
        // enclosing native view is the reference even for an explicit test appearance.
        let candidates: [NSAppearance.Name] = [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua]
        precondition(host.effectiveAppearance.bestMatch(from: candidates) ==
                     view.effectiveAppearance.bestMatch(from: candidates), "Controls diverged from native appearance")
        model.receive(state)
        precondition(model.snapshot.videoValues[0] == 17)
      }
      model.setEditing(false)
    }
    NSApp.appearance = nil
    model.receive(noMedia)
    panel.setContentSize(bounds.minimumContentSize)
    settle()
    precondition(panel.contentRect(forFrameRect: panel.frame).width == bounds.minimumContentSize.width,
                 "Empty state resized the panel")
    if !darkRender {
      let dark = Process()
      dark.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      dark.arguments = ["--dark-render"]
      try dark.run()
      dark.waitUntilExit()
      precondition(dark.terminationStatus == 0, "Separate dark appearance fixture failed")
    }
    print("PASS: EQ preservation, delayed notifications, bounded panel/restoration, section selection, EQ slider routing, stable geometry and native appearances")
  }
}
