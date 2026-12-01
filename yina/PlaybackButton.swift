import AppKit
import Observation
import SwiftUI

/// What pressing the control will do is meaningful even while a seek is pending.
enum PlaybackButtonState: Equatable {
  enum Action {
    case play, pause

    var symbol: String { self == .play ? "play.fill" : "pause.fill" }
  }

  case ready(Action)
  case seeking(Action)
  case buffering(Action)
  case cache(Action)

  init(_ transport: PlaybackTransport, buffering: Bool = false, cache: Bool = false) {
    let action: Action = !transport.state.active || transport.effectivePaused ? .play : .pause
    self = transport.isSeeking ? .seeking(action) : (buffering ? .buffering(action) : (cache ? .cache(action) : .ready(action)))
  }

  var action: Action {
    switch self {
    case .ready(let action), .seeking(let action), .buffering(let action), .cache(let action): action
    }
  }

  func displayed(showSeeking: Bool, showBuffering: Bool = true) -> Self {
    if case .seeking = self, !showSeeking { return .ready(action) }
    if case .cache = self, !showBuffering { return .ready(action) }
    return self
  }

  var showsActivity: Bool {
    switch self {
    case .seeking, .buffering, .cache: return true
    case .ready: return false
    }
  }
}

/// A read-only projection of one player's transport for all its playback controls.
@Observable final class PlaybackControls {
  private(set) var button: PlaybackButtonState = .ready(.play)

  func update(from transport: PlaybackTransport, buffering: Bool = false, cache: Bool = false) {
    let next = PlaybackButtonState(transport, buffering: buffering, cache: cache)
    if button != next { button = next }
  }
}

/// Every state uses the same symbol box, foreground and native optical alignment.
struct PlaybackButtonGlyph: View {
  let state: PlaybackButtonState
  let foreground: Color
  let animateActivity: Bool
  @ScaledMetric(relativeTo: .body) private var side = NSFont.systemFontSize(for: .large)

  private func symbol(_ name: String) -> some View {
    Image(systemName: name).resizable().scaledToFit().frame(width: side, height: side)
  }

  @ViewBuilder private var content: some View {
    switch state {
    case .ready(let action):
      symbol(action.symbol)
    case .seeking where animateActivity, .buffering where animateActivity, .cache where animateActivity:
      // The native progress view owns its animation. Only its visible strokes receive OSC white.
      foreground.mask {
        ProgressView().progressViewStyle(.circular).controlSize(.small).fixedSize()
      }
    case .seeking, .buffering, .cache:
      symbol("progress.indicator")
    }
  }

  var body: some View {
    content
      .foregroundStyle(foreground)
      .accessibilityHidden(true)
  }
}

struct PlaybackButton: View {
  enum Placement {
    case osc, miniPlayer

    var buttonSide: CGFloat {
      self == .osc ? PlaybackControlStyle.oscButtonSide : PlaybackControlStyle.miniPlayerButtonSide
    }
  }

  let controls: PlaybackControls
  var placement: Placement
  var headroom: CGFloat = 1
  let togglePlayback: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage(Preference.Key.disableAnimations.rawValue, store: AppEnvironment.defaults)
  private var animationsDisabled = Preference.bool(for: .disableAnimations)
  @AppStorage(Preference.Key.showSeekingThrobber.rawValue, store: AppEnvironment.defaults)
  private var showSeeking = Preference.bool(for: .showSeekingThrobber)
  @AppStorage(Preference.Key.showBufferingThrobber.rawValue, store: AppEnvironment.defaults)
  private var showBuffering = Preference.bool(for: .showBufferingThrobber)

  /// One native action and accessibility element under every placement style.
  var button: some View {
    let state = controls.button.displayed(showSeeking: showSeeking, showBuffering: showBuffering)
    let foreground = placement == .miniPlayer ? Color.primary :
      Color(nsColor: PlaybackControlStyle.foreground(headroom: headroom))
    return Button(action: togglePlayback) {
      PlaybackButtonGlyph(state: state, foreground: foreground, animateActivity: !reduceMotion && !animationsDisabled)
        .frame(width: placement.buttonSide, height: placement.buttonSide)
        .contentShape(.rect)
    }
    .accessibilityLabel(state.action == .play ? Text("history_window.menu.play") : Text("menu.pause"))
    .accessibilityValue(activityDescription(state))
    .accessibilityIdentifier("PlaybackToggle")
  }

  private func activityDescription(_ state: PlaybackButtonState) -> Text {
    switch state {
    case .seeking: return Text("main.seeking_indicator")
    case .buffering, .cache: return Text("main.buffering")
    case .ready: return Text(verbatim: "")
    }
  }

  var body: some View {
    button
      .buttonStyle(.plain)
      .fixedSize()
      .allowedDynamicRange(headroom > 1 ? .high : .standard)
  }
}

typealias PlaybackButtonHost = NSHostingView<PlaybackButton>
