// Built by subtitle-style-smoke.py with the production preference and mpv bindings.
import AppKit
import CryptoKit

enum AppEnvironment {
  static let isCleanStart = !CommandLine.arguments.contains("--download")
  static let domain = "subtitle-style-\(UUID())"
  static let defaults = UserDefaults(suiteName: domain)!
}
enum Utility { static let cacheURL = URL(fileURLWithPath: CommandLine.arguments[1]) }
enum Constants { enum String { static let mpvDefaultFont = "sans-serif" } }
enum Logger {
  enum Level { case warning }
  static func log(_ text: String, level: Level) { print(text) }
}
// PREFERENCES
extension Preference {
  static var defaultPreference: [Key: Any] = [:]
}
typealias PK = Preference.Key
extension Notification.Name {
  static let yinaFileLoaded = Self("file"), yinaTracklistChanged = Self("tracks")
  static let yinaSIDChanged = Self("sid"), yinaSubVisibilityChanged = Self("visibility")
}

@main final class StyleProbe {
  enum UserOptionType { case bool, float, color, other }
  enum OptionObserverInfo { typealias Transformer = (PK) -> String? }
  enum Track { case sub, secondSub }
  enum Value { case string(String) }
  var player: StyleProbe { self }
  var info: StyleProbe { self }
  var isSubVisible = true, isSecondSubVisible = false, isImageSub = false
  var quitEnqueuePending = false, destructionRequested = false
  func currentTrack(_ type: Track) -> StyleProbe? { self }
  func userOptionsContains(_ name: String) -> Bool { false }
  func observe(_ name: Notification.Name, block: (Notification) -> Void) {}
  var activations = 0
  func postNotification(_ name: Notification.Name) {
    precondition(name == SubtitleGaramond.didLoad)
    activations += 1
  }
  func setAsync(_ name: String, _ value: Value) {
    if case .string(let text) = value { set(name, text) }
  }
  // FONT_LIFECYCLE

  private static let sampleOverlayID = "1"
  // SAMPLE

  let mpv = mpv_create()!
  var render: OpaquePointer?
  var options: [String: String] = [:]

  func setUserOption(_ key: PK, type: UserOptionType, forName name: String, verboseIfDefault: Bool,
                     transformer: OptionObserverInfo.Transformer? = nil) {
    switch type {
    case .bool: options[name] = Preference.bool(for: key) ? "yes" : "no"
    case .float: options[name] = String(Preference.float(for: key))
    case .color: options[name] = Preference.string(for: key)
    case .other: options[name] = transformer!(key)
    }
  }

  func readStyle() {
    // OPTIONS
  }

  func set(_ name: String, _ value: String) {
    precondition(mpv_set_property_string(mpv, name, value) >= 0, name)
  }

  func command(_ items: [String]) {
    let strings = items.map { strdup($0) }
    defer { strings.forEach { free($0) } }
    var args = strings.map { UnsafePointer<CChar>($0) } + [nil]
    precondition(mpv_command(mpv, &args) >= 0, items[0])
  }

  func start() {
    for (key, value) in options.merging(["config": "no", "load-scripts": "no", "vo": "libmpv",
      "ao": "null", "hwdec": "no", "pause": "yes", "sub-auto": "no", "sub-pos": "85"],
      uniquingKeysWith: { $1 }) {
      precondition(mpv_set_option_string(mpv, key, value) >= 0, key)
    }
    precondition(mpv_initialize(mpv) >= 0)
    "sw".withCString { api in
      var params = [mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: api)),
                    mpv_render_param()]
      precondition(mpv_render_context_create(&render, mpv, &params) >= 0)
    }
    command(["loadfile", Utility.cacheURL.appendingPathComponent("frame.y4m").path])
    let deadline = Date().addingTimeInterval(5)
    while mpv_wait_event(mpv, 0.1).pointee.event_id != MPV_EVENT_FILE_LOADED {
      precondition(Date() < deadline, "Fixture load timed out")
    }
    command(["sub-add", Utility.cacheURL.appendingPathComponent("caption.srt").path, "select"])
  }

  deinit {
    if let render { mpv_render_context_free(render) }
    mpv_terminate_destroy(mpv)
  }

  /// Wait for the paused frame to reflect a live style edit, then capture just its subtitle band.
  func band() -> Data {
    let pixels = UnsafeMutableRawPointer.allocate(byteCount: 1280 * 720 * 4, alignment: 64)
    defer { pixels.deallocate() }
    var size: (Int32, Int32) = (1280, 720), stride = 1280 * 4
    var previous = Data()
    for _ in 0..<60 {
      _ = mpv_render_context_update(render)
      withUnsafeMutablePointer(to: &size) { size in
        withUnsafeMutablePointer(to: &stride) { stride in
          "rgb0".withCString { format in
            var params = [mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: size),
                          mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: UnsafeMutableRawPointer(mutating: format)),
                          mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: stride),
                          mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: pixels), mpv_render_param()]
            precondition(mpv_render_context_render(render, &params) >= 0)
          }
        }
      }
      let next = Data(bytes: pixels.advanced(by: 520 * stride), count: 96 * stride)
      if next == previous && Swift.stride(from: 0, to: next.count, by: 4).contains(where: { next[$0] > 235 }) {
        return next
      }
      previous = next
      Thread.sleep(forTimeInterval: 0.02)
    }
    fatalError("No stable subtitle pixels")
  }

  @MainActor static func main() async throws {
    let defaults = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])),
                                                              format: nil) as! [String: Any]
    Preference.defaultPreference = Dictionary(uniqueKeysWithValues: defaults.map { (PK($0.key), $0.value) })
    AppEnvironment.defaults.register(defaults: defaults)
    defer { AppEnvironment.defaults.removePersistentDomain(forName: AppEnvironment.domain) }
#if COMPARE_SUBTITLES
    if let index = CommandLine.arguments.firstIndex(of: "--compare") {
      let output = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
      try await compareSubtitles(in: output)
      return
    }
#endif
    let probe = StyleProbe()
    probe.isImageSub = true
    probe.readStyle()
    precondition(!probe.requestingSubtitleFont)
    probe.isImageSub = false
    probe.start()
    var original = probe.band()
    if !AppEnvironment.isCleanStart {
      let file = Utility.cacheURL.appendingPathComponent("Fonts/AppleGaramond.ttf")
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(repeating: 0, count: 129_148).write(to: file)
      if probe.needsSubtitleFont {
        precondition(probe.options["sub-font"] == "Times New Roman")
        probe.prepareSubtitleFont()
        let switched = StyleProbe()
        switched.needsSubtitleFont = true
        switched.prepareSubtitleFont(forSample: true)
        switched.needsSubtitleFont = false
        while probe.requestingSubtitleFont || switched.requestingSubtitleFont {
          try await Task.sleep(for: .milliseconds(10))
        }
        precondition(probe.activations == 1 && switched.activations == 0, "Unexpected font notification")
        let loaded = probe.band()
        precondition(loaded != original, "Paused playback did not pick up Garamond")
        original = loaded
        print("Swapped the live fallback without changing a second player's new style")
      } else {
        try await SubtitleGaramond.prepare(file)
      }
      let attributes = try file.resourceValues(forKeys: [.fileResourceIdentifierKey])
      try await SubtitleGaramond.prepare(file)
      let cached = try file.resourceValues(forKeys: [.fileResourceIdentifierKey])
      precondition(attributes.fileResourceIdentifier!.isEqual(cached.fileResourceIdentifier))
      precondition(SubtitleGaramond.available)
      probe.readStyle()
      precondition(probe.options["sub-font"] == "Apple Garamond")
      print("Verified download, corrupt cache recovery and reuse")
    }
    let first = probe.options
    precondition(SubtitleStyleID(key: .subStyle) == .bitchy)
    var gallery = Data(), distinct = Set<Data>()
    for id in SubtitleStyleID.allCases {
      SubtitleStyles.apply(id)
      probe.readStyle()
      if id == .whiteOnBlack {
        let selected = probe.options
        Preference.set(Float(0), for: .subBorderSize)
        probe.readStyle()
        precondition(selected == probe.options, "A saved zero-width box should render like a fresh selection")
      }
      let mode = id == .none ? "no" : "force"
      precondition(probe.options["sub-ass-override"] == mode && probe.options["secondary-sub-ass-override"] == mode)
      for (key, value) in probe.options { probe.set(key, value) }
      let band = probe.band()
      if id == .whiteOnBlack {
        let black = stride(from: 0, to: band.count, by: 4).filter { band[$0] < 10 }.count
        precondition(black > 12_000, "Missing solid black box behind White on Black")
      }
      if id == .bitchy { precondition(first == probe.options && original == band, "Default differs from reselected style") }
      if id != .none {
        precondition(distinct.insert(band).inserted, "Duplicate preset \(id.id)")
        gallery.append(band)
      }
      print(id.id, probe.options["sub-font"]!, mode)
    }
    SubtitleStyles.apply(.bitchy)
    probe.readStyle()
    for (key, value) in probe.options { probe.set(key, value) }
    precondition(original == probe.band(), "Cycling changed the default")
    var cue = SubtitleCueLayout()
    cue.text = SubtitleCueLayout.sample
    cue.font = SubtitleStyles.fontName
    cue.position = 0.85
    let sample = sampleCommand(for: cue, viewport: CGSize(width: 1280, height: 720))
    precondition(sample[3].contains("\\fn\(first["sub-font"]!)\\fs"))
    probe.set("sub-visibility", "no")
    probe.command(sample)
    precondition(probe.band() != original)
    if let index = CommandLine.arguments.firstIndex(of: "--preview") {
      let provider = CGDataProvider(data: gallery as CFData)!
      let image = CGImage(width: 1280, height: 96 * distinct.count, bitsPerComponent: 8, bitsPerPixel: 32,
                          bytesPerRow: 1280 * 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
      try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
    }
    print("PASS: \(distinct.count) live presets, Embedded, matching first run and Quick Settings font")
  }
}
