import AppKit

/// Shared native styles for controls presented over playback.
enum PlaybackControlStyle {
  static let clearGlass = NSGlassEffectView.Style.clear

  enum Timeline {
    // Existing docked track and A–B marker metrics.
    static let compactBarRadius: CGFloat = 1.5
    static let compactRemaining = NSColor(white: 0.3, alpha: 0.5)
    static let compactLoopSize = NSSize(width: 3, height: 15)
    static let compactLoopRadius: CGFloat = 1

    static func playedColor(base: NSColor, headroom: CGFloat) -> NSColor {
      guard headroom > 1 else { return base }
      let exposure = OSCExtendedDynamicRange.luminance(intensity: 0.45, headroom: headroom)
      return NSColor(red: 1, green: 1, blue: 1, alpha: 1, linearExposure: exposure)
    }

    static let chapterWidth: CGFloat = 1

    /// The native slider paints its track and thumb together. Reserve the thumb's
    /// entire span, including the half-width of a mark at either edge.
    static func chapterColor(at x: CGFloat, thumb: CGRect, headroom: CGFloat) -> NSColor? {
      let clearance = abs(x - thumb.midX) - (thumb.width + chapterWidth) / 2
      guard clearance > 0 else { return nil }
      let visibility = min(1, clearance)
      if x < thumb.midX { return .black.withAlphaComponent(0.42 * visibility) }
      return playedColor(base: .white, headroom: headroom).withAlphaComponent(0.48 * visibility)
    }
  }

  enum Visibility {
    case appearing, disappearing

    var duration: TimeInterval {
      let key: Preference.Key = self == .appearing ? .oscDissolveAppearDuration : .oscDissolveDisappearDuration
      let maximum: Float = self == .appearing ? 0.75 : 1
      let configured = min(max(Preference.float(for: key), 0.05), maximum)
      return AccessibilityPreferences.adjustedDuration(TimeInterval(configured))
    }

    /// Reduce Motion keeps the opacity transition and omits the moving blur.
    static func usesBlur(duration: TimeInterval) -> Bool {
      duration > 0 && !AccessibilityPreferences.motionReductionEnabled
    }

    static var hiddenBlurRadius: CGFloat {
      CGFloat(min(max(Preference.float(for: .oscDissolveBlurRadius), 0), 48))
    }
  }

  /// Pressure-sensitive transport arrows use the established OSC press response.
  enum TransportPress {
    static let scale: CGFloat = 0.94
    static func duration(pressed: Bool) -> TimeInterval { pressed ? 0.1 : 0.15 }
    static func timing(pressed: Bool) -> CAMediaTimingFunction {
      CAMediaTimingFunction(name: pressed ? .easeInEaseOut : .easeOut)
    }
  }

  static let floatingArrowSide: CGFloat = 32
  static let oscButtonSide: CGFloat = 24

  static func foreground(headroom: CGFloat) -> NSColor {
    OSCExtendedDynamicRange.color(.white, headroom: headroom)
  }
}
