//
//  DurationDisplayView.swift
//  yina
//
//  Created by Christophe Laprun on 26/01/2017.
//  Copyright © 2017 lhc. All rights reserved.
//

import AppKit

class DurationDisplayTextField: NSTextField {
  static let framePrecision: UInt = 4
  enum DisplayMode: Int {
    case current
    case duration // displays the duration of the movie
    case remaining // displays the remaining time in the movie
    case finish

    static var preferred: Self {
      // Zero means the user has not cycled the new three-way control yet.
      if let saved = Self(rawValue: Preference.integer(for: .rightTimeDisplayMode)), saved != .current {
        return saved
      }
      return Preference.bool(for: .showRemainingTime) ? .remaining : .duration
    }

    static func advance() {
      let next: Self
      switch preferred {
      case .duration: next = .remaining
      case .remaining: next = .finish
      case .finish: next = .duration
      case .current: return
      }
      Preference.set(next.rawValue, for: .rightTimeDisplayMode)
    }
  }

  private static let clock: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .autoupdatingCurrent
    formatter.dateFormat = "h:mm a"
    return formatter
  }()

  private static func finishTime(duration: Double, position: Double, speed: Double, now: Date) -> Date? {
    guard duration.isFinite, duration > 0, duration != VideoTime.infinite.second,
          position.isFinite, speed.isFinite, speed > 0 else { return nil }
    let seconds = max(0, duration - max(0, position)) / speed
    return seconds.isFinite ? now.addingTimeInterval(seconds) : nil
  }

  static var precision : UInt = UInt(Preference.integer(for: .timeDisplayPrecision))
  var mode: DisplayMode = .duration
  private(set) var finishDate: Date?
  var frameRate: Double?

  override init(frame frameRect: NSRect) {
    super.init(frame: .zero)
    let fontSize = NSFont.systemFontSize(for: .mini)
    self.font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular)
  }
  
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
  
  func updateText(with duration: VideoTime, given current: VideoTime,
                  and remaining: VideoTime, frameRate: Double? = nil, speed: Double = 1, now: Date = Date()) {
    self.frameRate = frameRate
    finishDate = nil
    let precision = displayPrecision
    let stringValue: String
    switch mode {
    case .current:
      stringValue = current.stringRepresentationWithPrecision(precision, frameRate: frameRate)
    case .duration:
      stringValue = duration.stringRepresentationWithPrecision(precision, frameRate: frameRate)
    case .remaining:
      stringValue = "-\(remaining.stringRepresentationWithPrecision(precision, frameRate: frameRate))"
    case .finish:
      // The countdown can already be speed-adjusted. Use the media timestamps directly.
      finishDate = Self.finishTime(duration: duration.second, position: current.second, speed: speed, now: now)
      stringValue = finishDate.map { Self.clock.string(from: $0) } ?? "-:--"
    }
    self.stringValue = stringValue
  }

  override func mouseDown(with event: NSEvent) {
    super.mouseDown(with: event)

    guard mode != .current else { return }
    DisplayMode.advance()
  }

  override func scrollWheel(with event: NSEvent) {
    return
  }

  override func rightMouseDown(with event: NSEvent) {
    let precision = displayPrecision
    let menu = NSMenu(title: "Time label settings")
    menu.addItem(withTitle: NSLocalizedString("osc.precision", comment: "Precision"))
    ["1s", "100ms", "10ms", "1ms"].enumerated().forEach { (index, key) in
      menu.addItem(withTitle: NSLocalizedString("osc.\(key)", comment: ""),
                   action: #selector(self.setPrecision(_:)),
                   target: self, tag: index,
                   stateOn: precision == index)
    }
    if let frameRate, frameRate > 0 {
      menu.addItem(withTitle: NSLocalizedString("osc.1frame", comment: "1 frame"),
                   action: #selector(self.setPrecision(_:)),
                   target: self, tag: Int(Self.framePrecision),
                   stateOn: precision == Self.framePrecision)
    }
    NSMenu.popUpContextMenu(menu, with: event, for: self)
  }

  private var displayPrecision: UInt {
    if DurationDisplayTextField.precision == Self.framePrecision && (frameRate ?? 0) <= 0 {
      return 3
    }
    return DurationDisplayTextField.precision
  }

  @objc func setPrecision(_ sender: NSMenuItem) {
    Self.setDisplayPrecision(UInt(sender.tag))
  }

  static func setDisplayPrecision(_ precision: UInt) {
    Self.precision = precision
    Preference.set(Int(precision), for: .timeDisplayPrecision)
    PlayerCore.playerCores.forEach { $0.refreshSyncUITimer() }
  }
}
