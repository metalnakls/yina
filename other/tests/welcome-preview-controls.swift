import AppKit
import simd

/// Number keys change only the size of the preview. Keep modified
/// shortcuts in AppKit and accept the number pad on extended keyboards.
func welcomePreviewCount(for event: NSEvent) -> Int? {
  guard event.type == .keyDown,
        event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
  let row: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
  let pad: [UInt16] = [82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
  return row.firstIndex(of: event.keyCode) ?? pad.firstIndex(of: event.keyCode)
}

/// Build the preview deck once. Repeating artwork can then share a CGImage
/// while each card keeps a stable identity, phase and position across counts.
func welcomePreviewDeck(_ saved: [(show: ShowFolder, art: ShowFolderCardArtwork)])
  -> [(show: ShowFolder, art: ShowFolderCardArtwork)] {
  guard !saved.isEmpty else { return [] }
  let count = ShowCarouselRenderer.Exposure.allCases.count
  var deck = Array(saved.prefix(count))
  while deck.count < count {
    let (source, artwork) = saved[deck.count % saved.count]
    let folder = URL(fileURLWithPath: "/fixtures/welcome/\(deck.count)", isDirectory: true)
    let card = ShowFolder(folderURL: folder, primaryTitle: source.primaryTitle, resumeURL: source.resumeURL,
                          secondaryTitle: source.secondaryTitle, lastPlayedAt: source.lastPlayedAt,
                          position: source.position, duration: source.duration,
                          thumbnailCacheName: source.thumbnailCacheName,
                          movieIdentity: source.isMovie ? folder.path : nil)
    deck.append((card, artwork))
  }
  return deck
}

private extension ShowFolderCardMetrics {
  init(studySize: CGSize, radius: Float, inset: CGFloat) {
    size = studySize
    self.radius = radius
    self.inset = inset
  }
}

/// Compare the same card, film and loading clock while changing one
/// optical property. These choices belong only to the standalone preview.
struct WelcomePreviewStudy {
  var parallax = 0
  var shape = 0
  var began = 0.0
  var lettering = 0
  var exposures: [ShowCarouselRenderer.Exposure] = [
    .frost, .aurora, .ink, .silk, .projector, .prism, .fire, .sand, .canopy, .cobalt
  ]

  mutating func rotate(_ step: Int) {
    if step > 0 { exposures.append(exposures.removeFirst()) }
    else { exposures.insert(exposures.removeLast(), at: 0) }
  }

  func pose(_ source: ShowCardPose, at time: Double) -> ShowCardPose {
    guard parallax != 0 || shape != 0 else { return source }
    var metrics = source.metrics
    var matrix = source.projection
    let amount: Float = [0, 1, 0.56][parallax]
    let flat = simd_float3x3(columns: (SIMD3(source.scale, 0, 0), SIMD3(0, source.scale, 0), matrix.columns.2))
    matrix = matrix * (1 - amount) + flat * amount
    let depth = source.parallax * (1 + 0.75 * amount)
    if shape == 1 {
      metrics = .init(studySize: metrics.size, radius: metrics.halfSize.min() * 0.98, inset: metrics.inset)
    } else if shape == 2 && time - began < 0.72 {
      let t = min(1, max(0, (time - began) / 0.72))
      let spread = CGFloat(t * t * (3 - 2 * t))
      let d = 0.61 * min(metrics.size.width, metrics.size.height)
      let size = CGSize(width: d + (metrics.size.width - d) * spread,
                        height: d + (metrics.size.height - d) * spread)
      let radius = Float(min(size.width, size.height)) * 0.49
      metrics = .init(studySize: size, radius: radius + (metrics.radius - radius) * Float(spread),
                      inset: metrics.inset)
    }
    return ShowCardPose(index: source.index, metrics: metrics, scale: source.scale,
                        projection: matrix, parallax: depth, light: source.light, cast: source.cast,
                        radiance: source.radiance, depth: source.depth, blur: source.blur, alpha: source.alpha,
                        glint: source.glint, orbit: source.orbit)
  }
}

/// Keep the material choice on the preview, so new cards inherit it.
@MainActor final class WelcomePreviewGlass: NSObject {
  let item = NSMenuItem(title: "Clear Glass", action: #selector(toggle), keyEquivalent: "b")
  var changed: (() -> Void)?
  var style: NSGlassEffectView.Style { item.state == .on ? .clear : .regular }

  override init() {
    super.init()
    item.target = self
    item.state = .on
    item.keyEquivalentModifierMask = []
  }

  @objc func toggle() {
    item.state = item.state == .on ? .off : .on
    changed?()
  }
}

/// Standalone Welcome previews have no main nib to supply the app menus.
@MainActor
func installWelcomePreviewMenus(for window: NSWindow, glass: WelcomePreviewGlass? = nil) {
  let app = NSApplication.shared
  let bar = NSMenu()
  func menu(_ title: String, in parent: NSMenu) -> NSMenu {
    let submenu = NSMenu(title: title)
    parent.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
    return submenu
  }

  let name = window.title
  let application = menu(name, in: bar)
  application.addItem(withTitle: "About " + name, action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
  application.addItem(.separator())
  app.servicesMenu = menu("Services", in: application)
  application.addItem(.separator())
  application.addItem(withTitle: "Hide " + name, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
  let others = application.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
  others.keyEquivalentModifierMask = [.command, .option]
  application.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
  application.addItem(.separator())
  application.addItem(withTitle: "Quit " + name, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

  let file = menu("File", in: bar)
  file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
  let view = menu("View", in: bar)
  if let glass {
    view.addItem(glass.item)
    view.addItem(.separator())
  }
  let fullScreen = view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
  fullScreen.keyEquivalentModifierMask = [.command, .control]
  let windows = menu("Window", in: bar)
  windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
  windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
  windows.addItem(.separator())
  windows.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
  app.mainMenu = bar
  app.windowsMenu = windows
}
