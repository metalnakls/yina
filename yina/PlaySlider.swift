//
//  PlaySlider.swift
//  yina
//
//  Created by low-batt on 10/11/21.
//  Copyright © 2021 lhc. All rights reserved.
//

import Cocoa

/// Chapter markers are independent of the system slider's drawing and tracking machinery.
private final class SliderChapterMarks: NSView {
  weak var slider: PlaySlider?

  override var isFlipped: Bool { slider?.isFlipped ?? false }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    guard let slider, slider.drawChapters,
          let controller = slider.window?.windowController as? PlayerWindowController,
          let duration = controller.player.info.videoDuration?.second, duration > 0 else { return }
    let bar = slider.sliderCell.barRect(flipped: slider.isFlipped)
    let thumb = slider.sliderCell.knobRect(flipped: slider.isFlipped)
    let headroom = slider.extendedDynamicRangeHeadroom
    let width = PlaybackControlStyle.Timeline.chapterWidth
    for chapter in controller.player.info.chapters.dropFirst() {
      let fraction = chapter.time.second / duration
      guard fraction > 0, fraction < 1 else { continue }
      let x = bar.minX + thumb.width / 2 + CGFloat(fraction) * max(0, bar.width - thumb.width)
      guard let color = PlaybackControlStyle.Timeline.chapterColor(at: x, thumb: thumb, headroom: headroom) else { continue }
      color.setFill()
      let mark = NSRect(x: x - width / 2, y: bar.minY, width: width, height: bar.height)
      backingAlignedRect(mark, options: .alignAllEdgesNearest).fill()
    }
  }
}

extension NSSlider {
  func replaceCellPreservingConfiguration(with replacement: NSSliderCell) {
    let currentValue = doubleValue
    let currentMinValue = minValue
    let currentMaxValue = maxValue
    let currentAltIncrementValue = altIncrementValue
    let currentSliderType = sliderType
    let currentNumberOfTickMarks = numberOfTickMarks
    let currentTickMarkPosition = tickMarkPosition
    let currentAllowsTickMarkValuesOnly = allowsTickMarkValuesOnly
    let currentIsContinuous = isContinuous
    let currentIsEnabled = isEnabled
    let currentTarget = target
    let currentAction = action
    let currentTag = tag
    let currentNeutralValue = neutralValue

    cell = replacement
    minValue = currentMinValue
    maxValue = currentMaxValue
    doubleValue = currentValue
    altIncrementValue = currentAltIncrementValue
    sliderType = currentSliderType
    numberOfTickMarks = currentNumberOfTickMarks
    tickMarkPosition = currentTickMarkPosition
    allowsTickMarkValuesOnly = currentAllowsTickMarkValuesOnly
    isContinuous = currentIsContinuous
    isEnabled = currentIsEnabled
    target = currentTarget
    action = currentAction
    tag = currentTag
    neutralValue = currentNeutralValue
  }
}

/// Native seek slider with chapter marks and independent A–B loop handles.
final class PlaySlider: NSSlider {
  private enum Placement { case floating, docked }
  private enum Tracking { case idle, pressed }
  private var placement = Placement.floating
  private var tracking = Tracking.idle
  private weak var scrubbingPlayer: PlayerCore?
  var isTrackingPlaybackThumb: Bool { tracking != .idle }

  private var chapterMarks: SliderChapterMarks!
  var abLoopA: PlaySliderLoopKnob { abLoopAKnob }
  var abLoopB: PlaySliderLoopKnob { abLoopBKnob }

  var sliderCell: PlaySliderCell { cell as! PlaySliderCell }
  var loopKnobSize: NSSize {
    placement == .floating ? sliderCell.knobRect(flipped: isFlipped).size : PlaybackControlStyle.Timeline.compactLoopSize
  }
  var loopKnobRadius: CGFloat {
    placement == .floating ? loopKnobSize.height / 2 : PlaybackControlStyle.Timeline.compactLoopRadius
  }

  var drawChapters = Preference.bool(for: .showChapterPos) {
    didSet { chapterMarks?.needsDisplay = true }
  }

  var playedColor: NSColor {
    let base: NSColor
    switch placement {
    case .floating: base = .white
    case .docked: base = .mainSliderBarLeft
    }
    return PlaybackControlStyle.Timeline.playedColor(base: base, headroom: extendedDynamicRangeHeadroom)
  }

  /// Range of values the slider is configured to return.
  var range: ClosedRange<Double> { minValue...maxValue }

  /// Span of the range of values the slider is configured to return.
  var span: Double { maxValue - minValue }

  var extendedDynamicRangeHeadroom: CGFloat = 1 {
    didSet { if oldValue != extendedDynamicRangeHeadroom { updatePalette() } }
  }

  // MARK:- Private Properties

  private var abLoopAKnob: PlaySliderLoopKnob!

  private var abLoopBKnob: PlaySliderLoopKnob!

  // MARK: - Initialization

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    commonInit()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    commonInit()
  }

  private func commonInit() {
    // Preserve decoded range, actions and accessibility behavior when installing our track cell.
    replaceCellPreservingConfiguration(with: PlaySliderCell())
    controlSize = .small
    abLoopAKnob = PlaySliderLoopKnob(slider: self, toolTip: "A-B loop A")
    abLoopBKnob = PlaySliderLoopKnob(slider: self, toolTip: "A-B loop B")
    chapterMarks = SliderChapterMarks(frame: bounds)
    chapterMarks.slider = self
    chapterMarks.autoresizingMask = [.width, .height]
    addSubview(chapterMarks, positioned: .below, relativeTo: abLoopAKnob)
    updatePalette()

    addTarget(self, action: #selector(trackingBegan), for: .trackingBegan)
    addTarget(self, action: #selector(trackingEnded),
              for: [.trackingEndedInside, .trackingEndedOutside, .trackingCancelled])
  }

  func setQuickTimeStyle(_ enabled: Bool) {
    let next: Placement = enabled ? .floating : .docked
    placement = next
    sliderCell.compactTrack = !enabled
    controlSize = enabled ? .regular : .small
    abLoopA.updateGeometry()
    abLoopB.updateGeometry()
    updatePalette()
    needsLayout = true
  }

  private func updatePalette() {
    let color = playedColor
    trackFillColor = color
    needsDisplay = true
  }

  override var needsDisplay: Bool {
    get { super.needsDisplay }
    set {
      super.needsDisplay = newValue
      guard newValue else { return }
      chapterMarks?.needsDisplay = true
      abLoopAKnob?.needsDisplay = true
      abLoopBKnob?.needsDisplay = true
    }
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    // When YINA is not the application being used and the onscreen controller is hidden if the
    // mouse is moved over a YINA window the YINA will unhide the controller. If the slider is
    // not marked as needing display the controller will show without the slider. I would have
    // thought the NSView method would do this. The current Apple documentation does not say what
    // the NSView method does or even if it needs to be called by subclasses.
    needsDisplay = true
  }

  // MARK: - Mouse / Trackpad events

  /// Control events and cell tracking share one hold, including cancellation and window teardown.
  @objc func trackingBegan() {
    guard tracking == .idle, let player = (window?.windowController as? PlayerWindowController)?.player else { return }
    tracking = .pressed
    scrubbingPlayer = player
    player.mainWindow.liveText.clearAnalysis()
    player.setScrubbing(.slider, active: true)
    player.mainWindow.thumbnailPeekView.isHidden = true
  }

  @objc func trackingEnded() {
    guard tracking != .idle else { return }
    tracking = .idle
    scrubbingPlayer?.setScrubbing(.slider, active: false)
    scrubbingPlayer = nil
    chapterMarks.needsDisplay = true
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if window != nil, newWindow !== window { trackingEnded() }
    super.viewWillMove(toWindow: newWindow)
  }

  /// The user is scrolling while the cursor is within the slider.
  ///
  /// With certain kinds of input devices, such as a mouse with a scroll wheel that spins freely, it is easy to accidentally move the cursor
  /// over the slider and unintentionally change the playback position. For users that dislike this behavior YINA provides a setting to
  /// disable scrolling the slider. When this setting is enabled the user must grab and drag the slider's thumb to change the playback
  /// position or click on a position within the slider.
  /// - Parameter event: Event indicating the scroll wheel position changed.
  override func scrollWheel(with event: NSEvent) {
    // The window routes Command scroll for volume and speed.
    (window?.windowController as? PlayerWindowController)?.scrollWheel(with: event)
  }

}
