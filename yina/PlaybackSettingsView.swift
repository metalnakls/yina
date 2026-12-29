import AppKit
import SwiftUI

private func graphColor(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, headroom: CGFloat) -> Color {
  Color(nsColor: NSColor(red: r, green: g, blue: b, alpha: 1, linearExposure: max(1, headroom)))
}

/// A playback activity indicator. Each column pulses in place.
struct PlaybackAudioDots: View {
  let phase: TimeInterval
  var headroom: CGFloat = 1

  var body: some View {
    graphColor(0, 0.8, 1, headroom: headroom).mask { Canvas { context, size in
      let spacing = size.width / 38
      for column in 0..<38 {
        let beat = sin(phase * (4 + Double(column % 5)) + Double(column) * 1.73)
        let envelope = 0.6 + 0.4 * cos(Double(column) * 0.31)
        let rows = Int((1 + beat) * envelope * size.height / max(4 * spacing, 1))
        let x = spacing * (CGFloat(column) + 0.5)
        for row in -rows...rows {
          let y = size.height / 2 + CGFloat(row) * spacing
          let dot = CGRect(x: x - 1.25, y: y - 1.25, width: 2.5, height: 2.5)
          context.fill(Path(ellipseIn: dot), with: .color(.white))
        }
      }
    } }.allowedDynamicRange(headroom > 1 ? .high : .standard).allowsHitTesting(false).accessibilityHidden(true)
  }
}

struct PlaybackEQCurve: View {
  let headroom: CGFloat
  let bass: Double
  let mid: Double
  let treble: Double

  var body: some View {
    LinearGradient(colors: [graphColor(0, 1, 0, headroom: headroom), graphColor(1, 0.85, 0, headroom: headroom)],
                   startPoint: .leading, endPoint: .trailing)
      .mask { Canvas { context, size in
          func y(_ gain: Double) -> CGFloat { size.height / 2 - CGFloat(gain / 12) * size.height * 0.425 }
          let a = y(bass), b = y(mid), c = y(treble)
          var line = Path()
          line.move(to: CGPoint(x: 0, y: a))
          line.addCurve(to: CGPoint(x: size.width / 2, y: b), control1: CGPoint(x: size.width * 0.2, y: a), control2: CGPoint(x: size.width * 0.3, y: b))
          line.addCurve(to: CGPoint(x: size.width, y: c), control1: CGPoint(x: size.width * 0.7, y: b), control2: CGPoint(x: size.width * 0.8, y: c))
          context.stroke(line, with: .color(.white), lineWidth: 2)
      } }
      .allowedDynamicRange(headroom > 1 ? .high : .standard)
      .allowsHitTesting(false)
  }
}

private struct PlaybackDotAnimation: View {
  let playing: Bool
  let headroom: CGFloat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var elapsed: TimeInterval = 0
  @State private var started: Date?

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: started == nil)) { tick in
      PlaybackAudioDots(phase: elapsed + (started.map { max(0, tick.date.timeIntervalSince($0)) } ?? 0), headroom: headroom)
    }
    .onChange(of: playing && !reduceMotion, initial: true) { _, running in
      let now = Date()
      if let started { elapsed += now.timeIntervalSince(started) }
      started = running ? now : nil
    }
  }
}

enum PlaybackSettingsTrackKind: String { case video, audio, subtitles = "sub" }

struct PlaybackSettingsChoice: Identifiable, Equatable {
  let id: Int
  let title: String
  var locale = ""
}

struct PlaybackSettingsAudioDevice: Identifiable, Equatable {
  let id: String
  let title: String
}

struct PlaybackSettingsStyle: Identifiable {
  let id: Int
  let title: String
}

/// Presentation values only. SwiftUI never reads mpv or resolves files while laying out.
struct PlaybackSettingsSnapshot: Equatable {
  var hasMedia = false
  var videoValues = Array(repeating: 0.0, count: 5)
  var midtones: Int?
  var midtonesMode: MidtonesMode?
  var midtonesLimit = 50
  var currentMidtones = 0
  var audioGains = Array(repeating: 0.0, count: 10)
  var videoTracks: [PlaybackSettingsChoice] = []
  var audioTracks: [PlaybackSettingsChoice] = []
  var audioDevices: [PlaybackSettingsAudioDevice] = []
  var audioDevice = "auto"
  var subtitleTracks: [PlaybackSettingsChoice] = []
  var videoID = 0
  var autoGain = PlaybackAutoGainState.off
  var audioID = 0
  var subtitleID = 0
  var secondarySubtitleID = 0
  var cue = SubtitleCueLayout()
  var subtitleStyle = 0
  var subtitleOverride = 0
  var subtitleDelay = 0.0
  var subtitleVisible = true
  var hasSecondaryCaption = false
  var imageSubtitles = false
  var hdrEnabled = false
  var hdrAvailable = false
  var atmosAvailable = false
  var atmosEnabled = false
  var crop = "None"
}

enum PlaybackAutoGainState: Equatable {
  case off, measuring(Int), applied(Double), unavailable

  var label: String {
    switch self {
    case .off: return "Auto Gain"
    case .measuring(let percent): return "Measuring loudness: \(percent)%"
    case .applied(let gain): return String(format: "Auto Gain +%.1f dB", gain)
    case .unavailable: return "Gain measurement unavailable"
    }
  }
}

extension PlaybackSettingsSnapshot {
  var showsSubtitleSample: Bool {
    hasMedia && !hasSecondaryCaption && (!subtitleVisible || subtitleID <= 0 ||
      (!imageSubtitles && cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
  }

  var settingsCue: SubtitleCueLayout {
    var layout = cue
    if showsSubtitleSample { layout.text = SubtitleCueLayout.sample }
    return layout
  }
}

enum MidtonesMode: Int {
  case manual, automatic, limited
}

enum MidtonesControl: Int, CaseIterable {
  case midtones, button, lift

  var title: String { self == .midtones ? "Midtones" : "Midtone Lift" }
  var menuTitle: String { title + (self == .button ? " · Button" : " · Slider") }
}

enum PlaybackSettingsAction {
  case image(Int, Int), equalizer([Double])
  case midtones(Int), midtonesControl(MidtonesControl)
  case midtonesMode(MidtonesMode), midtonesLimit(Int)
  case track(PlaybackSettingsTrackKind, Int), crop(String)
  case style(Int), subtitleOverride(Int), subtitleVisibility(Bool)
  case externalAudio, externalSubtitles, onlineSubtitles
  case audioDevice(String)
  case subtitleDelay(Double), toggleHDR, toggleAtmos, toggleAutoGain
}

@MainActor
final class PlaybackSettingsModel: ObservableObject {
  @Published var section = PlaybackSettingsTrackKind.video
  var dismiss: () -> Void = {}
  @Published var snapshot = PlaybackSettingsSnapshot()
  let styles: [PlaybackSettingsStyle]
  let overrides: [PlaybackSettingsChoice]
  var perform: (PlaybackSettingsAction) -> Void = { _ in }
  private var editing = false
  @Published var midtonesControl = MidtonesControl.midtones {
    didSet {
      if midtonesControl != oldValue { perform(.midtonesControl(midtonesControl)) }
    }
  }
  private var previousMidtones = 50

  // Preserve the existing equalizer's frequency groups and gain limits. Editing
  // one group leaves the other groups (including custom ten-band gains) intact.
  static let audioBands = [0..<3, 3..<7, 7..<10]

  init(styles: [PlaybackSettingsStyle], overrides: [PlaybackSettingsChoice]) {
    self.styles = styles
    self.overrides = overrides
  }

  func receive(_ value: PlaybackSettingsSnapshot) {
    var next = value
    if editing && value.hasMedia {
      // Keep the thumb under the user's hand while accepting track, visibility,
      // and other playback changes. mpv notifications can lag a slider command.
      next.videoValues = snapshot.videoValues
      if next.midtones != nil, let amount = snapshot.midtones { next.midtones = amount }
      if next.midtonesMode == .limited { next.midtonesLimit = snapshot.midtonesLimit }
      next.audioGains = snapshot.audioGains
      next.subtitleDelay = snapshot.subtitleDelay
    }
    if !value.hasMedia { editing = false }
    if next != snapshot { snapshot = next }
  }

  func setEditing(_ value: Bool) {
    editing = value
  }

  func imageBinding(_ index: Int) -> Binding<Double> {
    Binding(get: { self.snapshot.videoValues[index] }, set: { value in
      self.snapshot.videoValues[index] = value.rounded()
      self.perform(.image(index, Int(value.rounded())))
    })
  }

  var manualMidtones: Bool { (snapshot.midtonesMode ?? .manual) == .manual }
  var usesMidtonesButton: Bool { midtonesControl == .button && manualMidtones }
  var displayedMidtones: Int { manualMidtones ? snapshot.midtones ?? 0 : snapshot.currentMidtones }

  var midtonesBinding: Binding<Double> {
    Binding(get: {
      Double(self.snapshot.midtonesMode == .limited ? self.snapshot.midtonesLimit : self.displayedMidtones)
    }, set: { value in
      guard value.isFinite else { return }
      let amount = Int(min(100, max(0, value.rounded())))
      if self.snapshot.midtonesMode == .limited { self.setMidtonesLimit(amount) }
      else if self.manualMidtones { self.setMidtones(amount) }
    })
  }

  func setMidtonesMode(_ mode: MidtonesMode) {
    guard let current = snapshot.midtonesMode, current != mode else { return }
    snapshot.midtonesMode = mode
    perform(.midtonesMode(mode))
  }

  func toggleMidtonesMode(_ mode: MidtonesMode) {
    setMidtonesMode(snapshot.midtonesMode == mode ? .manual : mode)
  }

  private func setMidtonesLimit(_ limit: Int) {
    guard snapshot.midtonesMode != nil, snapshot.midtonesLimit != limit else { return }
    snapshot.midtonesLimit = limit
    perform(.midtonesLimit(limit))
  }

  func setMidtones(_ amount: Int) {
    guard let current = snapshot.midtones, current != amount else { return }
    if current > 0 { previousMidtones = current }
    snapshot.midtones = amount
    perform(.midtones(amount))
  }

  func toggleMidtones() {
    guard manualMidtones else { return }
    setMidtones(snapshot.midtones == 0 ? previousMidtones : 0)
  }

  func gain(_ band: Int) -> Double {
    let indices = Self.audioBands[band]
    return snapshot.audioGains[indices].reduce(0, +) / Double(indices.count)
  }

  func gainBinding(_ band: Int) -> Binding<Double> {
    Binding(get: { self.gain(band) }, set: { value in
      self.setGain(value, for: Self.audioBands[band])
    })
  }

  private func setGain(_ value: Double, for indices: Range<Int>) {
    guard value.isFinite else { return }
    let gain = value.rounded()
    var gains = snapshot.audioGains
    // A custom band's average may already match even when its frequencies differ.
    guard indices.contains(where: { gains[$0] != gain }) else { return }
    for index in indices { gains[index] = gain }
    snapshot.audioGains = gains
    perform(.equalizer(gains))
  }

  func cycleSubtitleStyle(_ direction: Int) {
    guard !styles.isEmpty else { return }
    let current = styles.firstIndex { $0.id == snapshot.subtitleStyle } ?? 0
    let next = (current + direction % styles.count + styles.count) % styles.count
    snapshot.subtitleStyle = styles[next].id
    perform(.style(styles[next].id))
  }

  var subtitleTimingDescription: String {
    let delay = snapshot.subtitleDelay
    if abs(delay) < 0.05 { return "0.0 s" }
    let seconds = abs(delay).formatted(.number.precision(.fractionLength(1)))
    return "\(seconds) s \(delay < 0 ? "earlier" : "later")"
  }

  // Keep zero centered across the requested ±40-second adjustment range.
  // Expand symmetrically for larger offsets set outside this control.
  var subtitleTimingRange: ClosedRange<Double> {
    let extent = max(40, ceil(abs(snapshot.subtitleDelay)))
    return -extent...extent
  }

  func subtitleDelayBinding() -> Binding<Double> {
    Binding(get: { self.snapshot.subtitleDelay }, set: { self.setSubtitleDelay($0) })
  }

  func setSubtitleDelay(_ value: Double) {
    guard value.isFinite else { return }
    let delay = (value * 10).rounded() / 10
    snapshot.subtitleDelay = delay == 0 ? 0 : delay
    perform(.subtitleDelay(snapshot.subtitleDelay))
  }

  func nudgeSubtitleDelay(_ amount: Double) {
    setSubtitleDelay(snapshot.subtitleDelay + amount)
  }

  func resetMidtones() {
    setMidtones(0)
    setMidtonesMode(.manual)
    setMidtonesLimit(50)
  }

  func resetImage() {
    resetMidtones()
    for index in snapshot.videoValues.indices { imageBinding(index).wrappedValue = 0 }
  }

  func resetAudio() {
    setGain(0, for: snapshot.audioGains.indices)
  }
}

/// The window has a fixed initial size and user-owned resizing. SwiftUI never
/// supplies window size constraints when a slider label or selection changes.
@MainActor
final class PlaybackSettingsPanel: NSPanel {
  // Playback panel dimensions belong to this window, not to SwiftUI content.
  static let preferredContentSize = NSSize(width: 740, height: 740)
  static let minimumContentSize = NSSize(width: 700, height: 600)
  static let maximumContentSize = NSSize(width: 780, height: 900)

  static func normalizedContentSize(_ proposed: NSSize, visibleSize: NSSize) -> NSSize {
    let maximumWidth = min(maximumContentSize.width, visibleSize.width)
    let maximumHeight = min(maximumContentSize.height, visibleSize.height)
    return NSSize(width: min(max(proposed.width, min(minimumContentSize.width, maximumWidth)), maximumWidth),
                  height: min(max(proposed.height, min(minimumContentSize.height, maximumHeight)), maximumHeight))
  }

  init(model: PlaybackSettingsModel) {
    super.init(contentRect: NSRect(origin: .zero, size: Self.preferredContentSize),
               styleMask: [.titled, .closable, .resizable, .miniaturizable],
               backing: .buffered, defer: false)
    title = "Quick Settings"
    isReleasedWhenClosed = false
    contentMinSize = Self.minimumContentSize
    contentMaxSize = Self.maximumContentSize
    let content = NSView()
    contentView = content
    let host = PlaybackSettingsHostingView(rootView: PlaybackSettingsView(model: model))
    host.sizingOptions = []
    host.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(host)
    let guide = contentLayoutGuide as! NSLayoutGuide
    NSLayoutConstraint.activate([
      host.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      host.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      host.topAnchor.constraint(equalTo: guide.topAnchor),
      host.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
  }

  override func cancelOperation(_ sender: Any?) { performClose(sender) }

  /// Apply the same bounds after AppKit restores a legacy autosaved frame.
  /// NSWindow's resize limits do not constrain a programmatic frame restore.
  func normalizeSavedFrame() {
    guard let screen = self.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
    let visible = screen.visibleFrame
    let availableContent = contentRect(forFrameRect: visible).size
    let restoredSize = contentRect(forFrameRect: frame).size
    let legacySize = restoredSize.width < Self.minimumContentSize.width ||
      restoredSize.width > Self.maximumContentSize.width ||
      restoredSize.height < Self.minimumContentSize.height ||
      restoredSize.height > Self.maximumContentSize.height
    let size = Self.normalizedContentSize(legacySize ? Self.preferredContentSize : restoredSize,
                                          visibleSize: availableContent)
    contentMinSize = NSSize(width: min(Self.minimumContentSize.width, availableContent.width),
                            height: min(Self.minimumContentSize.height, availableContent.height))
    contentMaxSize = NSSize(width: min(Self.maximumContentSize.width, availableContent.width),
                            height: min(Self.maximumContentSize.height, availableContent.height))
    var normalized = frameRect(forContentRect: NSRect(origin: .zero, size: size))
    normalized.origin.x = min(max(frame.minX, visible.minX), visible.maxX - normalized.width)
    normalized.origin.y = min(max(frame.maxY - normalized.height, visible.minY),
                              visible.maxY - normalized.height)
    setFrame(normalized, display: false)
  }
}

typealias PlaybackSettingsHostingView = NSHostingView<PlaybackSettingsView>

struct PlaybackSettingsView: View {
  @ObservedObject var model: PlaybackSettingsModel
  private let imageLabels = ["Brightness", "Contrast", "Saturation", "Gamma", "Hue"]
  private let bandLabels = ["Bass", "Mid", "Treble"]
  var body: some View {
    VStack {
      HStack {
        Picker("Quick Settings", selection: $model.section) {
          Text("Picture").tag(PlaybackSettingsTrackKind.video)
          Text("Audio").tag(PlaybackSettingsTrackKind.audio)
          Text("Subtitles").tag(PlaybackSettingsTrackKind.subtitles)
        }
        .labelsHidden().pickerStyle(.segmented)
        Button(action: model.dismiss) { Image(systemName: "xmark") }
          .buttonStyle(.borderless).accessibilityLabel("Close Quick Settings")
      }
      .padding(.horizontal)
      Form {
        switch model.section {
        case .video: videoSection
        case .audio: audioSection
        case .subtitles: subtitleSection
        }
      }
      .formStyle(.grouped)
      .scrollContentBackground(.hidden)
    }
    .padding(.top)
  }

  @ViewBuilder private var videoSection: some View {
    Section { videoMenu }
    Section("Picture adjustments") {
      if let amount = model.snapshot.midtones {
        HStack {
          if model.usesMidtonesButton {
            Toggle(model.midtonesControl.title, isOn: Binding(get: { amount > 0 }, set: { _ in model.toggleMidtones() }))
          } else {
            Slider(value: model.midtonesBinding, in: 0...100, step: 1,
                   onEditingChanged: model.setEditing) { Text(model.midtonesControl.title) }
              .disabled(model.snapshot.midtonesMode == .automatic)
            Text("\(model.displayedMidtones)").monospacedDigit().frame(width: 32, alignment: .trailing)
          }
          MidtonesMenu(model: model)
        }
        if model.snapshot.midtonesMode != nil { MidtonesButtons(model: model) }
      }
      Grid(horizontalSpacing: 12, verticalSpacing: 8) {
        ForEach(imageLabels.indices, id: \.self) { index in
          sliderRow(imageLabels[index], value: model.imageBinding(index), range: -100...100, unit: "")
        }
      }
      .disabled(!model.snapshot.hasMedia)
      Button("Reset", action: model.resetImage).disabled(!model.snapshot.hasMedia)
    }
  }

  @ViewBuilder private var audioSection: some View {
    Section { audioMenu }
    Section("Equalizer") {
      Grid(horizontalSpacing: 12, verticalSpacing: 8) {
        ForEach(bandLabels.indices, id: \.self) { index in
          sliderRow(bandLabels[index], value: model.gainBinding(index), range: -12...12, unit: " dB")
        }
      }
      .disabled(!model.snapshot.hasMedia)
      Button("Reset", action: model.resetAudio).disabled(!model.snapshot.hasMedia)
    }
  }

  @ViewBuilder private var subtitleSection: some View {
    Section {
        Toggle("Show subtitles", isOn: Binding(get: { model.snapshot.subtitleID > 0 && model.snapshot.subtitleVisible }, set: {
          model.snapshot.subtitleVisible = $0
          model.perform(.subtitleVisibility($0))
        }))
        .toggleStyle(.switch)
        .disabled(!model.snapshot.hasMedia || model.snapshot.subtitleID == 0)
      subtitleMenu
      Button { model.perform(.onlineSubtitles) } label: {
        Label("Find Online Subtitles…", systemImage: "magnifyingglass")
      }
        .buttonStyle(.borderless)
        .disabled(!model.snapshot.hasMedia)
    }
    Section { subtitleTiming }
    Section("Subtitle style") {
      SubtitleStyleSelector(model: model)
      if model.snapshot.imageSubtitles {
        Text("Image subtitles use their embedded appearance.")
          .font(.caption).foregroundStyle(.secondary)
      }
    }

  }

  private var subtitleTiming: some View {
    VStack(alignment: .leading) {
      HStack {
        Text("Subtitle timing").font(.headline)
        Spacer()
        Button("Reset") { model.setSubtitleDelay(0) }
          .buttonStyle(.borderless)
          .disabled(model.snapshot.subtitleDelay == 0)
      }
      HStack {
        Button { model.nudgeSubtitleDelay(-0.1) } label: {
          Label("Earlier", systemImage: "arrow.left")
        }
        .buttonStyle(.borderless)
        .help("Show subtitles 0.1 seconds earlier")
        Slider(value: model.subtitleDelayBinding(), in: model.subtitleTimingRange, step: 0.1,
               onEditingChanged: model.setEditing) { Text("Subtitle timing") }
          .labelsHidden()
          .accessibilityValue(model.subtitleTimingDescription)
          .help("Move left to show subtitles earlier, or right to show them later")
        Button { model.nudgeSubtitleDelay(0.1) } label: {
          Label("Later", systemImage: "arrow.right")
        }
        .buttonStyle(.borderless)
        .help("Show subtitles 0.1 seconds later")
      }
      Text(model.subtitleTimingDescription)
        .font(.callout.monospacedDigit())
        .frame(maxWidth: .infinity)
      Text("If text appears after the words, move it earlier.")
        .font(.caption).foregroundStyle(.secondary)
    }
    .disabled(!model.snapshot.hasMedia || model.snapshot.subtitleID == 0)
  }

  private func sliderRow(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String) -> some View {
    GridRow {
      Text(label).gridColumnAlignment(.leading)
      Slider(value: value, in: range, step: 1, onEditingChanged: model.setEditing) { Text(label) }
        .labelsHidden()
        .accessibilityValue("\(Int(value.wrappedValue.rounded()))\(unit)")
      // Reserve the actual widest formatted value, rather than letting the value
      // determine the slider/window width during an edit. No invented width metric.
      Text("−100\(unit)").hidden()
        .overlay(alignment: .trailing) {
          Text("\(Int(value.wrappedValue.rounded()))\(unit)")
        }
        .monospacedDigit().foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }
  }

  @ViewBuilder private var videoMenu: some View {
    Toggle("Video", isOn: Binding(get: {
      model.snapshot.videoTracks.contains { $0.id == model.snapshot.videoID }
    }, set: { enabled in
      model.perform(.track(.video, enabled ? (model.snapshot.videoTracks.first?.id ?? 0) : 0))
    }))
    .disabled(!model.snapshot.hasMedia || model.snapshot.videoTracks.isEmpty)
    trackPicker("Video track", tracks: model.snapshot.videoTracks, selected: model.snapshot.videoID, kind: .video)
    Menu("Crop") {
      Button("None") { model.perform(.crop("")) }
      ForEach(["16:9", "4:3", "1:1", "2.35:1"], id: \.self) { ratio in
        Button(ratio) { model.perform(.crop(ratio)) }
      }
    }.disabled(!model.snapshot.hasMedia)
  }

  @ViewBuilder private var audioMenu: some View {
    Toggle("Audio", isOn: Binding(get: {
      model.snapshot.audioTracks.contains { $0.id == model.snapshot.audioID }
    }, set: { enabled in
      model.perform(.track(.audio, enabled ? (model.snapshot.audioTracks.first?.id ?? 0) : 0))
    }))
    .disabled(!model.snapshot.hasMedia || model.snapshot.audioTracks.isEmpty)
    trackPicker("Audio track", tracks: model.snapshot.audioTracks, selected: model.snapshot.audioID, kind: .audio)
    Picker("Output", selection: Binding(get: { model.snapshot.audioDevice }, set: {
      model.snapshot.audioDevice = $0
      model.perform(.audioDevice($0))
    })) {
      ForEach(model.snapshot.audioDevices) { Text($0.title).tag($0.id) }
    }.disabled(!model.snapshot.hasMedia)
    Button("Load External Audio…") { model.perform(.externalAudio) }
      .disabled(!model.snapshot.hasMedia)
  }

  @ViewBuilder private var subtitleMenu: some View {
    trackPicker("Subtitle track", tracks: model.snapshot.subtitleTracks, selected: model.snapshot.subtitleID, kind: .subtitles)
    Button("Load External Subtitles…") { model.perform(.externalSubtitles) }
      .disabled(!model.snapshot.hasMedia)
    Picker("Style override", selection: Binding(get: { model.snapshot.subtitleOverride }, set: {
      model.snapshot.subtitleOverride = $0
      model.perform(.subtitleOverride($0))
    })) {
      ForEach(model.overrides) { Text($0.title).tag($0.id) }
    }
  }

  private func trackPicker(_ title: String, tracks: [PlaybackSettingsChoice], selected: Int,
                           kind: PlaybackSettingsTrackKind) -> some View {
    Menu(title) {
      ForEach(tracks) { track in
        Button {
          model.perform(.track(kind, track.id))
        } label: {
          if track.id == selected { Label(track.title, systemImage: "checkmark") }
          else { Text(track.title) }
        }
        .disabled(kind == .subtitles && track.id == model.snapshot.secondarySubtitleID)
      }
    }
    .disabled(!model.snapshot.hasMedia || tracks.isEmpty)
  }
}


private struct MidtonesButtons: View {
  @ObservedObject var model: PlaybackSettingsModel

  private func button(_ title: String, _ mode: MidtonesMode) -> some View {
    let selected = model.snapshot.midtonesMode == mode
    return Button { model.toggleMidtonesMode(mode) } label: {
      HStack(spacing: 4) {
        if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
        Text(title).monospacedDigit().lineLimit(1)
      }
      .fontWeight(selected ? .semibold : .regular)
      .frame(maxWidth: .infinity).frame(height: 28).contentShape(Capsule())
    }
    .buttonStyle(PlaybackFeatureButtonStyle())
    .glassEffect(.regular.interactive(), in: .capsule)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  var body: some View {
    HStack(spacing: 6) {
      button("Auto", .automatic)
        .help("Adjust Midtones for each scene. Press again for manual control.")
      button("Up to \(model.snapshot.midtonesLimit)", .limited)
        .help("Adjust Midtones for each scene up to the slider value. Press again for manual control.")
    }
  }
}

private struct MidtonesMenu: View {
  @ObservedObject var model: PlaybackSettingsModel

  var body: some View {
    Menu {
      Picker("Control", selection: $model.midtonesControl) {
        ForEach(MidtonesControl.allCases, id: \.self) { control in
          Text(control.menuTitle).tag(control)
        }
      }.pickerStyle(.inline)
      Divider()
      Button("Reset to Default", action: model.resetMidtones)
        .disabled(model.manualMidtones && model.snapshot.midtones == 0 && model.snapshot.midtonesLimit == 50)
    } label: {
      Label("Midtone control", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    .help("Choose a slider or button")
  }
}

/// The same card layout is used by every embedded OSC location.
struct PlaybackFeatureBadge: View {
  let symbol: String
  var size: CGFloat = 40
  let enabled: Bool
  let headroom: CGFloat

  var body: some View {
    ZStack {
      Circle().fill(enabled
                    ? Color(nsColor: NSColor(red: 1, green: 1, blue: 1, alpha: 1, linearExposure: max(1, headroom)))
                    : Color.white.opacity(0.3))
      Image(systemName: symbol)
        .symbolRenderingMode(.monochrome)
        .font(.system(size: size * 0.45, weight: .semibold))
        .foregroundStyle(Color.black)
    }
    .frame(width: size, height: size)
    .allowedDynamicRange(.high)
    .accessibilityHidden(true)
  }
}

struct AdjustmentGlyph: View {
  let symbol: String
  let headroom: CGFloat

  var body: some View {
    Image(systemName: symbol)
      .symbolRenderingMode(.monochrome)
      .hidden()
      .overlay {
        Color(nsColor: NSColor(red: 1, green: 1, blue: 1, alpha: 1, linearExposure: headroom))
          .mask { Image(systemName: symbol).symbolRenderingMode(.monochrome) }
      }
      .allowedDynamicRange(headroom > 1 ? .high : .standard)
      .accessibilityHidden(true)
  }
}

struct TrackMarquee: View {
  let title: String
  let hovered: Bool
  let selected: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hoveredAt: Date?
  @State private var textWidth: CGFloat = 0

  private let textInset: CGFloat = 8

  static func offset(elapsed: TimeInterval, width: CGFloat, gap: CGFloat) -> CGFloat {
    let cycle = width + gap
    guard cycle > 0 else { return 0 }
    return -CGFloat(max(0, elapsed - 0.2) / 0.03).truncatingRemainder(dividingBy: cycle)
  }

  var body: some View {
    GeometryReader { viewport in
      ZStack(alignment: .leading) {
        Text(title).fixedSize().hidden()
          .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
        if let hoveredAt, textWidth > viewport.size.width - 2 * textInset, !reduceMotion {
          TimelineView(.animation(minimumInterval: 0.03)) { tick in
            HStack(spacing: 8) { Text(title); Text(title) }
              .fixedSize()
              .offset(x: textInset + Self.offset(elapsed: tick.date.timeIntervalSince(hoveredAt), width: textWidth, gap: 8))
          }
        } else {
          Text(title).lineLimit(1).padding(.horizontal, textInset)
            .frame(width: viewport.size.width, alignment: .leading)
        }
      }
      .frame(width: viewport.size.width, height: viewport.size.height, alignment: .leading)
      .clipped()
    }
    .frame(height: 24)
    .background(selected ? Color.white.opacity(0.25) : .clear)
    .clipShape(RoundedRectangle(cornerRadius: 6))
    .contentShape(Rectangle())
    .onChange(of: hovered, initial: true) { _, inside in hoveredAt = inside ? Date() : nil }
    .help(title)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(title)
  }
}

/// Layout guide for controls next to the subtitle that mpv draws on the video.
struct SubtitleCueLayout: Equatable {
  static let sample = "yina subs."
  var text = ""
  var font = "Helvetica"
  var size: CGFloat = 42
  var bold = false
  var italic = false
  var videoSize: CGSize = .zero
  var margin: CGFloat = 22
  var horizontalMargin: CGFloat = 19
  var outline: CGFloat = 0
  var position: CGFloat = 1
  var horizontalAlignment = 1
  var verticalAlignment = 2
  var usesLetterbox = false

  func videoRect(in viewport: CGSize) -> CGRect {
    var video = CGRect(origin: .zero, size: viewport)
    if videoSize.width > 0 && videoSize.height > 0 && !usesLetterbox {
      let scale = min(viewport.width / videoSize.width, viewport.height / videoSize.height)
      let width = videoSize.width * scale, height = videoSize.height * scale
      video = CGRect(x: (viewport.width - width) / 2, y: (viewport.height - height) / 2, width: width, height: height)
    }
    return video
  }

  func frame(in viewport: CGSize) -> CGRect {
    let video = videoRect(in: viewport)
    let factor = video.height / 720
    let base = NSFont(name: font, size: max(1, size * factor)) ?? .systemFont(ofSize: max(1, size * factor))
    var traits: NSFontTraitMask = []
    if bold { traits.insert(.boldFontMask) }
    if italic { traits.insert(.italicFontMask) }
    let styled = traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: traits)
    // libass normalizes the subtitle size to the font's line height, including leading.
    let lineHeight = ("Ag" as NSString).size(withAttributes: [.font: styled]).height
    let face = NSFontManager.shared.convert(styled, toSize: styled.pointSize * max(1, size * factor) / max(1, lineHeight))
    let available = max(1, video.width - 2 * horizontalMargin * factor)
    let ink = (text as NSString).boundingRect(with: CGSize(width: available, height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: face])
    let width = min(available, ceil(ink.width + 2 * outline * factor)), height = max(ceil(ink.height), face.ascender - face.descender)
    let x = horizontalAlignment == 0 ? video.minX + horizontalMargin * factor :
      (horizontalAlignment == 2 ? video.maxX - horizontalMargin * factor - width : video.midX - width / 2)
    let bottom = video.minY + (video.height - margin * factor) * position
    let y = verticalAlignment == 2 ? bottom - height :
      (verticalAlignment == 0 ? video.minY + margin * factor : video.midY - height / 2)
    return CGRect(x: x, y: y, width: width, height: height)
  }
}

private struct SettingsColumnLayout: Layout {
  let scale: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let size = subviews.first?.sizeThatFits(.unspecified) else { return .zero }
    return CGSize(width: size.width * scale, height: size.height * scale)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .unspecified)
  }
}

private struct SubtitleControlsVisibility: ViewModifier {
  let hidden: Bool
  let blurRadius: CGFloat

  func body(content: Content) -> some View {
    content.opacity(hidden ? 0 : 1).blur(radius: hidden ? blurRadius : 0)
  }
}

private struct SubtitleStyleArrow: NSViewRepresentable {
  let previous: Bool
  let action: () -> Void

  final class Arrow: NSButton {
    var activate: () -> Void = {}
    @objc func pressed() { activate() }
    private var trackingPress = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
      trackingPress = isEnabled && bounds.contains(convert(event.locationInWindow, from: nil))
      highlight(trackingPress)
    }
    override func mouseDragged(with event: NSEvent) {
      highlight(trackingPress && bounds.contains(convert(event.locationInWindow, from: nil)))
    }
    override func mouseUp(with event: NSEvent) {
      let inside = bounds.contains(convert(event.locationInWindow, from: nil))
      highlight(false)
      if trackingPress && inside && isEnabled { sendAction(action, to: target) }
      trackingPress = false
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
      isHidden || !frame.contains(point) ? nil : self
    }
  }

  func makeNSView(context: Context) -> Arrow {
    let button = Arrow()
    button.isBordered = false
    button.title = ""
    button.target = button
    button.action = #selector(Arrow.pressed)
    button.setAccessibilityLabel(previous ? "Previous subtitle style" : "Next subtitle style")
    button.setAccessibilityIdentifier(previous ? "PreviousSubtitleStyle" : "NextSubtitleStyle")
    return button
  }

  func updateNSView(_ button: Arrow, context: Context) {
    button.activate = action
  }
}

/// Only exposed video initiates a window drag. A click on the same surface dismisses settings.
struct SettingsVideoBackground: NSViewRepresentable {
  let dismiss: () -> Void

  final class Background: NSView {
    var dismiss: () -> Void = {}
    private var start: NSPoint?
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
    override func mouseDragged(with event: NSEvent) {
      guard let start, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 3 else { return }
      self.start = nil
      guard let window, !window.styleMask.contains(.fullScreen) else { return }
      window.performDrag(with: event)
    }
    override func mouseUp(with event: NSEvent) {
      if start != nil { dismiss() }
      start = nil
    }
  }

  func makeNSView(context: Context) -> Background { Background() }
  func updateNSView(_ view: Background, context: Context) { view.dismiss = dismiss }
}

struct PlaybackSettingsCards: View {
  @ObservedObject var model: PlaybackSettingsModel
  var expanded = true
  var dismissOutside: () -> Void = {}
  var dissolveRadius: CGFloat = 0
  var displayHeadroom: () -> CGFloat = { 1 }
  private var foreground: Color { Color(nsColor: NSColor(red: 1, green: 1, blue: 1, alpha: 1, linearExposure: displayHeadroom())) }
  let isPlaying: () -> Bool
  @State private var hoveredTrack: PlaybackSettingsTrackKind?
  @State private var hoveredID: Int?
  @State private var cropOpen = false
  @State private var equalizerDragStart: [Int: Double] = [:]
  private let cardWidth: CGFloat = 198.8

  private var cardHitArea: some View {
    Color.clear.contentShape(RoundedRectangle(cornerRadius: 24)).onTapGesture {}
  }

  private func bubble<Content: View>(_ content: Content) -> some View {
    content.background { cardHitArea }.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
  }

  private func trackCard(_ title: String, kind: PlaybackSettingsTrackKind,
                         tracks: [PlaybackSettingsChoice], selected: Int,
                         height: CGFloat = 138) -> some View {
    bubble(
      ZStack(alignment: .topLeading) {
        ScrollView {
          VStack(spacing: 4) {
            ForEach(tracks) { track in
              Button { model.perform(.track(kind, track.id)) } label: {
                HStack(spacing: 8) {
                  if !track.locale.isEmpty { Text(track.locale).lineLimit(1).frame(width: 30, alignment: .leading) }
                  TrackMarquee(title: track.title, hovered: hoveredTrack == kind && hoveredID == track.id,
                               selected: track.id == selected)
                }.contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .onHover { inside in
                if inside { hoveredTrack = kind; hoveredID = track.id }
                else if hoveredTrack == kind && hoveredID == track.id { hoveredID = nil }
              }
              .disabled(kind == .subtitles && track.id == model.snapshot.secondarySubtitleID)
              .accessibilityAddTraits(track.id == selected ? .isSelected : [])
              .visualEffect { effect, geometry in
                let center = geometry.frame(in: .named(kind)).midY
                let edge = min((center - 23) / 12, (height - center) / 12)
                return effect.blur(radius: 4 * (1 - min(max(edge, 0), 1)))
              }
            }
          }.padding(.horizontal, 12).padding(.top, 35).padding(.bottom, 12)
            .background(TrackScrollAxis())
        }.coordinateSpace(name: kind).scrollIndicators(.hidden)
        HStack {
          Text(title)
          Spacer()
          if kind == .audio {
            AutoGainButton(state: model.snapshot.autoGain, enabled: model.snapshot.audioID > 0, tint: foreground) {
              model.perform(.toggleAutoGain)
            }
            .buttonStyle(.plain)
            .fixedSize()
          } else if kind == .subtitles {
            HStack(spacing: 2) {
              timingArrow(earlier: true)
              timingArrow(earlier: false)
            }
          } else if kind == .video {
            Button { cropOpen.toggle() } label: { Image(systemName: "crop") }
              .buttonStyle(.plain).accessibilityLabel("Crop")
              .popover(isPresented: $cropOpen, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 0) {
                  ForEach(["None", "16:9", "4:3", "1:1", "2.35:1"], id: \.self) { ratio in
                    Button { model.perform(.crop(ratio)); cropOpen = false } label: {
                      HStack { Text(ratio); Spacer(); if model.snapshot.crop == ratio { Image(systemName: "checkmark") } }
                        .frame(width: 100, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                  }
                }.padding(8)
              }
          }
        }.padding(.horizontal, 12).padding(.top, 8)
      }
      .frame(width: cardWidth, height: height)
      .clipShape(RoundedRectangle(cornerRadius: 24))
    )
  }

  private func neutralSlider(_ title: String, symbol: String, index: Int) -> some View {
    let value = model.imageBinding(index)
    let snapped = Binding<Double>(get: { value.wrappedValue }, set: { newValue in
      let next = abs(newValue) <= 5 ? 0 : newValue.rounded()
      if value.wrappedValue != 0 && next == 0 {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
      }
      value.wrappedValue = next
    })
    return pictureSlider(title, symbol: symbol, value: snapped, range: -100...100)
  }

  private func pictureSlider(_ title: String, symbol: String, value: Binding<Double>,
                             range: ClosedRange<Double>) -> some View {
    let centered = range.lowerBound < 0
    let fraction = (value.wrappedValue - range.lowerBound) / (range.upperBound - range.lowerBound)
    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Text(title)
        Spacer()
        Text(String(centered ? Int(value.wrappedValue) : model.displayedMidtones))
          .monospacedDigit().foregroundStyle(foreground.opacity(0.7))
        if !centered { MidtonesMenu(model: model) }
      }
      HStack(spacing: 8) {
        AdjustmentGlyph(symbol: symbol, headroom: displayHeadroom()).frame(width: 24)
        Slider(value: value, in: range, onEditingChanged: model.setEditing)
          .tint(foreground).controlSize(.small)
          .accessibilityLabel(!centered && model.snapshot.midtonesMode == .limited ? "Maximum Midtones" : title)
          .accessibilityValue(String(Int(value.wrappedValue)))
          .modifier(PlaybackSliderThumb(fraction: fraction, controlSize: .small, headroom: displayHeadroom()))
          .overlay {
            if centered { Rectangle().fill(foreground.opacity(0.7)).frame(width: 1, height: 9).allowsHitTesting(false) }
          }
          .contextMenu {
            Button("Reset to Default") {
              if centered { value.wrappedValue = 0 } else { model.resetMidtones() }
            }
          }
          .disabled(!centered && model.snapshot.midtonesMode == .automatic)
      }.frame(height: 18)
    }.padding(12).frame(width: cardWidth, height: 66)
      .background { cardHitArea.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24)) }
  }

  private func timingArrow(earlier: Bool) -> some View {
    let label = earlier ? "Subtitles earlier" : "Subtitles later"
    return Button { model.nudgeSubtitleDelay(earlier ? -0.1 : 0.1) } label: {
      Image(systemName: earlier ? "arrow.left" : "arrow.right")
        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        .allowedDynamicRange(.standard)
        .frame(width: 24, height: 24).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(model.snapshot.subtitleID <= 0)
    .accessibilityLabel(label)
    .accessibilityValue(model.subtitleTimingDescription)
    .help("\(label) by 0.1 s · \(model.subtitleTimingDescription)")
  }

  private var equalizer: some View {
    bubble(GeometryReader { geometry in
      ZStack {
        if model.snapshot.audioID > 0 {
          PlaybackDotAnimation(playing: isPlaying(), headroom: displayHeadroom())
        }
        PlaybackEQCurve(headroom: displayHeadroom(), bass: model.gain(0),
                          mid: model.gain(1), treble: model.gain(2))
        HStack(spacing: 0) {
          ForEach(0..<3) { band in
            Color.clear.contentShape(Rectangle())
              .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let start = equalizerDragStart[band] ?? model.gain(band)
                if equalizerDragStart[band] == nil { equalizerDragStart[band] = start; model.setEditing(true) }
                let delta = Double(value.translation.height / max(geometry.size.height, 1)) * 24
                model.gainBinding(band).wrappedValue = min(max(start - delta, -12), 12)
              }.onEnded { _ in equalizerDragStart[band] = nil; model.setEditing(false) })
              .simultaneousGesture(TapGesture(count: 2).onEnded { model.gainBinding(band).wrappedValue = 0 })
              .accessibilityLabel(["Bass", "Mid", "Treble"][band])
              .accessibilityValue("\(Int(model.gain(band))) decibels")
          }
        }
      }
    }.frame(width: cardWidth, height: 70).frame(width: cardWidth, height: 138))
  }

  var audioColumn: some View {
    VStack(spacing: 6) {
      trackCard("Audio", kind: .audio, tracks: model.snapshot.audioTracks, selected: model.snapshot.audioID)
      if model.snapshot.atmosAvailable {
        featureToggle("Atmos", symbol: "person.spatialaudio.fill", enabled: model.snapshot.atmosEnabled,
                      available: true) { model.perform(.toggleAtmos) }
      }
      trackCard("Subtitle", kind: .subtitles, tracks: model.snapshot.subtitleTracks, selected: model.snapshot.subtitleID)
      equalizer
    }
  }

  private func featureToggle(_ title: String, symbol: String, enabled: Bool, available: Bool,
                             action: @escaping () -> Void) -> some View {
    let status = available ? (enabled ? "On" : "Off") : "Unavailable"
    return bubble(Button(action: action) {
      HStack(spacing: 8) {
        PlaybackFeatureBadge(symbol: symbol, enabled: enabled, headroom: displayHeadroom())
        VStack(alignment: .leading, spacing: 1) {
          Text(title)
          Text(status).foregroundStyle(foreground)
        }.lineLimit(1).minimumScaleFactor(0.75)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 12)
      .frame(width: cardWidth, height: 66)
      .contentShape(Rectangle())
    }
    .buttonStyle(PlaybackFeatureButtonStyle()).disabled(!available)
    .accessibilityLabel(title).accessibilityValue(status)
    .allowedDynamicRange(displayHeadroom() > 1 ? .high : .standard))
  }

  var videoColumn: some View {
    VStack(alignment: .trailing, spacing: 6) {
      trackCard("Video", kind: .video, tracks: model.snapshot.videoTracks, selected: model.snapshot.videoID, height: 69)
      featureToggle("HDR", symbol: model.snapshot.hdrEnabled ? "sun.max.fill" : "sun.max",
                    enabled: model.snapshot.hdrEnabled, available: model.snapshot.hdrAvailable) { model.perform(.toggleHDR) }
      if let amount = model.snapshot.midtones {
        if model.usesMidtonesButton {
          featureToggle(model.midtonesControl.title, symbol: "sun.horizon.fill", enabled: amount > 0,
                        available: true, action: model.toggleMidtones)
            .overlay(alignment: .trailing) { MidtonesMenu(model: model).padding(.trailing, 12) }
        } else {
          pictureSlider(model.midtonesControl.title, symbol: "sun.horizon.fill",
                        value: model.midtonesBinding, range: 0...100)
        }
        if model.snapshot.midtonesMode != nil {
          MidtonesButtons(model: model).frame(width: cardWidth, height: 28)
        }
      }
      neutralSlider("Brightness", symbol: "sun.max", index: 0)
      neutralSlider("Contrast", symbol: "circle.lefthalf.filled", index: 1)
      neutralSlider("Saturation", symbol: "drop.fill", index: 2)
      neutralSlider("Gamma", symbol: "chart.xyaxis.line", index: 3)
    }
  }

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private let edgeInset: CGFloat = 24

  private func subtitleControls(in viewport: CGSize, scale: CGFloat) -> some View {
    let layout = model.snapshot.settingsCue
    let cue = layout.frame(in: viewport)
    let glyphSize = min(36 * scale, max(18 * scale, layout.size * layout.videoRect(in: viewport).height / 720 * 0.7))
    let targetHeight = 66 * scale
    let arrowY = min(max(cue.midY, targetHeight / 2), viewport.height - targetHeight / 2)
    let arrowWidth = min(cardWidth * scale, viewport.width / 3)
    return ZStack {
      if model.snapshot.showsSubtitleSample || (model.snapshot.subtitleID > 0 && model.snapshot.subtitleVisible && !model.snapshot.imageSubtitles) {
        ForEach([true, false], id: \.self) { previous in
          let inner = previous ? min(max(cue.minX, 32 * scale), viewport.width)
                               : max(min(cue.maxX, viewport.width - 32 * scale), 0)
          let width = min(arrowWidth, previous ? inner : viewport.width - inner)
          SubtitleStyleArrow(previous: previous) {
            model.cycleSubtitleStyle(previous ? -1 : 1)
          }
          .frame(width: width, height: targetHeight)
          .overlay(alignment: previous ? .trailing : .leading) {
            AdjustmentGlyph(symbol: previous ? "chevron.left" : "chevron.right", headroom: displayHeadroom())
              .font(.system(size: glyphSize, weight: .medium))
              .padding(.horizontal, 8 * scale)
              .allowsHitTesting(false)
          }
          .position(x: inner + (previous ? -width : width) / 2, y: arrowY)
        }
      }
    }.animation(reduceMotion ? nil : .smooth(duration: 0.3), value: layout)
  }

  private func fitColumn<Content: View>(_ column: Content, scale: CGFloat) -> some View {
    SettingsColumnLayout(scale: scale) { column.fixedSize().scaleEffect(scale) }
  }

  var body: some View {
    GeometryReader { viewport in
      let size = viewport.size
      let scale = min(1, max(1, size.height - 80) / 440, max(1, size.width - 2 * edgeInset) / (3 * cardWidth))
      let extraRow = model.snapshot.atmosAvailable || model.snapshot.midtones != nil
      let columnHeight: CGFloat = model.snapshot.midtonesMode == nil ? 501 : 535
      let columnScale = extraRow ? min(scale, max(1, size.height - 2 * edgeInset) / columnHeight) : scale
      ZStack {
        if expanded { SettingsVideoBackground(dismiss: dismissOutside).transition(.identity) }
        subtitleControls(in: size, scale: scale)
          .modifier(SubtitleControlsVisibility(hidden: !expanded, blurRadius: reduceMotion ? 0 : dissolveRadius))
        HStack(spacing: 0) {
          fitColumn(audioColumn, scale: columnScale).padding(.leading, edgeInset)
            .offset(x: expanded ? 0 : -(cardWidth * columnScale + edgeInset))
          Spacer(minLength: 0)
          fitColumn(videoColumn, scale: columnScale).padding(.trailing, edgeInset)
            .offset(x: expanded ? 0 : cardWidth * columnScale + edgeInset)
        }
      }.font(.system(size: 12)).foregroundStyle(foreground)
        .accessibilityHidden(!expanded).allowsHitTesting(expanded)
    }
    .allowedDynamicRange(displayHeadroom() > 1 ? .high : .standard)
  }
}

struct AutoGainButton: View {
  let state: PlaybackAutoGainState
  let enabled: Bool
  let tint: Color
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      switch state {
      case .off:
        Image(systemName: "speaker.wave.3")
      case .measuring(let percent):
        Text("\(percent)%").padding(.horizontal, 2)
      case .applied(let gain):
        Text(String(format: "+%.1f dB", gain)).padding(.horizontal, 2)
      case .unavailable:
        Image(systemName: "exclamationmark.circle")
      }
    }
    .font(.system(size: NSFont.systemFontSize(for: .small)))
    .foregroundStyle(tint)
    .disabled(!enabled)
    .help(state.label)
    .accessibilityLabel(state.label)
    .accessibilityIdentifier("PlaybackAutoGain")
  }
}

private struct PlaybackFeatureButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
  }
}

private struct TrackScrollAxis: NSViewRepresentable {
  final class Probe: NSView {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      enclosingScrollView?.usesPredominantAxisScrolling = false
      enclosingScrollView?.horizontalScrollElasticity = NSScrollView.Elasticity.none
    }
  }

  func makeNSView(context: Context) -> Probe { Probe() }
  func updateNSView(_ view: Probe, context: Context) {}
}

private struct SubtitleStyleSelector: View {
  @ObservedObject var model: PlaybackSettingsModel

  var body: some View {
    HStack(spacing: 8) {
      Button { model.cycleSubtitleStyle(-1) } label: { Image(systemName: "chevron.left") }
        .accessibilityLabel("Previous subtitle style")
      Text(model.styles.first { $0.id == model.snapshot.subtitleStyle }?.title ?? "Embedded")
      Button { model.cycleSubtitleStyle(1) } label: { Image(systemName: "chevron.right") }
        .accessibilityLabel("Next subtitle style")
    }
    .buttonStyle(.borderless)
    .disabled(model.snapshot.imageSubtitles)
  }
}
