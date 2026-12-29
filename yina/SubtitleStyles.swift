//
//  SubtitleStyles.swift
//  yina
//
//  Copyright © 2026 lhc. All rights reserved.
//

import AppKit
import CryptoKit

// MARK: - House typeface

/// The original Latin-only face has the same PostScript name as the Cyrillic build.
/// Keep the requested name in preferences while an offline player uses a local serif.
enum SubtitleGaramond {
  static let name = "AppleGaramond"
  static let didLoad = Notification.Name("yinaSubtitleFontChanged")
  static let fallback = "TimesNewRomanPSMT"
  private static let alphabet = CharacterSet(charactersIn: "А"..."я")
  private static let source = URL(string: "https://raw.githubusercontent.com/metalnakls/Garamond/b536c1d48d922eb40cf1fe84bf54d4481f1fcbfd0159486ee6373fa2c9dfd5dc/AppleGaramond.ttf")!
  private static let byteCount = 129_148
  private static let checksum = "c594b55d5675c7b847b70a6c62973dacfd2ea25ece619fc6e16a4fbb71a971de"
  @MainActor private static var loading: Task<Bool, Never>?
  @MainActor private static var retryAfter = Date.distantPast

  static var available: Bool {
    guard let font = NSFont(name: name, size: NSFont.systemFontSize), font.fontName == name else { return false }
    return font.coveredCharacterSet.isSuperset(of: alphabet)
  }

  /// All players share one request. Core Text's process scope keeps the file out of Font Book.
  @MainActor static func activate() async -> Bool {
    if available { return true }
    if let loading { return await loading.value }
    guard !AppEnvironment.isCleanStart, Date() >= retryAfter else { return false }
    let file = Utility.cacheURL.appendingPathComponent("Fonts/AppleGaramond.ttf")
    let task = Task.detached(priority: .utility) {
      do {
        try await prepare(file)
        CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        return available
      } catch {
        return false
      }
    }
    loading = task
    let success = await task.value
    loading = nil
    if !success {
      retryAfter = Date().addingTimeInterval(60)
      Logger.log("Cyrillic Garamond unavailable. Using the local serif for subtitles.", level: .warning)
    }
    return success
  }

  private static func valid(_ data: Data) -> Bool {
    data.count == byteCount && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == checksum
  }

  /// Check both cache hits and fresh responses before exposing a font to either font parser.
  static func prepare(_ file: URL) async throws {
    if let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
       values.isRegularFile == true, values.fileSize == byteCount,
       let data = try? Data(contentsOf: file), valid(data) { return }

    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let (bytes, response) = try await session.bytes(for: URLRequest(url: source, timeoutInterval: 15))
    guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == source,
          http.expectedContentLength <= byteCount else { throw URLError(.badServerResponse) }
    var data = Data()
    data.reserveCapacity(byteCount)
    for try await byte in bytes {
      guard data.count < byteCount else { throw URLError(.dataLengthExceedsMaximum) }
      data.append(byte)
    }
    guard valid(data) else { throw URLError(.cannotDecodeContentData) }
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file, options: .atomic)
  }
}

// MARK: - Subtitle style

/// A named subtitle look.
///
/// A preset sets the dialogue appearance on both tracks. Embedded lets mpv honor the file's
/// own styles and keeps the shipped appearance for plain text.
///
/// - Important: Raw values are persisted. Never renumber an existing case.
enum SubtitleStyleID: Int, InitializingFromKey, CaseIterable {
  case bitchy = 0
  case classicYellow
  case whiteOnBlack
  case netflix
  case beefy
  case none

  static var defaultValue: SubtitleStyleID { .bitchy }

  init?(key: Preference.Key) {
    self.init(rawValue: Preference.integer(for: key))
  }

  var description: String { id }

  /// Stable slug. Used in log messages only; the preference stores the raw value.
  var id: String {
    switch self {
    case .bitchy: "bitchy"
    case .classicYellow: "classicYellow"
    case .whiteOnBlack: "whiteOnBlack"
    case .netflix: "netflix"
    case .beefy: "beefy"
    case .none: "none"
    }
  }

  var localizedName: String {
    NSLocalizedString("settings.subStyle.items.\(rawValue)", comment: "")
  }
}

// MARK: - Subtitle style profile

/// The appearance one style writes.
///
/// A `nil` member means the profile leaves that preference alone. Every profile that ships with
/// YINA fills in all of them; the `nil` cases exist so a future style can opt out of one knob
/// without having to spell out a value.
struct SubtitleStyleProfile {
  let id: SubtitleStyleID
  let font: String?
  let size: Float?
  let bold: Bool?
  let italic: Bool?
  let textColor: String?
  let blur: Float?
  let spacing: Float?
  let outlineSize: Float?
  let outlineColor: String?
  let shadowSize: Float?
  let shadowColor: String?
  let borderStyle: Preference.SubBorderStyle?

  init(id: SubtitleStyleID, font: String? = nil, size: Float? = nil, bold: Bool? = nil,
       italic: Bool? = nil, textColor: String? = nil, blur: Float? = nil, spacing: Float? = nil,
       outlineSize: Float? = nil, outlineColor: String? = nil, shadowSize: Float? = nil,
       shadowColor: String? = nil, borderStyle: Preference.SubBorderStyle? = nil) {
    self.id = id
    self.font = font
    self.size = size
    self.bold = bold
    self.italic = italic
    self.textColor = textColor
    self.blur = blur
    self.spacing = spacing
    self.outlineSize = outlineSize
    self.outlineColor = outlineColor
    self.shadowSize = shadowSize
    self.shadowColor = shadowColor
    self.borderStyle = borderStyle
  }

  /// Write this profile into preferences.
  ///
  /// This only touches preferences: the `MPVController` option observers push each write straight
  /// into mpv, so applying a style restyles every open player window without any extra plumbing.
  func apply() {
    if let borderStyle { Preference.set(borderStyle.rawValue, for: .subBorderStyle) }
    if let font { Preference.set(font, for: .subTextFont) }
    if let size { Preference.set(size, for: .subTextSize) }
    if let bold { Preference.set(bold, for: .subBold) }
    if let italic { Preference.set(italic, for: .subItalic) }
    if let textColor { Preference.set(textColor, for: .subTextColorString) }
    if let blur { Preference.set(blur, for: .subBlur) }
    if let spacing { Preference.set(spacing, for: .subSpacing) }
    if let outlineSize { Preference.set(outlineSize, for: .subBorderSize) }
    if let outlineColor { Preference.set(outlineColor, for: .subBorderColorString) }
    if let shadowSize { Preference.set(shadowSize, for: .subShadowSize) }
    if let shadowColor { Preference.set(shadowColor, for: .subShadowColorString) }
  }
}

// MARK: - Subtitle styles

enum SubtitleStyles {
  static var fontName: String {
    let requested = Preference.string(for: .subTextFont) ?? Constants.String.mpvDefaultFont
    guard requested == SubtitleGaramond.name, !SubtitleGaramond.available else { return requested }
    return SubtitleGaramond.fallback
  }

  /// libass skips the box entirely at zero width. Honor previously saved White on Black
  /// selections without rewriting preferences when a player opens.
  static var outlineSize: Float {
    let width = Preference.float(for: .subBorderSize)
    guard width == 0, SubtitleStyleID(key: .subStyle) == .whiteOnBlack,
          Preference.enum(for: .subBorderStyle) == Preference.SubBorderStyle.opaqueBox else { return width }
    return profiles[.whiteOnBlack]?.outlineSize ?? width
  }

  /// libass matches TrueType faces by full name. The font picker stores their PostScript name.
  static func mpvFontName(_ name: String) -> String {
    guard name != Constants.String.mpvDefaultFont else { return name }
    return NSFont(name: name, size: NSFont.systemFontSize)?.displayName ?? name
  }

  /// The appearance preferences a style owns.
  ///
  /// Embedded restores the shipped values for unstyled captions.
  static let ownedKeys: [Preference.Key] = [
    .subTextFont, .subTextSize, .subBold, .subItalic, .subTextColorString, .subBlur, .subSpacing,
    .subBorderStyle, .subBorderSize, .subBorderColorString, .subShadowSize, .subShadowColorString,
  ]

  static let profiles: [SubtitleStyleID: SubtitleStyleProfile] = [
    // Serif white with no outline, a touch of blur and a small shadow. Subtle on purpose.
    .bitchy: .init(id: .bitchy, font: SubtitleGaramond.name, size: 42, bold: false, italic: false,
                   textColor: mpvColor(0xFFFFFF), blur: 0.42, spacing: 0,
                   outlineSize: 0, outlineColor: mpvColor(0xFFFFFF),
                   shadowSize: 0.2, shadowColor: mpvColor(0x000000, alpha: 0),
                   borderStyle: .outlineAndShadow),

    // The DVD/broadcast look: yellow text with a black outline and nothing else.
    .classicYellow: .init(id: .classicYellow, font: "Helvetica", size: 42, bold: false, italic: false,
                          textColor: mpvColor(0xFFFF54), blur: 0, spacing: 0,
                          outlineSize: 2.5, outlineColor: mpvColor(0x000000),
                          shadowSize: 0, shadowColor: mpvColor(0x000000, alpha: 0),
                          borderStyle: .outlineAndShadow),

    // White on a fully opaque black box. Maximum legibility, minimum taste.
    .whiteOnBlack: .init(id: .whiteOnBlack, font: "Helvetica", size: 42, bold: false, italic: false,
                         textColor: mpvColor(0xFFFFFF), blur: 0, spacing: 0,
                         outlineSize: 2.5, outlineColor: mpvColor(0x000000),
                         shadowSize: 0, shadowColor: mpvColor(0x000000),
                         borderStyle: .opaqueBox),

    // Streaming-service look: near-white text, a soft dark edge instead of a hard black one,
    // and a light shadow so subtitles sit on top of bright footage.
    .netflix: .init(id: .netflix, font: "Helvetica Neue", size: 40, bold: false, italic: false,
                    textColor: mpvColor(0xFFFFFF), blur: 0.3, spacing: 0,
                    outlineSize: 1.2, outlineColor: mpvColor(0x1A1A1A),
                    shadowSize: 0.6, shadowColor: mpvColor(0x000000, alpha: 0.55),
                    borderStyle: .outlineAndShadow),

    // Big, bold, and outlined hard enough to read over anything.
    .beefy: .init(id: .beefy, font: "Helvetica Neue", size: 58, bold: true, italic: false,
                  textColor: mpvColor(0xFFFFFF), blur: 0, spacing: 0,
                  outlineSize: 4.5, outlineColor: mpvColor(0x000000),
                  shadowSize: 1.2, shadowColor: mpvColor(0x000000, alpha: 0.85),
                  borderStyle: .outlineAndShadow),
  ]

  static func profile(for id: SubtitleStyleID) -> SubtitleStyleProfile? {
    profiles[id]
  }

  /// Write the profile once, even with multiple players open. Each player observes the
  /// individual appearance keys. Publish the selection after those values are ready.
  @discardableResult
  static func apply(_ id: SubtitleStyleID) -> SubtitleStyleProfile? {
    let profile = profiles[id]
    let level: Preference.SubOverrideLevel = profile == nil ? .no : .force
    Preference.set(level.rawValue, for: .subOverrideLevel)
    Preference.set(level.rawValue, for: .secondarySubOverrideLevel)
    if let profile {
      profile.apply()
    } else {
      for key in ownedKeys {
        Preference.set(Preference.defaultPreference[key], for: key)
      }
    }
    Preference.set(id.rawValue, for: .subStyle)
    return profile
  }

  /// Build an mpv `r/g/b/a` color string from a packed `0xRRGGBB` value.
  private static func mpvColor(_ hex: UInt32, alpha: Double = 1) -> String {
    let red = Double((hex >> 16) & 0xFF) / 255
    let green = Double((hex >> 8) & 0xFF) / 255
    let blue = Double(hex & 0xFF) / 255
    return "\(red)/\(green)/\(blue)/\(alpha)"
  }

  // MARK: - Preview

  /// A snapshot of the live subtitle appearance.
  ///
  /// The style preview draws from the preferences rather than from a profile, so it stays truthful
  /// when a style leaves a knob alone — and so it doubles as a live preview of the font, colour,
  /// outline and shadow controls next to it.
  struct Preview {
    let font: NSFont
    let textColor: NSColor
    let outlineColor: NSColor
    let outlineSize: CGFloat
    let shadowColor: NSColor
    let shadowSize: CGFloat
    let isBox: Bool

    /// mpv sizes subtitles relative to the video height; scale that down to something that fits
    /// in a sidebar row without pretending to be pixel-accurate.
    static let pointSizeScale = 0.62

    static func current() -> Preview {
      let size = CGFloat(Preference.float(for: .subTextSize)) * pointSizeScale
      var traits: NSFontDescriptor.SymbolicTraits = []
      if Preference.bool(for: .subBold) { traits.insert(.bold) }
      if Preference.bool(for: .subItalic) { traits.insert(.italic) }

      let fontName = SubtitleStyles.fontName
      let base = NSFont(name: fontName, size: size) ?? NSFont.systemFont(ofSize: size)
      let font: NSFont
      if traits.isEmpty {
        font = base
      } else {
        font = NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(traits), size: size) ?? base
      }

      let borderStyle: Preference.SubBorderStyle = Preference.enum(for: .subBorderStyle)
      return Preview(font: font,
                     textColor: color(for: .subTextColorString, fallback: .white),
                     outlineColor: color(for: .subBorderColorString, fallback: .black),
                     outlineSize: CGFloat(SubtitleStyles.outlineSize),
                     shadowColor: color(for: .subShadowColorString, fallback: .clear),
                     shadowSize: CGFloat(Preference.float(for: .subShadowSize)),
                     isBox: borderStyle != .outlineAndShadow)
    }

    private static func color(for key: Preference.Key, fallback: NSColor) -> NSColor {
      guard let string = Preference.string(for: key), let color = NSColor(mpvColorString: string) else {
        return fallback
      }
      return color
    }
  }
}
