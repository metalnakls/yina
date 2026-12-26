import AppKit
import Observation
import SwiftUI

enum OSCTimelineGeometry {
  static func x(for percent: Double, width: CGFloat, knobWidth: CGFloat) -> CGFloat {
    let knob = min(max(knobWidth, 0), max(width, 0))
    return knob / 2 + max(0, width - knob) * CGFloat(min(max(percent, 0), 100) / 100)
  }

  static func fraction(at x: CGFloat, width: CGFloat, knobWidth: CGFloat) -> Double {
    let knob = min(max(knobWidth, 0), max(width, 0))
    let travel = max(1, width - knob)
    return min(max(Double((x - knob / 2) / travel), 0), 1)
  }

  static func percent(at x: CGFloat, width: CGFloat, knobWidth: CGFloat) -> Double {
    fraction(at: x, width: width, knobWidth: knobWidth) * 100
  }

  static func previewSeconds(fraction: Double, duration: Double, frameRate: Double?) -> Double {
    // The label can show the full duration. The decoder needs a frame before EOF.
    let fps = frameRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 24
    return max(0, min(duration * fraction, duration - 1 / fps))
  }
}

/// A presentation snapshot of the player's timeline; PlayerCore remains the playback owner.
@Observable final class OSCTimelineState {
  var percent: Double = 0
  var elapsed = "-:--:--"
  var remaining = "-:--:--"
  var editing = false
  var headroom: CGFloat = 1
  var chapters: [Double] = []
  var loopA: Double?
  var loopB: Double?
  var knobSize: CGSize = .zero
  var hasFrameRate = false
}

struct OSCTimelineActions {
  let seek: (Double) -> Void
  let editingChanged: (Bool) -> Void
  let toggleTime: () -> Void
  let moveLoop: (Bool, Double) -> Void
  let hover: (CGPoint?, CGRect) -> Void
  let setPrecision: (UInt) -> Void
}

/// Shared SwiftUI timeline, including chapter marks and A–B controls.
struct OSCTimelineView: View {
  let timeline: OSCTimelineState
  let actions: OSCTimelineActions
  var docked = false

  private var chapterMarks: some View {
    let width = timeline.knobSize.width
    let percent = timeline.percent
    let chapters = timeline.chapters
    let headroom = timeline.headroom
    return Canvas { context, size in
      let center = OSCTimelineGeometry.x(for: percent, width: size.width, knobWidth: width)
      let thumb = CGRect(x: center - width / 2, y: 0, width: width, height: size.height)
      let markWidth = PlaybackControlStyle.Timeline.chapterWidth
      let height = size.height / 4
      for fraction in chapters {
        let x = OSCTimelineGeometry.x(for: fraction * 100, width: size.width, knobWidth: width)
        guard let color = PlaybackControlStyle.Timeline.chapterColor(at: x, thumb: thumb, headroom: headroom) else { continue }
        let rect = CGRect(x: x - markWidth / 2, y: (size.height - height) / 2, width: markWidth, height: height)
        context.fill(Path(rect), with: .color(Color(nsColor: color)), style: FillStyle(antialiased: false))
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func marker(_ isA: Bool, percent: Double, width: CGFloat) -> some View {
    let size = timeline.knobSize
    return RoundedRectangle(cornerRadius: size.height / 2)
      .fill(Color(nsColor: .mainSliderLoopKnob))
      .frame(width: size.width, height: size.height * 0.75)
      .position(x: OSCTimelineGeometry.x(for: percent, width: width, knobWidth: size.width), y: size.height / 2)
      .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("oscTimeline"))
        .onChanged { value in
          actions.moveLoop(isA, OSCTimelineGeometry.percent(at: value.location.x, width: width, knobWidth: size.width))
        })
      .allowsHitTesting(abs(OSCTimelineGeometry.x(for: percent, width: width, knobWidth: size.width) -
                            OSCTimelineGeometry.x(for: timeline.percent, width: width, knobWidth: size.width)) >= size.width)
      .accessibilityLabel(isA ? "A loop point" : "B loop point")
  }

  var body: some View {
    HStack(spacing: docked ? 2 : OSCDesignMetrics.floatingHorizontalInset) {
      Text(timeline.elapsed)
        .monospacedDigit()
        .frame(minWidth: docked ? 46 : nil)
        .fixedSize()
        .contextMenu { precisionMenu }
      GeometryReader { geometry in
        Slider(value: Binding(get: { timeline.percent }, set: { value in
          timeline.percent = value
          actions.seek(value)
        }), in: 0...100, onEditingChanged: actions.editingChanged)
          .controlSize(docked ? .small : .regular)
          .tint(Color(nsColor: PlaybackControlStyle.Timeline.playedColor(base: .white, headroom: timeline.headroom)))
          .overlay { if !timeline.chapters.isEmpty { chapterMarks } }
          .modifier(PlaybackSliderThumb(fraction: timeline.percent / 100, size: timeline.knobSize, headroom: timeline.headroom))
          .accessibilityLabel("Playback position")
          .overlay {
            GeometryReader { track in
              if let loopA = timeline.loopA { marker(true, percent: loopA, width: track.size.width) }
              if let loopB = timeline.loopB { marker(false, percent: loopB, width: track.size.width) }
            }
            .coordinateSpace(name: "oscTimeline")
          }
          .onContinuousHover { phase in
            let frame = geometry.frame(in: .global)
            switch phase {
            case .active(let point): actions.hover(point, frame)
            case .ended: actions.hover(nil, frame)
            }
          }
      }
      .frame(minWidth: 20, minHeight: timeline.knobSize.height, maxHeight: timeline.knobSize.height)
      .layoutPriority(1)
      Button(action: actions.toggleTime) { Text(timeline.remaining).monospacedDigit().frame(minWidth: docked ? 46 : nil) }
        .buttonStyle(.plain)
        .fixedSize()
        .contextMenu { precisionMenu }
    }
    .font(.system(size: 11))
    .foregroundStyle(Color(nsColor: PlaybackControlStyle.foreground(headroom: timeline.headroom)))
    .allowedDynamicRange(timeline.headroom > 1 ? .high : .standard)
    .environment(\.layoutDirection, .leftToRight)
  }
  @ViewBuilder private var precisionMenu: some View {
    ForEach(Array(["1s", "100ms", "10ms", "1ms"].enumerated()), id: \.offset) { index, label in
      Button(LocalizedStringKey("osc.\(label)")) { actions.setPrecision(UInt(index)) }
    }
    if timeline.hasFrameRate {
      Button(LocalizedStringKey("osc.1frame")) { actions.setPrecision(4) }
    }
  }

}

/// The floating playback row is laid out and rendered in SwiftUI.
struct FloatingOSCTransport: View {
  var playback: PlaybackButton
  let timeline: OSCTimelineState
  let actions: OSCTimelineActions

  var body: some View {
    HStack(spacing: OSCDesignMetrics.floatingHorizontalInset) {
      playback
      OSCTimelineView(timeline: timeline, actions: actions)
        .layoutPriority(1)
    }
    .environment(\.layoutDirection, .leftToRight)
  }
}

struct OSCToolbarItem: Identifiable {
  let id: Int
  let image: NSImage
  let label: String
}

@Observable final class OSCDockedState {
  var leftImage: NSImage?
  var rightImage: NSImage?
  var usesPressure = false
  var toolbar: [OSCToolbarItem] = []
  var volume: Double
  let volumeRange: ClosedRange<Double>
  var muted = false
  var showsVolume = true

  init(volumeRange: ClosedRange<Double>) {
    self.volumeRange = volumeRange
    self.volume = volumeRange.lowerBound
  }
}

/// AppKit owns multilevel pressure events; all other docked controls are SwiftUI.
private struct OSCPressureButton: NSViewRepresentable {
  let button: NSButton
  func makeNSView(context: Context) -> NSButton { button }
  func updateNSView(_ nsView: NSButton, context: Context) {}
}

struct DockedOSCTransport: View {
  var playback: PlaybackButton
  let timeline: OSCTimelineState
  let timelineActions: OSCTimelineActions
  let state: OSCDockedState
  let leftPressureButton: NSButton
  let rightPressureButton: NSButton
  let arrow: (Bool) -> Void
  let toolbarAction: (Int) -> Void
  let toggleMute: () -> Void
  let setVolume: (Double) -> Void
  let volumeHover: (CGRect?) -> Void

  @ViewBuilder private func arrowButton(left: Bool) -> some View {
    if state.usesPressure {
      OSCPressureButton(button: left ? leftPressureButton : rightPressureButton)
        .frame(width: PlaybackControlStyle.oscButtonSide, height: PlaybackControlStyle.oscButtonSide)
    } else {
      Button { arrow(left) } label: {
        if let image = left ? state.leftImage : state.rightImage {
          Image(nsImage: image).frame(width: PlaybackControlStyle.oscButtonSide, height: PlaybackControlStyle.oscButtonSide)
        }
      }
      .buttonStyle(.plain)
      .accessibilityLabel(left ? "Previous" : "Next")
    }
  }

  private var toolbar: some View {
    HStack(spacing: 0) {
      ForEach(state.toolbar) { item in
        Button { toolbarAction(item.id) } label: {
          Image(nsImage: item.image)
            .frame(width: PlaybackControlStyle.oscButtonSide, height: PlaybackControlStyle.oscButtonSide)
        }
        .buttonStyle(.plain)
        .help(item.label)
        .accessibilityLabel(item.label)
      }
    }
  }

  private var volume: some View {
    GeometryReader { geometry in
      HStack(spacing: 4) {
        Button(action: toggleMute) {
          Image(systemName: state.muted ? "speaker.slash.fill" : (state.volume > state.volumeRange.lowerBound ? "speaker.wave.3.fill" : "speaker.fill"))
            .frame(width: PlaybackControlStyle.oscButtonSide, height: PlaybackControlStyle.oscButtonSide)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.muted ? "Unmute" : "Mute")
        Slider(value: Binding(get: { state.volume }, set: setVolume), in: state.volumeRange)
          .controlSize(.mini)
          .modifier(PlaybackSliderThumb(fraction: (state.volume - state.volumeRange.lowerBound) / (state.volumeRange.upperBound - state.volumeRange.lowerBound), controlSize: .mini, headroom: timeline.headroom))
          .frame(width: 70)
          .accessibilityLabel("Volume")
      }
      .padding(.leading, 4)
      .padding(.trailing, 6)
      .onContinuousHover { phase in
        switch phase {
        case .active: volumeHover(geometry.frame(in: .global))
        case .ended: volumeHover(nil)
        }
      }
    }
    .frame(width: PlaybackControlStyle.oscButtonSide + 4 + 70 + 4 + 6, height: PlaybackControlStyle.oscButtonSide)
  }

  var body: some View {
    HStack(spacing: OSCDesignMetrics.floatingHorizontalInset) {
      HStack(spacing: OSCDesignMetrics.dockedTransportSpacing) {
        arrowButton(left: true)
        playback
        arrowButton(left: false)
      }.fixedSize()
      OSCTimelineView(timeline: timeline, actions: timelineActions, docked: true)
        .layoutPriority(1)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 0) { toolbar; if state.showsVolume { volume } }.fixedSize()
        if state.showsVolume { volume.fixedSize() }
        Color.clear.frame(width: 0, height: 0)
      }
    }
    .foregroundStyle(Color(nsColor: PlaybackControlStyle.foreground(headroom: timeline.headroom)))
    .allowedDynamicRange(timeline.headroom > 1 ? .high : .standard)
    .environment(\.layoutDirection, .leftToRight)
  }
}
