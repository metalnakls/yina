// Run with python3 other/tests/welcome-hdr-smoke.py. No windows or user media.
import Cocoa
import Metal

private final class Capture: NSObject, FFmpegControllerDelegate {
  private let decoder = FFmpegController()
  private let finished = DispatchSemaphore(value: 0)
  private var output: FFThumbnail?

  func frame(_ file: URL, card: Bool) -> FFThumbnail {
    decoder.delegate = self
    decoder.thumbnailCount = 1
    if card {
      decoder.generateThumbnail(forFile: file.path, atTime: 0, thumbWidth: 480)
    } else {
      decoder.generateThumbnail(forFile: file.path, thumbWidth: 240)
    }
    precondition(finished.wait(timeout: .now() + 10) == .success, "No decoded frame")
    return output!
  }

  func didUpdate(_ frames: [FFThumbnail]?, forFile file: String, withProgress progress: Int) {}
  func didGenerate(_ frames: [FFThumbnail], forFile file: String, succeeded: Bool) {
    output = frames.first
    finished.signal()
  }
}

@main private enum WelcomeHDRSmoke {
  @MainActor static func main() throws {
    precondition(AppEnvironment.isCleanStart)
    NSApplication.shared.setActivationPolicy(.prohibited)
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    Utility.createDirIfNotExist(url: Utility.thumbnailCacheURL)
    let renderer = try ShowCarouselRenderer(source: URL(fileURLWithPath: "yina/ShowCarousel.metal"))!
    let size = ShowFolderShelfView.preferredSize
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ShowCarouselRenderer.surfaceFormat,
      width: Int(size.width), height: Int(size.height), mipmapped: false)
    descriptor.usage = .renderTarget
    descriptor.storageMode = .shared
    let target = renderer.device.makeTexture(descriptor: descriptor)!
    let pose = ShowCarouselLayout.poses(count: 1, size: size, motion: ShowCarouselMotion(),
      pointer: .zero, attention: 0, time: 0, reduced: true)[0]
    let show = ShowFolder(folderURL: root, primaryTitle: "Fixture", resumeURL: root, secondaryTitle: "",
      lastPlayedAt: Date(), position: 360, duration: 720, thumbnailCacheName: "fixture")
    let labels = renderer.labels(for: show, metrics: .standard)!
    let original = Data(#"{"brightness":8,"contrast":0,"saturation":0,"gamma":0,"hue":0}"#.utf8)
    let legacy = try JSONDecoder().decode(ShowCardPicture.self, from: original)
    precondition(legacy.brightness == 8 && (legacy.midtones ?? 0) == 0)
    var stripes: [SIMD3<Float>] = []
    func draw(_ image: CGImage, range: Float, progress: Bool = false, midtones: Int = 0,
              focused: Bool = false) -> [Float] {
      var pose = pose
      if focused { pose.labelOpacity = 0 }
      let art = renderer.artwork(image, midtones: midtones)!
      let tip: SIMD4<Float> = progress ? pose.metrics.progressTip(for: show) : [-1, 0, 0, 1]
      let item = ShowCarouselRenderer.Draw(pose: pose, labels: labels, image: art, previous: nil,
                                           blend: 1, progress: tip, play: 0)
      let buffer = renderer.encode([item], size: size, into: target, headroom: range)!
      buffer.commit()
      buffer.waitUntilCompleted()
      precondition(buffer.status == .completed)
      var pixels = [SIMD4<Float16>](repeating: .zero, count: target.width * target.height)
      pixels.withUnsafeMutableBytes {
        target.getBytes($0.baseAddress!, bytesPerRow: target.width * 8,
                        from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0)
      }
      precondition(pixels[0].w == 0)
      if focused {
        stripes = stride(from: -105, through: 105, by: 30).map { x in
          let p = pose.project([Float(x), 0])
          let rgb = pixels[Int(p.y) * target.width + Int(p.x)]
          return SIMD3(Float(rgb.x), Float(rgb.y), Float(rgb.z))
        }
      }
      func sample(_ p: CGPoint) -> Float { Float(pixels[Int(p.y) * target.width + Int(p.x)].y) }
      if progress {
        let point = pose.project(SIMD2(tip.x, tip.y) - pose.metrics.halfSize)
        precondition(sample(point) > 1.15, "SDR progress tip on HDR glass")
      }
      return [-90, -30, 30, 90].map { sample(pose.project([Float($0), -10])) }
    }
    let args = CommandLine.arguments
    for (i, index) in args.indices.filter({ args[$0] == "--dolby" }).enumerated() {
      let file = URL(fileURLWithPath: args[index + 1])
      let png = URL(fileURLWithPath: args[index + 2])
      let key = "dolby-\(i)"
      if !args.contains("--relaunch") {
        let capture = Capture()
        let frame = capture.frame(file, card: true)
        ThumbnailCache.write([frame], forName: key, forVideo: file, cardArtwork: true)
      }
      let cached = ThumbnailCache.readOneFrame(forName: key)!
      let image = cached.image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
      precondition(cached.preservesHDR && image.bitsPerComponent >= 10 && image.colorSpace?.isHDR() == true)
      let source = CGImageSourceCreateWithURL(png as CFURL, nil)!
      let reference = CGImageSourceCreateImageAtIndex(source, 0, nil)!
      precondition(reference.bitsPerComponent >= 10 && reference.colorSpace?.isHDR() == true)
      _ = draw(reference, range: 8, focused: true)
      let expected = stripes
      _ = draw(image, range: 8, focused: true)
      for (sample, target) in zip(stripes, expected) {
        for c in 0..<3 {
          precondition(abs(sample[c] - target[c]) < 0.002 + 0.012 * abs(target[c]),
                       "Dolby Vision card \(sample), player \(target)")
        }
      }
      print("Dolby Vision \(i + 1) matches the rendered player reference at all eight samples")
    }
    for name in ["smpte2084", "arib-std-b67"] {
      let url = root.appendingPathComponent(name + ".S01E01.mkv")
      let episode = ShowFolder.episodeCard(folderURL: root, latest: ShowFolderHistoryItem(
        url: url, lastPlayedAt: Date(), position: 0.5, duration: 1, thumbnailCacheName: name))
      let relaunch = CommandLine.arguments.contains("--relaunch")
      if !relaunch {
        let capture = Capture()
        let thumb = capture.frame(url, card: true)
        let image = ShowFolderCardArtwork.make(from: thumb.image!)!.image
        print("\(name) FFmpeg frame \(image.bitsPerComponent)-bit \(String(describing: image.colorSpace?.name)), headroom \(image.contentHeadroom)")
        fflush(stdout)
        precondition(image.bitsPerComponent >= 10 && image.colorSpace?.isHDR() == true, "Lost source transfer function")
        ThumbnailCache.write([thumb], forName: episode.artworkCacheName, forVideo: url, cardArtwork: true)
        let saved = ThumbnailCache.readOneFrame(forName: episode.artworkCacheName)!
        precondition(saved.preservesHDR)
        let decoded = ShowFolderCardArtwork.make(from: saved.image)!.image
        let fresh = draw(image, range: 4)
        let cached = draw(decoded, range: 4)
        let sdr = draw(decoded, range: 1)
        print("\(name) fresh \(fresh), cached \(cached), SDR \(sdr)")
        fflush(stdout)
        for bars in [fresh, cached] {
          precondition(bars.allSatisfy { $0.isFinite && $0 <= 4.001 })
          precondition(bars[0] < 0.2 && bars[1] < 1 && bars[2] > 1 && bars[3] > 2)
          precondition(zip(bars, bars.dropFirst()).allSatisfy { $0 < $1 })
        }
        precondition(sdr.allSatisfy { $0 >= 0 && $0 <= 1 })
        let lifted = draw(decoded, range: 4, midtones: 50)
        precondition(lifted[0] > cached[0] && lifted[1] > cached[1] * 1.3 && lifted[2] > cached[2])
        precondition(abs(lifted[3] - cached[3]) < 0.005, "Lifted a protected HDR highlight")
        print("\(name) midtones at 50 \(lifted)")
        precondition(ThumbnailCache.readOneFrame(forName: episode.artworkCacheName, nearest: episode.position,
                                                 maximumDistance: ShowFolder.artworkTolerance) == nil)
        let timeline = capture.frame(url, card: false)
        let peek = ShowFolderCardArtwork.make(from: timeline.image!)!.image
        precondition(peek.bitsPerComponent == 8 && peek.colorSpace?.isHDR() == false)
        let normal = draw(peek, range: 4, progress: true)
        let raised = draw(peek, range: 4, progress: true, midtones: 50)
        precondition(raised[1] > normal[1] && raised.allSatisfy { $0 >= 0 && $0 <= 1 })
      } else {
        precondition(!FileManager.default.fileExists(atPath: url.path))
      }
      let start = CACurrentMediaTime()
      if !relaunch {
        WelcomeArtworkRequest.cacheClosingFrame(url: url, key: name, position: episode.position, duration: 1)
        WelcomeArtworkRequest.cacheClosingFrame(url: url, key: name, position: episode.position, duration: 1)
        precondition(HistoryController.shared.outstanding == 1)
      }
      let shelf = ShowFolderShelfView(frame: CGRect(origin: .zero, size: size))
      shelf.install(renderer)
      shelf.reload(shows: [episode], target: NSApp, openAction: #selector(NSApplication.hide(_:)),
                   dismissAction: #selector(NSApplication.hide(_:)))
      shelf.checkArtworkCache(for: episode)
      precondition(shelf.scene(at: CACurrentMediaTime()).isEmpty, "Shader flashed before disk lookup")
      let request = WelcomeArtworkRequest(id: UUID(), show: episode) { _, _ in fatalError("Decoded twice") }
      var restored: ShowFolderCardArtwork?
      var painted = false
      request.lookup(on: .global(qos: .utility)) { art in
        shelf.setThumbnail(art, for: episode)
      } completion: { art in
        precondition(art != nil, "Closing frame missed the cache")
        restored = art
      }
      withExtendedLifetime(request) {
        while (!painted || restored == nil) && CACurrentMediaTime() - start < 3 {
          RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
          if let first = shelf.scene(at: CACurrentMediaTime()).first {
            precondition(first.image != nil && first.developing.z == 1 && first.previous == nil,
                         "First cached picture must be fully revealed")
            painted = true
          }
        }
      }
      precondition(painted && HistoryController.shared.outstanding == 0)
      let restoredBars = draw(restored!.image, range: 4)
      precondition(restoredBars[0] > 2 && restoredBars[3] < 0.2, "Restored stale or clipped frame")
      let phase = relaunch ? "offline relaunch" : "stop and restore"
      print("\(name) \(phase) \(Int(1000 * (CACurrentMediaTime() - start))) ms. Restored \(restoredBars)")
    }
    if CommandLine.arguments.contains("--relaunch") {
      print("PASS: latest HDR stop frame, offline relaunch, first paint, midtones, protected highlights and SDR")
    }
  }
}
