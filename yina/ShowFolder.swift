//
//  ShowFolder.swift
//  yina
//

import Cocoa
import CoreImage

struct ShowFolderHistoryItem {
  let url: URL
  let lastPlayedAt: Date
  let position: Double
  let duration: Double
  let thumbnailCacheName: String
}

struct ShowFolder: Equatable {
  enum Kind: Equatable {
    case folder
    case file
  }

  static let inactivityInterval: TimeInterval = 60 * 24 * 60 * 60

  let kind: Kind
  let folderURL: URL
  /// The visually dominant card title: show name for folders, filename for standalone items.
  let primaryTitle: String
  let resumeURL: URL
  /// Supporting context: episode filename for shows, containing folder for standalone items.
  let secondaryTitle: String
  let lastPlayedAt: Date
  let position: Double
  let duration: Double
  let thumbnailCacheName: String

  var identityPath: String {
    switch kind {
    // Models arrive from the background scan or its persisted snapshot.
    // Re-standardizing here can stat an SMB path while AppKit draws a card.
    case .folder: folderURL.path
    case .file: resumeURL.path
    }
  }

  var progress: Double {
    guard duration.isFinite, duration > 0 else { return 0 }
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
    "Resume \(resumeItemTitle)"
  }

  var resumeActionHelp: String {
    "Opens \(resumeItemTitle) from \(containerTitle) at your saved position"
  }

  private static func fileDisplayName(for url: URL) -> String {
    url.deletingPathExtension().lastPathComponent
  }

  /// A folder is only a show when its playable files consistently identify
  /// episodes. Folder size or container metadata are not classification signals.
  static func isEpisodeFileURL(_ url: URL) -> Bool {
    let name = fileDisplayName(for: url)
    let pattern = #"(?i)(?:^|[^a-z0-9])(?:s\d{1,3}(?:[\s._-]*e\d{1,4})+|\d{1,3}x\d{1,4}|ep(?:isode)?[\s._-]*\d{1,4})(?:[^a-z0-9]|$)"#
    return name.range(of: pattern, options: .regularExpression) != nil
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

  private static func episodeCard(folderURL: URL, latest: ShowFolderHistoryItem) -> ShowFolder {
    return ShowFolder(kind: .folder,
                        folderURL: folderURL,
                        primaryTitle: folderURL.lastPathComponent,
                        resumeURL: latest.url,
                        // Filename is authoritative for the episode line. Do not
                        // replace it with noisy container media-title metadata.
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
    let folders = Set(cached.filter { $0.kind == .folder }.map(\.identityPath))
    var seen = Set<String>()
    return history.enumerated().compactMap { index, item in
      let folder = item.url.deletingLastPathComponent()
      let isFolder = folders.contains(folder.path)
      let identity = isFolder ? folder.path : item.url.path
      guard seen.insert(identity).inserted,
            item.lastPlayedAt > (dismissals[identity] ?? .distantPast) else { return nil }
      if isFolder { return episodeCard(folderURL: folder, latest: item) }
      guard index == 0, cached.contains(where: { $0.kind == .file && $0.resumeURL == item.url }) else { return nil }
      return fileCard(url: item.url, latest: item)
    }
  }

  static func makeLatestFile(from items: [ShowFolderHistoryItem], excludingFolderPaths: Set<String>,
                             now: Date = Date(), inactivityInterval: TimeInterval = inactivityInterval,
                             dismissedAtByFolder: [String: Date] = [:]) -> ShowFolder? {
    guard let latest = items.filter(\.url.isFileURL).max(by: { $0.lastPlayedAt < $1.lastPlayedAt }) else {
      return nil
    }
    let url = latest.url.standardizedFileURL
    guard now.timeIntervalSince(latest.lastPlayedAt) <= inactivityInterval,
          !excludingFolderPaths.contains(url.deletingLastPathComponent().path) else { return nil }
    if let dismissedAt = dismissedAtByFolder[url.path], latest.lastPlayedAt <= dismissedAt {
      return nil
    }
    return fileCard(url: url, latest: latest)
  }

  private static func fileCard(url: URL, latest: ShowFolderHistoryItem) -> ShowFolder {
    return ShowFolder(kind: .file,
                      folderURL: url.deletingLastPathComponent(),
                      primaryTitle: fileDisplayName(for: latest.url),
                      resumeURL: url,
                      secondaryTitle: url.deletingLastPathComponent().lastPathComponent,
                      lastPlayedAt: latest.lastPlayedAt,
                      position: latest.position,
                      duration: latest.duration,
                      thumbnailCacheName: latest.thumbnailCacheName)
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

    init(_ show: ShowFolder) {
      isFolder = show.kind == .folder
      folderURL = show.folderURL.absoluteString
      primaryTitle = show.primaryTitle
      resumeURL = show.resumeURL.absoluteString
      secondaryTitle = show.secondaryTitle
      lastPlayedAt = show.lastPlayedAt
      position = show.position
      duration = show.duration
      thumbnailCacheName = show.thumbnailCacheName
    }

    var show: ShowFolder? {
      guard let folderURL = URL(string: folderURL),
            let resumeURL = URL(string: resumeURL) else { return nil }
      return ShowFolder(kind: isFolder ? .folder : .file,
                        folderURL: folderURL,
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

  static func loadCards(now: Date = Date(), defaults: UserDefaults = AppEnvironment.defaults) -> [ShowFolder] {
    guard let data = defaults.data(forKey: cardsKey),
          let cards = try? PropertyListDecoder().decode([Card].self, from: data) else { return [] }
    return cards.compactMap(\.show).filter {
      now.timeIntervalSince($0.lastPlayedAt) <= ShowFolder.inactivityInterval
    }
  }

  static func save(_ shows: [ShowFolder], defaults: UserDefaults = AppEnvironment.defaults) {
    let cards = shows.map(Card.init)
    if let data = try? PropertyListEncoder().encode(cards) {
      defaults.set(data, forKey: cardsKey)
    }
    save(Set(shows.compactMap {
      $0.kind == .folder ? $0.folderURL.path : nil
    }), defaults: defaults)
  }
}

enum WelcomeRecentSnapshotStore {
  private static let key = "YINAWelcomeRecentDocumentsV1"

  private struct Snapshot: Codable {
    let savedAt: Date
    let urls: [String]
  }

  static func load(now: Date = Date(), defaults: UserDefaults = AppEnvironment.defaults) -> [URL] {
    guard let data = defaults.data(forKey: key),
          let snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: data),
          now.timeIntervalSince(snapshot.savedAt) <= ShowFolder.inactivityInterval else { return [] }
    return snapshot.urls.compactMap(URL.init(string:))
  }

  static func save(_ urls: [URL], defaults: UserDefaults = AppEnvironment.defaults) {
    let snapshot = Snapshot(savedAt: Date(), urls: urls.map(\.absoluteString))
    if let data = try? PropertyListEncoder().encode(snapshot) {
      defaults.set(data, forKey: key)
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

private enum ShowFolderCardMetrics {
  static let size = NSSize(width: 240, height: 128)
  // A taller card needs a larger radius to carry the same visual curvature as the 24-point floating OSC.
  static let cornerRadius: CGFloat = 32
  static let contentInset: CGFloat = 20
  static let playButtonSize: CGFloat = 48
  static let progressLineWidth: CGFloat = 2
}

struct ShowFolderCardArtwork {
  let image: CGImage

  static func make(from image: NSImage) -> ShowFolderCardArtwork? {
    var proposedRect = NSRect(origin: .zero, size: image.size)
    guard let source = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else { return nil }
    return ShowFolderCardArtwork(image: source)
  }

  // Timeline previews must cover the card at Retina resolution. Dedicated
  // 960-pixel artwork is already the best frame our decoder requests, even
  // when an unusually wide aspect ratio leaves it shorter than the card.
  var isSuitableCachedArtwork: Bool {
    image.width >= 960 || (image.width >= Int(ShowFolderCardMetrics.size.width * 2) &&
      image.height >= Int(ShowFolderCardMetrics.size.height * 2))
  }
}

private final class ShowFolderCardKeyboardSelectionRingView: NSView {
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    let path = CGPath(roundedRect: bounds.insetBy(dx: 3, dy: 3),
                      cornerWidth: ShowFolderCardMetrics.cornerRadius + 1,
                      cornerHeight: ShowFolderCardMetrics.cornerRadius + 1,
                      transform: nil)
    context.setStrokeColor(NSColor.keyboardFocusIndicatorColor.cgColor)
    context.setLineWidth(2.5)
    context.addPath(path)
    context.strokePath()
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class ShowFolderCardView: NSView {
  static let size = ShowFolderCardMetrics.size

  private let glassView = NSGlassEffectView()
  private let keyboardSelectionRing = ShowFolderCardKeyboardSelectionRingView()
  private let cardContentView = NSView()
  private let artworkView = ShowFolderArtworkView()
  private let artworkLegibilityEffect = NSVisualEffectView()
  private let titleLabel = NSTextField(labelWithString: "")
  private let episodeLabel = NSTextField(labelWithString: "")
  private let playButton = NSButton()
  private let button = NSButton()
  private let progressView = ShowFolderCardProgressView()
  private var cardTrackingArea: NSTrackingArea?
  private var playButtonVisibilityGeneration = 0
  private var isPointerInside = false
  private(set) var show: ShowFolder
  private(set) var hasThumbnail = false
  var isKeyboardSelected = false {
    didSet {
      keyboardSelectionRing.isHidden = true
      button.setAccessibilityValue(isKeyboardSelected ? 1 : 0)
    }
  }

  init(show: ShowFolder, target: AnyObject, openAction: Selector, dismissAction: Selector) {
    self.show = show
    super.init(frame: NSRect(origin: .zero, size: Self.size))
    clipsToBounds = false
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true
    layer?.masksToBounds = false
    layer?.shadowColor = NSColor.black.cgColor
    layer?.shadowOpacity = 0.20
    layer?.shadowRadius = 9
    layer?.shadowOffset = NSSize(width: 0, height: -5)

    glassView.translatesAutoresizingMaskIntoConstraints = false
    glassView.style = .clear
    glassView.cornerRadius = ShowFolderCardMetrics.cornerRadius
    glassView.effectIsInteractive = true
    glassView.contentView = cardContentView

    keyboardSelectionRing.translatesAutoresizingMaskIntoConstraints = false
    keyboardSelectionRing.isHidden = true

    artworkView.translatesAutoresizingMaskIntoConstraints = false

    artworkLegibilityEffect.translatesAutoresizingMaskIntoConstraints = false
    artworkLegibilityEffect.material = .hudWindow
    artworkLegibilityEffect.blendingMode = .withinWindow
    artworkLegibilityEffect.state = .active
    artworkLegibilityEffect.maskImage = Self.makeLegibilityMask()

    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    titleLabel.font = NSFontManager.shared.convert(.preferredFont(forTextStyle: .title2),
                                                   toHaveTrait: .boldFontMask)
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.stringValue = show.primaryTitle

    episodeLabel.translatesAutoresizingMaskIntoConstraints = false
    episodeLabel.font = .preferredFont(forTextStyle: .footnote)
    episodeLabel.textColor = .secondaryLabelColor
    episodeLabel.lineBreakMode = .byTruncatingTail
    episodeLabel.alignment = .right
    episodeLabel.stringValue = show.secondaryTitle

    playButton.translatesAutoresizingMaskIntoConstraints = false
    playButton.isHidden = true
    playButton.alphaValue = 0
    playButton.isBordered = false
    playButton.focusRingType = .none
    let playConfiguration = NSImage.SymbolConfiguration(
      pointSize: max(32, NSFont.preferredFont(forTextStyle: .largeTitle).pointSize),
      weight: .bold)
    playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Resume")?
      .withSymbolConfiguration(playConfiguration)
    playButton.contentTintColor = .labelColor
    playButton.imagePosition = .imageOnly
    playButton.wantsLayer = true
    playButton.layer?.shadowColor = NSColor.black.cgColor
    playButton.layer?.shadowOpacity = 0.82
    playButton.layer?.shadowRadius = 3
    playButton.layer?.shadowOffset = NSSize(width: 0, height: -1)
    playButton.target = target
    playButton.action = openAction
    playButton.identifier = NSUserInterfaceItemIdentifier(show.identityPath)
    playButton.setAccessibilityLabel(show.resumeActionLabel)

    button.translatesAutoresizingMaskIntoConstraints = false
    button.isBordered = false
    button.focusRingType = .none
    button.title = ""
    button.target = target
    button.action = openAction
    button.identifier = NSUserInterfaceItemIdentifier(show.identityPath)
    button.toolTip = "\(show.resumeActionLabel) — \(show.containerTitle)"
    button.setAccessibilityLabel(show.resumeActionLabel)
    button.setAccessibilityHelp(show.resumeActionHelp)

    let contextMenu = NSMenu()
    let dismissItem = NSMenuItem(title: "Dismiss",
                                 action: dismissAction,
                                 keyEquivalent: "")
    dismissItem.target = target
    dismissItem.representedObject = show.identityPath
    contextMenu.addItem(dismissItem)
    menu = contextMenu
    button.menu = contextMenu
    playButton.menu = contextMenu

    addSubview(glassView)
    addSubview(keyboardSelectionRing)
    progressView.translatesAutoresizingMaskIntoConstraints = false
    [artworkView, artworkLegibilityEffect, titleLabel, episodeLabel, button, playButton, progressView]
      .forEach(cardContentView.addSubview)
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: Self.size.width),
      heightAnchor.constraint(equalToConstant: Self.size.height),
      glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
      glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
      glassView.topAnchor.constraint(equalTo: topAnchor),
      glassView.bottomAnchor.constraint(equalTo: bottomAnchor),
      keyboardSelectionRing.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -4),
      keyboardSelectionRing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 4),
      keyboardSelectionRing.topAnchor.constraint(equalTo: topAnchor, constant: -4),
      keyboardSelectionRing.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 4),
      artworkView.leadingAnchor.constraint(equalTo: cardContentView.leadingAnchor),
      artworkView.trailingAnchor.constraint(equalTo: cardContentView.trailingAnchor),
      artworkView.topAnchor.constraint(equalTo: cardContentView.topAnchor),
      artworkView.bottomAnchor.constraint(equalTo: cardContentView.bottomAnchor),
      artworkLegibilityEffect.leadingAnchor.constraint(equalTo: cardContentView.leadingAnchor),
      artworkLegibilityEffect.trailingAnchor.constraint(equalTo: cardContentView.trailingAnchor),
      artworkLegibilityEffect.topAnchor.constraint(equalTo: cardContentView.topAnchor),
      artworkLegibilityEffect.bottomAnchor.constraint(equalTo: cardContentView.bottomAnchor),
      progressView.leadingAnchor.constraint(equalTo: cardContentView.leadingAnchor),
      progressView.trailingAnchor.constraint(equalTo: cardContentView.trailingAnchor),
      progressView.topAnchor.constraint(equalTo: cardContentView.topAnchor),
      progressView.bottomAnchor.constraint(equalTo: cardContentView.bottomAnchor),
      titleLabel.leadingAnchor.constraint(equalTo: cardContentView.leadingAnchor,
                                          constant: ShowFolderCardMetrics.contentInset),
      titleLabel.trailingAnchor.constraint(equalTo: cardContentView.trailingAnchor,
                                           constant: -ShowFolderCardMetrics.contentInset),
      titleLabel.bottomAnchor.constraint(equalTo: cardContentView.bottomAnchor,
                                         constant: -ShowFolderCardMetrics.contentInset),
      episodeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: cardContentView.leadingAnchor,
                                           constant: ShowFolderCardMetrics.contentInset),
      episodeLabel.trailingAnchor.constraint(equalTo: cardContentView.trailingAnchor,
                                             constant: -ShowFolderCardMetrics.contentInset),
      episodeLabel.topAnchor.constraint(equalTo: cardContentView.topAnchor,
                                        constant: ShowFolderCardMetrics.contentInset),
      playButton.centerXAnchor.constraint(equalTo: cardContentView.centerXAnchor),
      playButton.centerYAnchor.constraint(equalTo: cardContentView.centerYAnchor),
      playButton.widthAnchor.constraint(equalToConstant: ShowFolderCardMetrics.playButtonSize),
      playButton.heightAnchor.constraint(equalToConstant: ShowFolderCardMetrics.playButtonSize),
      button.leadingAnchor.constraint(equalTo: cardContentView.leadingAnchor),
      button.trailingAnchor.constraint(equalTo: cardContentView.trailingAnchor),
      button.topAnchor.constraint(equalTo: cardContentView.topAnchor),
      button.bottomAnchor.constraint(equalTo: cardContentView.bottomAnchor),
    ])
    updateThumbnailPresentation()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let cardTrackingArea { removeTrackingArea(cardTrackingArea) }
    let trackingArea = NSTrackingArea(rect: .zero,
                                      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self,
                                      userInfo: nil)
    addTrackingArea(trackingArea)
    cardTrackingArea = trackingArea
  }

  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    isPointerInside = true
    showPlayButton()
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    isPointerInside = false
    hidePlayButton()
  }

  private func showPlayButton() {
    playButtonVisibilityGeneration &+= 1
    playButton.isEnabled = true
    if playButton.isHidden {
      playButton.isHidden = false
      playButton.alphaValue = 0
    }
    animatePlayButton(to: 1,
                      duration: TimeInterval(min(max(Preference.float(for: .oscDissolveAppearDuration), 0.05), 0.75)))
  }

  private func hidePlayButton() {
    playButtonVisibilityGeneration &+= 1
    let generation = playButtonVisibilityGeneration
    playButton.isEnabled = false
    animatePlayButton(to: 0,
                      duration: TimeInterval(min(max(Preference.float(for: .oscDissolveDisappearDuration), 0.05), 1.0))) {
      [weak self] in
      guard let self, generation == self.playButtonVisibilityGeneration, !self.isPointerInside else { return }
      self.playButton.isHidden = true
    }
  }

  private func animatePlayButton(to alpha: CGFloat,
                                 duration: TimeInterval,
                                 completion: (() -> Void)? = nil) {
    let duration = AccessibilityPreferences.adjustedDuration(duration)
    let easing = DissolveEasing(rawValue: Preference.integer(for: .oscDissolveEasing)) ?? .easeInOut
    let timingFunction: CAMediaTimingFunction
    switch easing {
    case .linear: timingFunction = CAMediaTimingFunction(name: .linear)
    case .easeIn: timingFunction = CAMediaTimingFunction(name: .easeIn)
    case .easeOut: timingFunction = CAMediaTimingFunction(name: .easeOut)
    case .easeInOut: timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = duration
      context.timingFunction = timingFunction
      playButton.animator().alphaValue = alpha
    } completionHandler: {
      completion?()
    }
  }

  func setThumbnail(_ artwork: ShowFolderCardArtwork) {
    guard artworkView.artwork?.image !== artwork.image else { return }
    artworkView.artwork = artwork
    hasThumbnail = true
    updateThumbnailPresentation()
  }

  func update(show: ShowFolder) {
    if self.show.resumeURL != show.resumeURL {
      artworkView.artwork = nil
      hasThumbnail = false
    }
    self.show = show
    titleLabel.stringValue = show.primaryTitle
    episodeLabel.stringValue = show.secondaryTitle
    button.identifier = NSUserInterfaceItemIdentifier(show.identityPath)
    playButton.identifier = NSUserInterfaceItemIdentifier(show.identityPath)
    playButton.setAccessibilityLabel(show.resumeActionLabel)
    button.toolTip = "\(show.resumeActionLabel) — \(show.containerTitle)"
    button.setAccessibilityLabel(show.resumeActionLabel)
    button.setAccessibilityHelp(show.resumeActionHelp)
    updateThumbnailPresentation()
  }

  override func layout() {
    super.layout()
    let roundedPath = CGPath(roundedRect: bounds, cornerWidth: ShowFolderCardMetrics.cornerRadius,
                             cornerHeight: ShowFolderCardMetrics.cornerRadius, transform: nil)
    layer?.shadowPath = roundedPath

  }

  private func updateThumbnailPresentation() {
    titleLabel.textColor = hasThumbnail ? .white : .labelColor
    episodeLabel.textColor = hasThumbnail ? NSColor.white.withAlphaComponent(0.82) : .secondaryLabelColor
    playButton.contentTintColor = hasThumbnail ? .white : .labelColor
    progressView.usesLightTrack = hasThumbnail
    progressView.set(progress: show.progress, position: show.position, duration: show.duration)
    glassView.style = hasThumbnail ? .clear : .regular
    artworkLegibilityEffect.isHidden = true
  }

  private static func makeLegibilityMask() -> NSImage {
    let size = ShowFolderCardMetrics.size
    let image = NSImage(size: size, flipped: false) { rect in
      guard let context = NSGraphicsContext.current?.cgContext,
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(),
                                      colors: [NSColor(deviceWhite: 1, alpha: 1).cgColor,
                                               NSColor(deviceWhite: 0, alpha: 0).cgColor] as CFArray,
                                      locations: [0, 1]) else { return false }
      context.drawRadialGradient(gradient,
                                 startCenter: CGPoint(x: rect.minX, y: rect.minY), startRadius: 0,
                                 endCenter: CGPoint(x: rect.minX, y: rect.minY),
                                 endRadius: rect.width * 0.72,
                                 options: [.drawsAfterEndLocation])
      return true
    }
    return image
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}

enum ShowFolderProgressGeometry {
  struct Result {
    let valuePath: CGPath?
  }

  static func make(in bounds: CGRect, cornerRadius: CGFloat, progress: Double,
                   isEligible: Bool) -> Result {
    let lineWidth = ShowFolderCardMetrics.progressLineWidth
    let horizontalInset = min(cornerRadius + lineWidth / 2, bounds.width / 2)
    let lineY = bounds.minY + lineWidth / 2 + 1
    let startX = bounds.minX + horizontalInset
    let endX = max(startX, bounds.maxX - horizontalInset)
    let valueEndX = startX + (endX - startX) * CGFloat(min(max(progress, 0), 1))

    guard isEligible, valueEndX > startX else {
      return Result(valuePath: nil)
    }
    let valuePath = CGMutablePath()
    valuePath.move(to: CGPoint(x: startX, y: lineY))
    valuePath.addLine(to: CGPoint(x: valueEndX, y: lineY))
    return Result(valuePath: valuePath)
  }
}

private final class ShowFolderCardProgressView: NSView {
  private var progress = 0.0
  private var isEligible = false

  func set(progress: Double, position: Double, duration: Double) {
    self.progress = min(max(progress, 0), 1)
    isEligible = duration >= 60 && position >= 20
    needsDisplay = true
  }

  var usesLightTrack = false {
    didSet { needsDisplay = true }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .onSetNeedsDisplay
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let geometry = ShowFolderProgressGeometry.make(in: bounds,
                                                    cornerRadius: ShowFolderCardMetrics.cornerRadius,
                                                    progress: progress,
                                                    isEligible: isEligible)
    guard isEligible,
          let valuePath = geometry.valuePath,
          let context = NSGraphicsContext.current?.cgContext else { return }
    context.saveGState()
    context.setLineCap(.round)
    let lineColor = usesLightTrack ? NSColor.white : NSColor.labelColor
    context.setLineWidth(ShowFolderCardMetrics.progressLineWidth)
    context.setStrokeColor(lineColor.withAlphaComponent(0.42).cgColor)
    context.addPath(valuePath)
    context.strokePath()
    context.restoreGState()
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}

private final class ShowFolderPastelBlobView: NSView {
  // Choose once per card so ordinary redraws do not change its color.
  private let hue = CGFloat.random(in: 0...1)

  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    let color = NSColor(calibratedHue: hue, saturation: 0.34, brightness: 0.96, alpha: 1)
    let colors = [color.withAlphaComponent(0.62).cgColor,
                  color.withAlphaComponent(0.38).cgColor,
                  color.withAlphaComponent(0.10).cgColor,
                  color.withAlphaComponent(0).cgColor]
    guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: colors as CFArray,
                                     locations: [0, 0.25, 0.62, 1]) else { return }
    // An elliptical, feathered cloud leaves the glass exposed around its perimeter.
    context.saveGState()
    context.translateBy(x: bounds.width * 0.62, y: bounds.height * 0.58)
    context.scaleBy(x: 1, y: bounds.height / bounds.width * 0.82)
    context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0,
                               endCenter: .zero, endRadius: bounds.width * 0.52,
                               options: [])
    context.restoreGState()
  }
}

private final class ShowFolderArtworkView: NSView {
  private let previousImageLayer = CALayer()
  private let imageLayer = CALayer()
  private let placeholderView = ShowFolderPastelBlobView()
  private var imageRevision = 0

  var artwork: ShowFolderCardArtwork? {
    didSet { updateImage() }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerRadius = ShowFolderCardMetrics.cornerRadius
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true

    placeholderView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(placeholderView)
    NSLayoutConstraint.activate([
      placeholderView.leadingAnchor.constraint(equalTo: leadingAnchor),
      placeholderView.trailingAnchor.constraint(equalTo: trailingAnchor),
      placeholderView.topAnchor.constraint(equalTo: topAnchor),
      placeholderView.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    for previewLayer in [previousImageLayer, imageLayer] {
      previewLayer.contentsGravity = .resizeAspectFill
      previewLayer.masksToBounds = true
      layer?.addSublayer(previewLayer)
    }
    imageLayer.opacity = 0
  }

  override func layout() {
    super.layout()
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for previewLayer in [previousImageLayer, imageLayer] {
      previewLayer.frame = bounds
      previewLayer.contentsScale = scale
    }
    CATransaction.commit()
    placeholderView.needsDisplay = true
  }

  private func updateImage() {
    imageRevision &+= 1
    let revision = imageRevision
    imageLayer.removeAnimation(forKey: "previewFade")
    let reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ||
      AppEnvironment.defaults.bool(forKey: "disableAnimations")
    let previous = imageLayer.contents
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    previousImageLayer.contents = artwork != nil && !reducedMotion ? previous : nil
    imageLayer.contents = artwork?.image
    imageLayer.opacity = artwork == nil ? 0 : 1
    placeholderView.isHidden = artwork != nil
    CATransaction.commit()
    guard artwork != nil, !reducedMotion else { return }

    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0
    fade.toValue = 1
    fade.duration = previous == nil ? 0.2 : 2
    fade.timingFunction = CAMediaTimingFunction(name: previous == nil ? .easeOut : .easeInEaseOut)
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      guard let self, self.imageRevision == revision else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      self.previousImageLayer.contents = nil
      CATransaction.commit()
    }
    imageLayer.add(fade, forKey: "previewFade")
    CATransaction.commit()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}

private final class ShowFolderShelfItemView: NSView {
  static let width: CGFloat = ShowFolderCardView.size.width + 24

  let card: ShowFolderCardView
  private(set) var widthConstraint: NSLayoutConstraint!

  init(card: ShowFolderCardView) {
    self.card = card
    super.init(frame: .zero)
    clipsToBounds = false
    translatesAutoresizingMaskIntoConstraints = false
    card.translatesAutoresizingMaskIntoConstraints = false
    addSubview(card)
    widthConstraint = widthAnchor.constraint(equalToConstant: Self.width)
    NSLayoutConstraint.activate([
      widthConstraint,
      heightAnchor.constraint(equalToConstant: ShowFolderShelfView.height),
      card.centerXAnchor.constraint(equalTo: centerXAnchor),
      card.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}

/// Blur the backdrop at a viewport edge without filtering the scrolling text.
private final class ShowFolderShelfEdge: NSView {
  private let ramp = CAGradientLayer()

  init(leading: Bool) {
    super.init(frame: .zero)
    wantsLayer = true
    if let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 9]) {
      backgroundFilters = [blur]
    }
    ramp.startPoint = CGPoint(x: leading ? 0 : 1, y: 0.5)
    ramp.endPoint = CGPoint(x: leading ? 1 : 0, y: 0.5)
    ramp.colors = [NSColor.black.cgColor, NSColor.clear.cgColor]
    layer?.mask = ramp
    setAccessibilityElement(false)
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ramp.frame = bounds
    CATransaction.commit()
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// The shelf is a child window extending outside the welcome window. A drag
/// in its exposed background belongs to the parent. Cards and scroll-wheel
/// events continue through the normal AppKit responder chain.
final class ShowFolderShelfWindow: NSWindow {
  override func sendEvent(_ event: NSEvent) {
    if event.type == .leftMouseDown, let parent, let shelf = contentView as? ShowFolderShelfView,
       shelf.isDragBackground(shelf.convert(event.locationInWindow, from: nil)) {
      parent.performDrag(with: event)
      return
    }
    super.sendEvent(event)
  }
}

final class ShowFolderShelfView: NSView {
  static let height: CGFloat = ShowFolderCardView.size.height + 48
  static let cardOverlap = ShowFolderCardView.size.height / 4
  static let windowOverlap = height / 2 - cardOverlap
  static let cardSlotWidth = ShowFolderShelfItemView.width
  static let preferredWidth: CGFloat = 600
  private let edgeFade = CAGradientLayer()
  private let leadingBlur = ShowFolderShelfEdge(leading: true)
  private let trailingBlur = ShowFolderShelfEdge(leading: false)
  private var maskedSize = CGSize.zero

  private let scrollView = NSScrollView()
  private let glassContainer = NSGlassEffectContainerView()
  private let stackView = NSStackView()
  private let leadingSpacer = NSView()
  private let trailingSpacer = NSView()
  private var leadingSpacerWidth: NSLayoutConstraint!
  private var trailingSpacerWidth: NSLayoutConstraint!
  private var cards: [String: ShowFolderCardView] = [:]
  private var items: [String: ShowFolderShelfItemView] = [:]
  private var dismissingPaths = Set<String>()
  private var scrollEndObserver: NSObjectProtocol?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    clipsToBounds = true
    wantsLayer = true
    edgeFade.startPoint = CGPoint(x: 0, y: 0.5)
    edgeFade.endPoint = CGPoint(x: 1, y: 0.5)
    edgeFade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
    layer?.mask = edgeFade
    scrollView.wantsLayer = true
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.drawsBackground = false
    scrollView.borderType = .noBorder
    scrollView.hasHorizontalScroller = false
    scrollView.hasVerticalScroller = false
    scrollView.autohidesScrollers = true
    scrollView.horizontalScrollElasticity = .allowed
    scrollView.verticalScrollElasticity = .none
    scrollView.usesPredominantAxisScrolling = true
    scrollEndObserver = NotificationCenter.default.addObserver(
      forName: NSScrollView.didEndLiveScrollNotification,
      object: scrollView,
      queue: .main
    ) { [weak self] _ in
      self?.snapToCardPosition()
    }

    glassContainer.translatesAutoresizingMaskIntoConstraints = false
    glassContainer.spacing = 0
    stackView.translatesAutoresizingMaskIntoConstraints = false
    stackView.orientation = .horizontal
    stackView.alignment = .centerY
    stackView.spacing = 0
    leadingSpacer.translatesAutoresizingMaskIntoConstraints = false
    trailingSpacer.translatesAutoresizingMaskIntoConstraints = false
    leadingSpacerWidth = leadingSpacer.widthAnchor.constraint(equalToConstant: 0)
    trailingSpacerWidth = trailingSpacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
    leadingSpacerWidth.isActive = true
    trailingSpacerWidth.isActive = true
    stackView.addArrangedSubview(leadingSpacer)
    stackView.addArrangedSubview(trailingSpacer)
    glassContainer.contentView = stackView
    scrollView.documentView = glassContainer
    addSubview(scrollView)
    addSubview(leadingBlur)
    addSubview(trailingBlur)

    NSLayoutConstraint.activate([
      scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
      scrollView.topAnchor.constraint(equalTo: topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
      glassContainer.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
      glassContainer.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
      glassContainer.bottomAnchor.constraint(equalTo: scrollView.contentView.bottomAnchor),
      glassContainer.heightAnchor.constraint(equalTo: scrollView.contentView.heightAnchor),
      glassContainer.widthAnchor.constraint(greaterThanOrEqualTo: scrollView.contentView.widthAnchor),
      stackView.leadingAnchor.constraint(equalTo: glassContainer.leadingAnchor),
      stackView.trailingAnchor.constraint(equalTo: glassContainer.trailingAnchor),
      stackView.topAnchor.constraint(equalTo: glassContainer.topAnchor),
      stackView.bottomAnchor.constraint(equalTo: glassContainer.bottomAnchor),
    ])
  }

  override func layout() {
    super.layout()
    if bounds.size != maskedSize, bounds.width > 0, bounds.height > 0 {
      maskedSize = bounds.size
      let band = min(58, bounds.width * 0.13)
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      edgeFade.frame = bounds
      edgeFade.locations = [0, NSNumber(value: Double(band / bounds.width)), NSNumber(value: Double(1 - band / bounds.width)), 1]
      CATransaction.commit()
      leadingBlur.frame = CGRect(x: bounds.minX, y: bounds.minY, width: band, height: bounds.height)
      trailingBlur.frame = CGRect(x: bounds.maxX - band, y: bounds.minY, width: band, height: bounds.height)
    }
    let contentWidth = CGFloat(items.count) * Self.cardSlotWidth
    let edgeSpace = contentWidth <= bounds.width
      ? (bounds.width - contentWidth) / 2
      : max(0, (bounds.width - Self.cardSlotWidth) / 2)
    leadingSpacerWidth.constant = edgeSpace
    trailingSpacerWidth.constant = edgeSpace
  }

  deinit {
    if let scrollEndObserver {
      NotificationCenter.default.removeObserver(scrollEndObserver)
    }
  }

  func isDragBackground(_ point: NSPoint) -> Bool {
    bounds.contains(point) && !cards.values.contains { card in
      !card.isHidden && card.bounds.contains(card.convert(point, from: self))
    }
  }

  func resetHorizontalScrollPosition() {
    scrollView.contentView.scroll(to: .zero)
    scrollView.reflectScrolledClipView(scrollView.contentView)
  }

  private func snapToCardPosition() {
    guard CGFloat(items.count) * Self.cardSlotWidth > bounds.width else { return }
    let clipView = scrollView.contentView
    let slotWidth = Self.cardSlotWidth
    let maximumOrigin = max(0, glassContainer.frame.width - clipView.bounds.width)
    let proposedOrigin = (clipView.bounds.origin.x / slotWidth).rounded() * slotWidth
    let targetOrigin = min(max(proposedOrigin, 0), maximumOrigin)
    guard abs(targetOrigin - clipView.bounds.origin.x) > 0.5 else { return }

    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.16
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      clipView.animator().setBoundsOrigin(NSPoint(x: targetOrigin, y: clipView.bounds.origin.y))
    }
  }

  func reload(shows: [ShowFolder], target: AnyObject, openAction: Selector, dismissAction: Selector) {
    guard dismissingPaths.isEmpty else { return }
    let desiredPaths = Set(shows.map(\.identityPath))
    for (path, item) in items where !desiredPaths.contains(path) && !dismissingPaths.contains(path) {
      stackView.removeArrangedSubview(item)
      item.removeFromSuperview()
      cards.removeValue(forKey: path)
      items.removeValue(forKey: path)
    }

    // Reconcile by identity instead of rebuilding the stack. Cards are the
    // skeleton state while artwork loads, so retaining their views is what
    // keeps both their geometry and their native glass stable.
    for show in shows {
      let path = show.identityPath
      if dismissingPaths.contains(path) { continue }
      if let card = cards[path] {
        card.update(show: show)
        continue
      }
      let card = ShowFolderCardView(show: show, target: target,
                                    openAction: openAction, dismissAction: dismissAction)
      let item = ShowFolderShelfItemView(card: card)
      stackView.insertArrangedSubview(item, at: stackView.arrangedSubviews.count - 1)
      cards[path] = card
      items[path] = item
    }

    // A history refresh can change recency without changing identities.
    // Keep AppKit's arranged subviews in model order without replacing card
    // instances (and therefore without replaying the loading placeholder).
    for (index, show) in shows.enumerated() {
      guard let item = items[show.identityPath] else { continue }
      let desiredIndex = index + 1 // the leading spacer remains first
      if stackView.arrangedSubviews.indices.contains(desiredIndex),
         stackView.arrangedSubviews[desiredIndex] !== item {
        stackView.removeArrangedSubview(item)
        stackView.insertArrangedSubview(item, at: desiredIndex)
      }
    }
  }

  func setKeyboardSelectedCard(identityPath: String?) {
    for (path, card) in cards {
      card.isKeyboardSelected = path == identityPath
    }
  }

  func dismissCard(for show: ShowFolder, completion: @escaping () -> Void) {
    let path = show.identityPath
    guard dismissingPaths.insert(path).inserted else { return }
    guard let item = items[path] else {
      dismissingPaths.remove(path)
      completion()
      return
    }

    let motionDisabled = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ||
      AppEnvironment.defaults.bool(forKey: "disableAnimations")
    let fadeDuration = motionDisabled ? 0 : 0.14
    let reflowDuration = motionDisabled ? 0 : 0.14
    NSAnimationContext.runAnimationGroup { context in
      context.duration = fadeDuration
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      context.allowsImplicitAnimation = true
      item.animator().alphaValue = 0
    } completionHandler: { [weak self, weak item] in
      guard let self, let item else {
        completion()
        return
      }
      // Remove the invisible slot before reflow. Keeping a zero-width slot
      // conflicts with the fixed-width card inside it and distorts its siblings.
      self.cards.removeValue(forKey: path)
      self.items.removeValue(forKey: path)
      NSAnimationContext.runAnimationGroup { context in
        context.duration = reflowDuration
        context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        context.allowsImplicitAnimation = true
        self.stackView.removeArrangedSubview(item)
        item.removeFromSuperview()
        self.layoutSubtreeIfNeeded()
      } completionHandler: {
        self.dismissingPaths.remove(path)
        completion()
      }
    }
  }

  func setThumbnail(_ artwork: ShowFolderCardArtwork, for show: ShowFolder) {
    cards[show.identityPath]?.setThumbnail(artwork)
  }

  func needsThumbnail(for show: ShowFolder) -> Bool {
    cards[show.identityPath]?.hasThumbnail != true
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }
}
