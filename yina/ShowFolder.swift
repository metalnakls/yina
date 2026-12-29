//
//  ShowFolder.swift
//  yina
//

import Cocoa
import CoreImage
import CryptoKit
import simd

struct ShowFolderHistoryItem {
  let url: URL
  let lastPlayedAt: Date
  let position: Double
  let duration: Double
  let thumbnailCacheName: String
}

struct ShowFolder: Equatable {
  static let inactivityInterval: TimeInterval = 60 * 24 * 60 * 60

  let folderURL: URL
  /// Folder name shown on the card.
  let primaryTitle: String
  let resumeURL: URL
  /// The episode filename.
  let secondaryTitle: String
  let lastPlayedAt: Date
  let position: Double
  let duration: Double
  let thumbnailCacheName: String

  var movieIdentity: String? = nil
  var isMovie: Bool { movieIdentity != nil }

  // Unopened movie previews have a fixed sample time and no resume point.
  var artworkTime: Double { isMovie ? 90 : position }
  var artworkCacheName: String { "welcome-artwork-960-\(thumbnailCacheName)" }
  static let artworkTolerance = 1.0 / 24

  func matchesArtwork(_ time: Double?) -> Bool {
    guard let time else { return false }
    return abs(time - artworkTime) <= Self.artworkTolerance
  }

  // A normalized path comes from the worker. Standardizing it again while
  // drawing can block the UI on a mounted share.
  var identityPath: String { movieIdentity.map { "movie:" + $0 } ?? folderURL.path }

  var progress: Double {
    guard duration.isFinite, duration > 0, position.isFinite else { return 0 }
    return min(max(position / duration, 0), 1)
  }

  /// The actual file that will resume, independent of its visual position on the card.
  var resumeItemTitle: String {
    Self.fileDisplayName(for: resumeURL)
  }

  /// The folder or show containing the resumable file.
  var containerTitle: String {
    folderURL.lastPathComponent
  }

  var resumeActionLabel: String {
    isMovie ? primaryTitle : "Resume \(resumeItemTitle)"
  }

  var resumeActionHelp: String {
    isMovie ? containerTitle : "Opens \(resumeItemTitle) from \(containerTitle) at your saved position"
  }

  private static func fileDisplayName(for url: URL) -> String {
    url.deletingPathExtension().lastPathComponent
  }

  /// A folder is only a show when its playable files consistently identify
  /// episodes. Folder size or container metadata are not classification signals.
  static func isEpisodeFileURL(_ url: URL) -> Bool {
    episodeCode(in: fileDisplayName(for: url)) != nil
  }

  private static func episodeCode(in name: String) -> Range<String.Index>? {
    let pattern = #"(?i)(?<![a-z0-9])(?:s\d{1,3}(?:[\s._-]*e\d{1,4})+|\d{1,3}x\d{1,4}|ep(?:isode)?[\s._-]*\d{1,4})(?![a-z0-9])"#
    return name.range(of: pattern, options: .regularExpression)
  }

  /// Keep the resume filename intact. Split only the text drawn on the glass.
  var episodeCaption: (number: String, title: String) {
    guard !isMovie else { return ("", "") }
    let name = secondaryTitle
    guard let code = Self.episodeCode(in: name) else { return ("", name) }
    let separators = CharacterSet(charactersIn: " ._–—-:[]()")
    let number = String(name[code]).uppercased()
    var episode = String(name[code.upperBound...]).trimmingCharacters(in: separators)
    if let tags = episode.range(of: #"(?i)(?:^|[. _\-\[])(?:\d{3,4}[pi]|4k|bluray|blu-ray|web[ ._-]?(?:dl|rip)|hdtv|hdr10?|hevc|[xh]\.?26[45]|aac|dts)(?:\b|_)"#, options: .regularExpression) {
      episode = String(episode[..<tags.lowerBound]).trimmingCharacters(in: separators)
    }
    if !episode.contains(" ") { episode = episode.replacingOccurrences(of: ".", with: " ") }
    episode = episode.replacingOccurrences(of: "_", with: " ")
    return (number, episode.caseInsensitiveCompare(primaryTitle) == .orderedSame ? "" : episode)
  }

  static func isEpisodeCollection(_ urls: [URL]) -> Bool {
    var paths = Set<String>()
    let distinctURLs = urls.filter { paths.insert($0.standardizedFileURL.path).inserted }
    return distinctURLs.count >= 2 && distinctURLs.allSatisfy(isEpisodeFileURL)
  }

  static func groupedFolderPaths(from items: [ShowFolderHistoryItem],
                                 volumeRootPaths: Set<String> = mountedVolumeRootPaths()) -> Set<String> {
    let grouped = Dictionary(grouping: items.filter(\.url.isFileURL)) {
      $0.url.deletingLastPathComponent().standardizedFileURL.path
    }
    return Set(grouped.compactMap { path, entries in
      guard !volumeRootPaths.contains(path), !isVolumeRootPath(path),
            isEpisodeCollection(entries.map(\.url)) else { return nil }
      return path
    })
  }

  static func make(from items: [ShowFolderHistoryItem], folderPaths: Set<String>? = nil,
                   now: Date = Date(),
                   inactivityInterval: TimeInterval = inactivityInterval,
                   dismissedAtByFolder: [String: Date] = [:],
                   volumeRootPaths: Set<String> = mountedVolumeRootPaths()) -> [ShowFolder] {
    let grouped = Dictionary(grouping: items.filter(\.url.isFileURL)) {
      $0.url.deletingLastPathComponent().standardizedFileURL.path
    }

    return grouped.values.compactMap { entries in
      guard let latest = entries.max(by: { $0.lastPlayedAt < $1.lastPlayedAt }) else { return nil }
      let folderURL = latest.url.deletingLastPathComponent().standardizedFileURL
      let isShowFolder = folderPaths?.contains(folderURL.path) ?? isEpisodeCollection(entries.map(\.url))
      guard isShowFolder,
            now.timeIntervalSince(latest.lastPlayedAt) <= inactivityInterval else { return nil }
      guard !volumeRootPaths.contains(folderURL.path), !isVolumeRootPath(folderURL.path) else { return nil }
      if let dismissedAt = dismissedAtByFolder[folderURL.path], latest.lastPlayedAt <= dismissedAt {
        return nil
      }
      return episodeCard(folderURL: folderURL, latest: latest)
    }.sorted { lhs, rhs in
      if lhs.lastPlayedAt != rhs.lastPlayedAt { return lhs.lastPlayedAt > rhs.lastPlayedAt }
      return lhs.primaryTitle.localizedStandardCompare(rhs.primaryTitle) == .orderedAscending
    }
  }

  static func episodeCard(folderURL: URL, latest: ShowFolderHistoryItem) -> ShowFolder {
    // The filename is authoritative, even when container metadata disagrees.
    ShowFolder(folderURL: folderURL,
               primaryTitle: folderURL.lastPathComponent,
               resumeURL: latest.url,
               secondaryTitle: fileDisplayName(for: latest.url),
               lastPlayedAt: latest.lastPlayedAt,
               position: latest.position,
               duration: latest.duration,
               thumbnailCacheName: latest.thumbnailCacheName)
  }

  /// Reuse only the classification of known folders. History is newest first.
  /// Avoid bookmark resolution and path standardization on this first pass.
  static func restoredCards(_ cached: [ShowFolder], history: [ShowFolderHistoryItem],
                            dismissals: [String: Date]) -> [ShowFolder] {
    let folders = Set(cached.map(\.identityPath))
    var seen = Set<String>()
    return history.compactMap { item in
      let folder = item.url.deletingLastPathComponent()
      guard folders.contains(folder.path), seen.insert(folder.path).inserted,
            item.lastPlayedAt > (dismissals[folder.path] ?? .distantPast) else { return nil }
      return episodeCard(folderURL: folder, latest: item)
    }
  }

  static func mountedVolumeRootPaths() -> Set<String> {
    Set(FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                               options: [.skipHiddenVolumes])?
      .map { $0.standardizedFileURL.path } ?? [])
  }

  /// A disconnected share is no longer reported by the workspace as mounted,
  /// but history URLs still identify the mount root unambiguously.
  static func isVolumeRootPath(_ path: String) -> Bool {
    URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
      .deletingLastPathComponent().path == "/Volumes"
  }
}

enum ShowFolderSnapshotStore {
  private static let key = "YINAWelcomeShelfSnapshotV1"
  private static let cardsKey = "YINAWelcomeShelfCardsV1"
  private static let lock = NSLock()
  static let limit = 20

  private struct Card: Codable {
    let isFolder: Bool
    let folderURL: String
    let primaryTitle: String
    let resumeURL: String
    let secondaryTitle: String
    let lastPlayedAt: Date
    let position: Double
    let duration: Double
    let thumbnailCacheName: String
    // Older snapshots remain useful for classification, but cannot be
    // shown on their own until reconciled with the local history archive.
    let historyDate: Date?

    init(_ show: ShowFolder, historyDate: Date?) {
      isFolder = true
      folderURL = show.folderURL.absoluteString
      primaryTitle = show.primaryTitle
      resumeURL = show.resumeURL.absoluteString
      secondaryTitle = show.secondaryTitle
      lastPlayedAt = show.lastPlayedAt
      position = show.position
      duration = show.duration
      thumbnailCacheName = show.thumbnailCacheName
      self.historyDate = historyDate
    }

    var show: ShowFolder? {
      // Older snapshots can contain a standalone recent file.
      guard isFolder, let folderURL = URL(string: folderURL),
            let resumeURL = URL(string: resumeURL) else { return nil }
      return ShowFolder(folderURL: folderURL,
                        primaryTitle: primaryTitle,
                        resumeURL: resumeURL,
                        secondaryTitle: secondaryTitle,
                        lastPlayedAt: lastPlayedAt,
                        position: position,
                        duration: duration,
                        thumbnailCacheName: thumbnailCacheName)
    }
  }

  static func load(defaults: UserDefaults = AppEnvironment.defaults) -> Set<String> {
    Set(defaults.stringArray(forKey: key) ?? [])
  }

  static func save(_ folderPaths: Set<String>, defaults: UserDefaults = AppEnvironment.defaults) {
    defaults.set(folderPaths.sorted(), forKey: key)
  }

  private static func read(_ defaults: UserDefaults) -> [Card] {
    guard let data = defaults.data(forKey: cardsKey),
          let cards = try? PropertyListDecoder().decode([Card].self, from: data) else { return [] }
    return cards
  }

  static func loadCards(now: Date = Date(), matching historyDate: Date? = nil,
                        defaults: UserDefaults = AppEnvironment.defaults) -> [ShowFolder] {
    read(defaults).compactMap { card in
      historyDate == nil || historyDate == card.historyDate ? card.show : nil
    }.filter {
      now.timeIntervalSince($0.lastPlayedAt) <= ShowFolder.inactivityInterval
    }
  }

  static func save(_ shows: [ShowFolder], historyDate: Date? = nil, defaults: UserDefaults = AppEnvironment.defaults) {
    lock.withLock { write(shows, historyDate: historyDate, defaults: defaults) }
  }

  private static func write(_ shows: [ShowFolder], historyDate: Date?, defaults: UserDefaults) {
    let shows = shows.filter { !$0.isMovie }
    let cards = shows.map { Card($0, historyDate: historyDate) }
    if let data = try? PropertyListEncoder().encode(cards) {
      defaults.set(data, forKey: cardsKey)
    }
    save(Set(shows.map(\.identityPath)), defaults: defaults)
  }

  static func historyDate(at url: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
  }

  // History writes and final playback checkpoints can arrive in either order.
  // Preserve a newer position only for the same episode. Never add a folder
  // that discovery hasn't classified or resurrect a removed history entry.
  static func reconcile(_ recent: [ShowFolderHistoryItem], historyDate: Date?,
                        dismissals: [String: Date], defaults: UserDefaults = AppEnvironment.defaults) {
    lock.withLock {
      let known = loadCards(defaults: defaults)
      let items = recent.map { item -> ShowFolderHistoryItem in
        guard let saved = known.first(where: { $0.resumeURL == item.url && $0.thumbnailCacheName == item.thumbnailCacheName })
        else { return item }
        return ShowFolderHistoryItem(url: item.url, lastPlayedAt: item.lastPlayedAt, position: saved.position,
                                     duration: item.duration, thumbnailCacheName: item.thumbnailCacheName)
      }
      let shows = ShowFolder.restoredCards(known, history: items, dismissals: dismissals)
      write(shows, historyDate: historyDate, defaults: defaults)
    }
  }

  static func checkpoint(_ show: ShowFolder, defaults: UserDefaults = AppEnvironment.defaults) {
    lock.withLock {
      let cards = read(defaults)
      var shows = cards.compactMap(\.show)
      guard let index = shows.firstIndex(where: { $0.identityPath == show.identityPath }),
            shows[index].lastPlayedAt <= show.lastPlayedAt else { return }
      let previous = shows[index]
      let same = previous.resumeURL == show.resumeURL && previous.thumbnailCacheName == show.thumbnailCacheName
      // The play date is the history entry's timestamp, independent of the
      // final position. Keeping it avoids an unnecessary second cache lookup.
      let item = ShowFolderHistoryItem(url: show.resumeURL, lastPlayedAt: same ? previous.lastPlayedAt : show.lastPlayedAt,
                                       position: show.position, duration: same ? previous.duration : show.duration,
                                       thumbnailCacheName: show.thumbnailCacheName)
      shows[index] = ShowFolder.episodeCard(folderURL: show.folderURL, latest: item)
      // A different episode has to match the history writer before publication.
      write(shows, historyDate: same ? cards.first?.historyDate : nil, defaults: defaults)
    }
  }
}

enum ShowFolderDismissalStore {
  private static let key = "YINADismissedShowFolders"

  static func dismissedAtByFolder(defaults: UserDefaults = AppEnvironment.defaults) -> [String: Date] {
    guard let values = defaults.dictionary(forKey: key) as? [String: TimeInterval] else { return [:] }
    return values.mapValues(Date.init(timeIntervalSince1970:))
  }

  static func dismiss(_ show: ShowFolder, at date: Date = Date(), defaults: UserDefaults = AppEnvironment.defaults) {
    var values = defaults.dictionary(forKey: key) as? [String: TimeInterval] ?? [:]
    values[show.identityPath] = date.timeIntervalSince1970
    defaults.set(values, forKey: key)
  }
}

/// Front face in card points. The long side is bounded by the available
/// orbit and the other dimension follows the episode frame.
struct ShowFolderCardMetrics: Equatable {
  static let standard = Self(aspect: 16.0 / 9)
  let size: CGSize
  let radius: Float
  let inset: CGFloat

  init(aspect: CGFloat) {
    let ratio = min(2.8, max(0.42, aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9))
    let height = min(196, 240 / ratio, sqrt(240 * 135 / ratio))
    let width = (height * ratio * 2).rounded() / 2
    size = CGSize(width: width, height: (height * 2).rounded() / 2)
    radius = min(46, Float(min(size.width, size.height)) * 0.35)
    inset = min(20, max(11, width * 0.103))
  }

  init(image: CGImage) {
    self.init(aspect: CGFloat(image.width) / CGFloat(image.height))
  }

  var dimensions: SIMD4<Float> {
    SIMD4(Float(size.width), Float(size.height), radius, Float(inset))
  }

  var halfSize: SIMD2<Float> { SIMD2(Float(size.width), Float(size.height)) / 2 }

  /// Solve the lower cubic during a sweep, then reuse the final point.
  /// Use the same travel coordinate as edgeTravel in ShowCarousel.metal.
  func progressTip(for show: ShowFolder) -> SIMD4<Float> {
    guard show.duration >= 60, show.position >= 20, show.progress > 0 else { return [-1, 0, 0, 1] }
    return progressTip(at: Float(show.progress))
  }

  func progressTip(at value: Float) -> SIMD4<Float> {
    let r = radius - 1.5
    let flat = halfSize.x - radius
    let t = (value * 2 - 1) * (flat + 2 * r)
    let bottom = Float(size.height) - 1.5
    if abs(t) <= flat { return [halfSize.x + t, bottom, 0, 1] }
    let side: Float = t < 0 ? -1 : 1
    let difference = abs(t) - flat - r
    var low: Float = 0, high = r
    for _ in 0..<16 {
      let x = (low + high) * 0.5, y = x - difference
      if x * x * x + y * y * y < r * r * r { low = x } else { high = x }
    }
    let x = high, y = x - difference
    let norm = hypot(x * x, y * y)
    return [halfSize.x + side * (flat + x), bottom - r + y, side * x * x / norm, y * y / norm]
  }
}

/// Only compact values and opaque IDs, never paths or picture data. Keep
/// roughly one shelf's worth, independently of the timeline image cache.
final class ShowCardMemory<Value: Codable & Equatable> {
  private struct Entry: Codable {
    let id: String
    let value: Value
  }

  private let key: String
  private let lock = NSLock()
  private var entries: [Entry]

  init(_ key: String) {
    self.key = key
    entries = AppEnvironment.defaults.data(forKey: key).flatMap {
      try? PropertyListDecoder().decode([Entry].self, from: $0)
    } ?? []
  }

  subscript(id: String) -> Value? {
    get { lock.withLock { entries.first { $0.id == id }?.value } }
    set {
      lock.withLock {
        guard entries.first(where: { $0.id == id })?.value != newValue else { return }
        entries.removeAll { $0.id == id }
        if let newValue { entries.insert(Entry(id: id, value: newValue), at: 0) }
        if entries.count > 32 { entries.removeLast(entries.count - 32) }
        AppEnvironment.defaults.set(try? PropertyListEncoder().encode(entries), forKey: key)
      }
    }
  }

  func clear() {
    lock.withLock {
      entries.removeAll()
      AppEnvironment.defaults.removeObject(forKey: key)
    }
  }
}

extension ShowFolder {
  var framingID: String {
    movieIdentity ?? Data(SHA256.hash(data: Data(identityPath.utf8))).base64EncodedString()
  }
}

/// Record mpv picture controls per episode. Keep cached pixels unadjusted
/// so changing a control never compounds it.
struct ShowCardPicture: Codable, Equatable {
  static let saved = ShowCardMemory<Self>("YINAWelcomePictureV1")
  static let properties = ["brightness", "contrast", "saturation", "gamma", "hue", "midtones",
                           "midtones-auto", "midtones-current"]
  var brightness = 0
  var contrast = 0
  var saturation = 0
  var gamma = 0
  var hue = 0
  // Existing snapshots contain just the five signal controls.
  var midtones: Int? = 0

  /// Older episodes and unopened movies have no playback snapshot yet.
  static var configured: Self {
    let defaults = AppEnvironment.defaults
    guard defaults.bool(forKey: "enableAdvancedSettings"),
          let options = defaults.array(forKey: "userOptions") as? [[String]] else { return Self() }
    var controls: [String: Int] = [:]
    for item in options where item.count == 2 && properties.contains(item[0]) {
      let minimum = item[0] == "midtones" ? 0.0 : -100.0
      guard let number = Double(item[1]), (minimum...100).contains(number) else { continue }
      controls[item[0]] = Int(number.rounded())
    }
    return Self(brightness: controls["brightness"] ?? 0, contrast: controls["contrast"] ?? 0,
                saturation: controls["saturation"] ?? 0, gamma: controls["gamma"] ?? 0, hue: controls["hue"] ?? 0,
                midtones: controls["midtones"] ?? 0)
  }

  // Match gpu-next's signal-space correction before ColorSync decodes
  // PQ/HLG. This context is created only for a non-neutral picture.
  private static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

  func applying(to source: CGImage) -> CGImage {
    // Midtones operate on linear light later in the texture upload.
    guard brightness != 0 || contrast != 0 || saturation != 0 || gamma != 0 || hue != 0,
          let space = source.colorSpace, space.model == .rgb else { return source }
    let hdr = space.isHDR() || source.contentHeadroom > 1 || source.bitmapInfo.contains(.floatComponents)
    let rgb = CIImage(cgImage: source, options: [.colorSpace: NSNull()])
    // Rotate normalized Cb/Cr as in mpv's equalizer. Reconstruct the
    // original primaries before applying contrast, black lift and gamma.
    let kr: Float = hdr ? 0.2627 : 0.2126, kb: Float = hdr ? 0.0593 : 0.0722
    let kg = 1 - kr - kb
    let luma = SIMD3(kr, kg, kb)
    let cb = (SIMD3<Float>(0, 0, 1) - luma) / (2 * (1 - kb))
    let cr = (SIMD3<Float>(1, 0, 0) - luma) / (2 * (1 - kr))
    let angle = Float(hue) * .pi / 100
    let c = cos(angle) * (1 + Float(saturation) / 100)
    let s = sin(angle) * (1 + Float(saturation) / 100)
    let r = luma + (cr * c - cb * s) * (2 * (1 - kr))
    let b = luma + (cb * c + cr * s) * (2 * (1 - kb))
    let g = (luma - r * kr - b * kb) / kg
    func row(_ value: SIMD3<Float>) -> CIVector {
      let v = value * (1 + Float(contrast) / 100)
      return CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z), w: 0)
    }
    let lift = CGFloat(brightness) / 100
    var adjusted = rgb.applyingFilter("CIColorMatrix", parameters: [
      "inputRVector": row(r), "inputGVector": row(g), "inputBVector": row(b),
      "inputBiasVector": CIVector(x: lift, y: lift, z: lift, w: 0)
    ])
    if gamma != 0 {
      adjusted = adjusted.applyingFilter("CIGammaAdjust", parameters: ["inputPower": pow(8, -Double(gamma) / 100)])
    }
    guard let result = Self.context.createCGImage(adjusted, from: rgb.extent,
                                                  format: hdr ? .RGBAh : .RGBA8, colorSpace: space) else { return source }
    if source.contentHeadroom > 1 {
      return CGImageCreateCopyWithContentHeadroom(source.contentHeadroom, result) ?? result
    }
    return result
  }
}

/// Insets are always measured on the original frame. A cropped image is
/// never written back to the thumbnail cache or used to infer a second crop.
struct ShowCardFraming: Codable, Equatable {
  static let saved = ShowCardMemory<Self>("YINAWelcomeFramingV1")
  let width: Int
  let height: Int
  var x = 0
  var y = 0

  var aspect: CGFloat { CGFloat(width - 2 * x) / CGFloat(height - 2 * y) }

  /// Measure a bounded luminance plane once on the artwork worker. Look for
  /// two matching black strips with a sustained, broad step into the picture.
  /// A black sky, end credits or a single bright subtitle aren't enough.
  static func measure(_ source: CGImage, known: Self?) -> (framing: Self, dark: Bool) {
    var frame = Self(width: source.width, height: source.height)
    let w = min(960, source.width), h = min(1024, source.height)
    guard min(w, h) >= 48,
          let plane = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
          let bytes = plane.data?.assumingMemoryBound(to: UInt8.self) else { return (frame, false) }
    defer { withExtendedLifetime(plane) {} }
    plane.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
    let pitch = plane.bytesPerRow
    var samples = 0, lit = 0, visible = 0
    for row in stride(from: 1, to: h, by: max(1, h / 54)) {
      for col in stride(from: 1, to: w, by: max(1, w / 96)) {
        let luma = bytes[row * pitch + col]
        samples += 1
        if luma > 26 { lit += 1 }
        if luma > 12 { visible += 1 }
      }
    }
    let dark = lit * 100 < samples && visible * 20 < samples

    func inset(length: Int, across: Int, step: Int, strideAcross: Int, previous: Int) -> Int {
      let n = min(80, across - 2)
      func line(_ i: Int) -> (black: Bool, picture: Bool) {
        let start = bytes.advanced(by: i * step)
        var sum = 0, bright = 0, detail = 0
        for j in 0..<n {
          let value = Int(start[((2 * j + 1) * across / (2 * n)) * strideAcross])
          sum += value
          if value > 18 { detail += 1 }
          if value > 28 { bright += 1 }
        }
        return (sum <= 10 * n && detail <= n / 32, bright * 5 >= n * 2 && sum >= 24 * n)
      }

      func edge(reversed: Bool) -> Int {
        func probe(_ i: Int) -> (black: Bool, picture: Bool) {
          line(reversed ? length - 1 - i : i)
        }
        let limit = length / 3
        var i = 0
        while i < limit && probe(i).black { i += 1 }
        // Only reuse a learned matte if the old area is still black. One
        // row of tolerance accommodates scaling and compression at the seam.
        if dark { return previous > 0 && i >= previous - 1 ? previous : 0 }
        guard i >= max(3, length / 50), i < limit else { return 0 }
        var strong = 0
        for row in i..<(i + 5) where probe(row).picture { strong += 1 }
        return strong >= 4 ? i : 0
      }

      if dark && previous == 0 { return 0 }
      let a = edge(reversed: false)
      guard a > 0 else { return 0 }
      let b = edge(reversed: true)
      guard b > 0, abs(a - b) <= max(1, length / 250) else { return 0 }
      return min(a, b)
    }

    var oldX = 0, oldY = 0
    if let old = known, old.width > 0, old.height > 0,
       abs((Double(old.width) / Double(old.height)) / Double(frame.aspect) - 1) < 0.005 {
      oldX = Int((Double(w) * Double(old.x) / Double(old.width)).rounded())
      oldY = Int((Double(h) * Double(old.y) / Double(old.height)).rounded())
    }
    let x = inset(length: w, across: h, step: 1, strideAcross: pitch, previous: oldX)
    let y = inset(length: h, across: w, step: pitch, strideAcross: 1, previous: oldY)
    frame.x = (x * source.width + w / 2) / w
    frame.y = (y * source.height + h / 2) / h
    if !(0.42...2.8).contains(frame.aspect) {
      frame.x = 0
      frame.y = 0
    }
    return (frame, dark)
  }
}

struct ShowFolderCardArtwork {
  let image: CGImage
  let framing: ShowCardFraming
  let isDark: Bool

  static func make(from image: NSImage, known: ShowCardFraming? = nil) -> ShowFolderCardArtwork? {
    var proposedRect = NSRect(origin: .zero, size: image.size)
    guard let source = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else { return nil }
    let (frame, dark) = ShowCardFraming.measure(source, known: known)
    var picture = source
    if frame.x > 0 || frame.y > 0 {
      let rect = CGRect(x: frame.x, y: frame.y, width: frame.width - 2 * frame.x, height: frame.height - 2 * frame.y)
      guard let cropped = source.cropping(to: rect) else { return nil }
      picture = cropped
    }
    return ShowFolderCardArtwork(image: picture, framing: frame, isDark: dark)
  }

  // Timeline previews must cover the card at Retina resolution. Dedicated
  // 960-pixel artwork is already the best frame our decoder requests, even
  // when an unusually wide aspect ratio leaves it shorter than the card.
  var isSuitableCachedArtwork: Bool {
    let size = ShowFolderCardMetrics(image: image).size
    return framing.width >= 960 || (image.width >= Int(size.width * 2) && image.height >= Int(size.height * 2))
  }
}
