// Run from the checkout root. No window, media open or changes to saved history.
import Cocoa
import Metal
import simd

@main struct WelcomeCarouselSmoke {
  @MainActor static func main() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let args = CommandLine.arguments
    let shader = args.firstIndex(of: "--shader").map { args[$0 + 1] } ?? "yina/ShowCarousel.metal"
    let source = URL(fileURLWithPath: shader)
    guard let renderer = try ShowCarouselRenderer(source: source, pixelFormat: .bgra8Unorm) else { fatalError("Metal unavailable") }
    var shows: [ShowFolder]
    let cache: URL?
    if let option = args.firstIndex(of: "--saved") {
      let defaults = UserDefaults(suiteName: args[option + 1])!
      shows = ShowFolderSnapshotStore.loadCards(defaults: defaults)
      cache = URL(fileURLWithPath: args[option + 2], isDirectory: true)
    } else {
      cache = nil
      shows = (0..<9).map { i in
        let folder = URL(fileURLWithPath: "/fixtures/Show-\(i)", isDirectory: true)
        return ShowFolder(folderURL: folder, primaryTitle: "Show \(i)", resumeURL: folder.appendingPathComponent("S01E01.mkv"),
                          secondaryTitle: "S01E01", lastPlayedAt: Date(), position: Double(i + 1) * 90,
                          duration: 900, thumbnailCacheName: "fixture")
      }
    }
    precondition(!shows.isEmpty)
    var metrics = Array(repeating: ShowFolderCardMetrics.standard, count: shows.count)
    var images = try shows.enumerated().map { index, show -> ShowCarouselRenderer.Artwork? in
      guard let cache else { return nil }
      let key = "welcome-artwork-960-" + show.thumbnailCacheName
      guard !key.contains("/") else { return nil }
      let data = try Data(contentsOf: cache.appendingPathComponent(key))
      let start = (data.first ?? 0) >= 3 ? 37 : 33
      guard data.count > start, let image = NSImage(data: data.dropFirst(start)),
            let frame = ShowFolderCardArtwork.make(from: image) else { fatalError("No cached frame") }
      metrics[index] = ShowFolderCardMetrics(image: frame.image)
      return renderer.artwork(frame.image)
    }
    let size = ShowFolderShelfView.preferredSize
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
      width: Int(size.width * 2), height: Int(size.height * 2), mipmapped: false)
    desc.usage = .renderTarget
    desc.storageMode = .shared
    let target = renderer.device.makeTexture(descriptor: desc)!
    var labels = zip(shows, metrics).map { renderer.labels(for: $0, metrics: $1)! }
    var motion = ShowCarouselMotion()
    func render(_ draws: [ShowCarouselRenderer.Draw], backdrop: Bool = false) {
      let frame = renderer.encode(draws, size: size, into: target, backdrop: backdrop)!
      frame.commit()
      frame.waitUntilCompleted()
      precondition(frame.status == .completed, "\(String(describing: frame.error))")
    }
    func checkLoadingDeck() {
      let shelf = ShowFolderShelfView(frame: CGRect(origin: .zero, size: size))
      shelf.install(renderer)
      let deck = (0..<20).map { i -> ShowFolder in
        let url = URL(fileURLWithPath: "/fixtures/deck/\(i)", isDirectory: true)
        return ShowFolder(folderURL: url, primaryTitle: "Show \(i)", resumeURL: url.appendingPathComponent("S01E01.mkv"),
                          secondaryTitle: "S01E01", lastPlayedAt: Date(), position: 0, duration: 900,
                          thumbnailCacheName: "fixture")
      }
      shelf.reload(shows: deck, target: NSApp, openAction: #selector(NSApplication.hide(_:)),
                   dismissAction: #selector(NSApplication.hide(_:)))
      var time = CACurrentMediaTime()
      var previous = [Int: ShowCarouselRenderer.Exposure]()
      for step in [0, 1, 1, -1, -1, -1, 1] {
        if step != 0 { shelf.step(step) }
        for _ in 0..<24 {
          time += 1.0 / 45
          let draws = shelf.scene(at: time)
          let current = Dictionary(uniqueKeysWithValues: draws.map { ($0.pose.index, $0.exposure) })
          precondition(current.count >= 9 && Set(current.values).count == current.count, "Repeated loading material")
          for (key, value) in current where previous[key] != nil {
            precondition(previous[key] == value, "A visible card changed material")
          }
          previous = current
        }
      }
    }

    func checkReveals(_ front: ShowCarouselRenderer.Draw) {
      // The Metal surface can be fully clear here. Check the actual native
      // blur mask separately, including the curved parts of all four sides.
      let button = ShowFolderCardView(show: shows[front.pose.index], exposure: .canopy,
                                      target: NSApplication.shared, openAction: #selector(NSApplication.hide(_:)),
                                      dismissAction: #selector(NSApplication.hide(_:)))
      let mask = button.backdrop.layer!.mask!
      let shape = button.metrics
      let coverage = CGContext(data: nil, width: Int(shape.size.width * 2), height: Int(shape.size.height * 2),
                               bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      coverage.scaleBy(x: 2, y: 2)
      mask.render(in: coverage)
      let maskPixels = coverage.data!.assumingMemoryBound(to: UInt8.self)
      for y in 0..<coverage.height {
        for x in 0..<coverage.width {
          let p = (SIMD2(Float(x), Float(y)) + 0.5) / 2 - shape.halfSize
          let q = simd_max(simd_abs(p) - shape.halfSize + shape.radius, .zero)
          let edge = cbrt(simd_dot(q * q, q)) - shape.radius
          if abs(edge) < 0.5 { continue }
          let alpha = maskPixels[y * coverage.bytesPerRow + 4 * x + 3]
          precondition(alpha == (edge < 0 ? 255 : 0), "Blur mask diverged from rim at \(x), \(y)")
        }
      }
      // Keep the pose, text and glints fixed. Only the material can move.
      let bounds = front.pose.frame
      let area = MTLRegionMake2D(Int(bounds.midX * 2 - bounds.width * 0.7),
                                 Int(bounds.midY * 2 - bounds.height * 0.7),
                                 Int(bounds.width * 1.4), Int(bounds.height * 1.4))
      // Check the reveal against actual picture detail even on a clean
      // profile. A flat black fallback can hide a late cut to the movie.
      let film = CGContext(data: nil, width: 480, height: 270, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
      film.setFillColor(red: 0.12, green: 0.23, blue: 0.39, alpha: 1)
      film.fill(CGRect(x: 0, y: 0, width: 480, height: 270))
      film.setFillColor(red: 0.96, green: 0.73, blue: 0.46, alpha: 1)
      film.fillEllipse(in: CGRect(x: 201, y: 104, width: 142, height: 142))
      let picture = front.image ?? renderer.artwork(film.makeImage()!)!
      var card = ShowCarouselRenderer.Draw(pose: front.pose, labels: front.labels, image: picture,
                                          previous: nil, blend: 1, progress: front.progress, play: front.play)
      func sample(time: Float, progress: Float) -> [UInt8] {
        card.developing = [time, 0.87, progress, 1]
        render([card], backdrop: true)
        let row = area.size.width * 4
        var pixels = [UInt8](repeating: 0, count: row * area.size.height)
        pixels.withUnsafeMutableBytes {
          target.getBytes($0.baseAddress!, bytesPerRow: row, from: area, mipmapLevel: 0)
        }
        return pixels
      }
      func distinct(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        var changed = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 6 { changed += 1 }
        return changed > a.count / 40
      }
      for material in ShowCarouselRenderer.Exposure.allCases {
        card.exposure = material
        let held = sample(time: 1.3, progress: 0)
        let filled = sample(time: 1.3, progress: 0.42)
        let loaded = sample(time: 1.3, progress: 1)
        let alpha = stride(from: 3, to: held.count, by: 4)
        precondition(alpha.contains { held[$0] < 128 }, "\(material) hid the glass")
        precondition(alpha.allSatisfy { filled[$0] >= 254 }, "\(material) missed part of the pane")
        precondition(alpha.allSatisfy { loaded[$0] == 255 }, "Desktop leaked through the picture")
        precondition(distinct(held, sample(time: 0, progress: 0)), "\(material) stayed still")
        precondition(!distinct(loaded, sample(time: 1.3, progress: 0.999)), "\(material) cut to the picture")
        // A global dissolve changes pixels too. Require a patch of finished
        // picture and a patch of material in the same intermediate frame.
        let hasMovingEdge = [Float(0.57), 0.64, 0.71].contains { progress in
          let middle = sample(time: 1.3, progress: progress)
          var picture = 0, covered = 0
          for i in stride(from: 0, to: held.count, by: 4) {
            func error(_ pixels: [UInt8]) -> Int {
              (i...i+2).reduce(0) { $0 + abs(Int(pixels[$1]) - Int(loaded[$1])) }
            }
            if error(filled) < 78 { continue }
            if error(middle) <= 9 { picture += 1 }
            if error(middle) >= 78 { covered += 1 }
          }
          return min(picture, covered) > held.count / 400
        }
        precondition(hasMovingEdge, "\(material) lost its moving edge")
        print("Rendered \(material) in motion and mid-reveal")
      }
    }
    func capture(_ path: String?) {
      let hover = args.contains("--hover")
      let poses = ShowCarouselLayout.poses(count: shows.count, size: size, motion: motion,
                                          pointer: [0.39, 0.295], attention: hover ? 1 : 0, time: 0, reduced: false,
                                          metrics: { metrics[$0] })
      let draws = poses.map { pose in
        ShowCarouselRenderer.Draw(pose: pose, labels: labels[pose.index], image: images[pose.index],
          previous: nil, blend: 1, progress: pose.metrics.progressTip(for: shows[pose.index]),
          play: hover && pose.index == motion.selectedIndex(count: shows.count) ? 1 : 0)
      }
      if args.contains("--reveals") { checkReveals(draws.last!) }
      render(draws)
      let bitmap = CGContext(data: nil, width: target.width, height: target.height, bitsPerComponent: 8,
        bytesPerRow: target.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
      target.getBytes(bitmap.data!, bytesPerRow: bitmap.bytesPerRow,
                      from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0)
      if let path {
        let png = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(png, bitmap.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(png))
      }
      let bytes = bitmap.data!.assumingMemoryBound(to: UInt8.self)
      precondition(bytes[3] == 0)
      for pose in poses where pose.alpha > 0.99 {
        let center = pose.project(.zero)
        let pixel = Int(center.y * 2) * bitmap.bytesPerRow + Int(center.x * 2) * 4
        precondition(pose.contains(center) && bytes[pixel + 3] == 255, "Background leaks through a card")
      }
      print("Rendered \(shows.count) show cards with \(images.compactMap { $0 }.count) frames")
    }
    if args.contains("--reveals") { checkLoadingDeck() }
    capture(args.firstIndex(of: "--render").map { args[$0 + 1] })
    if let option = args.firstIndex(of: "--sample-sheet") {
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[option+1]) as CFURL, nil)!
      let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil)!
      let width = sheet.width / 3, height = sheet.height / 3
      let titles = ["Night Shift", "The Ascent", "Roma", "Apex", "Company", "Below", "Wild Isles", "After Hours", "North Sea"]
      for i in 0..<max(0, 9 - shows.count) {
        let area = CGRect(x: (i % 3) * width + 2, y: (i / 3) * height + 2, width: width - 4, height: height - 4)
        let folder = URL(fileURLWithPath: "/fixtures/\(i)", isDirectory: true)
        let show = ShowFolder(folderURL: folder, primaryTitle: titles[i], resumeURL: folder.appendingPathComponent("S02E03.mkv"),
                              secondaryTitle: "S02E03", lastPlayedAt: Date(), position: Double(i + 2) * 87,
                              duration: 720, thumbnailCacheName: "fixture")
        shows.append(show)
        let ratios: [CGFloat] = [9.0 / 16, 16.0 / 9, 1, 2.39, 4.0 / 3]
        let aspect = ratios[i % ratios.count]
        let w = min(area.width, area.height * aspect), h = min(area.height, area.width / aspect)
        let crop = CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
        let source = sheet.cropping(to: crop)!
        let shape = ShowFolderCardMetrics(image: source)
        images.append(renderer.artwork(source))
        metrics.append(shape)
        labels.append(renderer.labels(for: show, metrics: shape)!)
      }
      motion.reset(to: 5)
      capture(args[option+2])
    }
  }
}
