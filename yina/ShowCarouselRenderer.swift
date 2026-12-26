//
//  ShowCarouselRenderer.swift
//  yina
//

import Cocoa
import Metal
import QuartzCore
import simd

/// Metal owns the complete moving surface, including its transparent margins.
/// Label masks and mipmaps are made on content changes, never on display ticks.
final class ShowCarouselRenderer {
  static let surfaceFormat = MTLPixelFormat.rgba16Float
  struct Artwork {
    let texture: MTLTexture
    let accent: SIMD4<Float>
  }

  struct Labels {
    let texture: MTLTexture
    let episodeWidth: Float
  }

  struct Draw {
    let pose: ShowCardPose
    let labels: Labels
    let image: Artwork?
    let previous: Artwork?
    let blend: Float
    let progress: SIMD4<Float>
    let play: Float
    var light: SIMD4<Float> = [1, 0, 0.55, 0]
    var sweeping = false
  }

  private struct Uniforms {
    let projection: simd_float3x3
    let viewport: SIMD4<Float>
    let layers: SIMD4<Float>
    let progress: SIMD4<Float>
    let lighting: SIMD4<Float>
    let surface: SIMD4<Float>
    let tint: SIMD4<Float>
    let geometry: SIMD4<Float>
    let display: SIMD4<Float>
    let light: SIMD4<Float>
  }

  let device: MTLDevice
  private let queue: MTLCommandQueue
  private let pipeline: MTLRenderPipelineState
  private let blurPipeline: MTLRenderPipelineState
  private let placeholder: Artwork

  init?(source: URL, pixelFormat: MTLPixelFormat = ShowCarouselRenderer.surfaceFormat) throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
    let library = try device.makeLibrary(source: String(contentsOf: source, encoding: .utf8), options: nil)
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "carouselVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "carouselFragment")
    let color = descriptor.colorAttachments[0]!
    color.pixelFormat = pixelFormat
    color.isBlendingEnabled = true
    color.sourceRGBBlendFactor = .one
    color.sourceAlphaBlendFactor = .one
    color.destinationRGBBlendFactor = .oneMinusSourceAlpha
    color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    self.device = device
    self.queue = queue
    pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    descriptor.vertexFunction = library.makeFunction(name: "blurVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "blurFragment")
    blurPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    guard let image = Self.bitmap(width: 120, height: 64) else { return nil }
    let colors = [CGColor(red: 0.58, green: 0.67, blue: 0.78, alpha: 1),
                  CGColor(red: 0.28, green: 0.31, blue: 0.38, alpha: 1)]
    if let gradient = CGGradient(colorsSpace: image.colorSpace, colors: colors as CFArray, locations: nil) {
      image.drawRadialGradient(gradient, startCenter: CGPoint(x: 75, y: 40), startRadius: 0,
                               endCenter: CGPoint(x: 75, y: 40), endRadius: 68, options: .drawsAfterEndLocation)
    }
    guard let fallback = Self.upload(image, queue: queue) else { return nil }
    placeholder = Artwork(texture: fallback, accent: [0.58, 0.8, 1, 1])
  }

  private static func bitmap(width: Int, height: Int, hdr: Bool = false) -> CGContext? {
    let name = hdr ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB
    var format = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    if hdr { format.formUnion([.floatComponents, .byteOrder16Little]) }
    guard let space = CGColorSpace(name: name) else { return nil }
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: hdr ? 16 : 8,
                            bytesPerRow: width * (hdr ? 8 : 4), space: space, bitmapInfo: format.rawValue)
    // ColorSync decodes the source transfer and primaries. Keep the original
    // highlight values until draw time, when we know this screen's headroom.
    if hdr { context?.setEDRTargetHeadroom(0) }
    return context
  }

  private static func upload(_ context: CGContext, queue: MTLCommandQueue) -> MTLTexture? {
    let format: MTLPixelFormat = context.bitsPerComponent == 16 ? .rgba16Float : .rgba8Unorm
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
      width: context.width, height: context.height, mipmapped: true)
    desc.usage = .shaderRead
    desc.storageMode = .shared
    guard let bytes = context.data, let texture = queue.device.makeTexture(descriptor: desc),
          let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else { return nil }
    texture.replace(region: MTLRegionMake2D(0, 0, context.width, context.height), mipmapLevel: 0,
                    withBytes: bytes, bytesPerRow: context.bytesPerRow)
    blit.generateMipmaps(for: texture)
    blit.endEncoding()
    buffer.commit()
    return texture
  }

  /// Preserve the episode's native shape. Only exceptionally narrow or wide
  /// sources need a crop to fit within the card's supported aspect range.
  func artwork(_ source: CGImage) -> Artwork? {
    let size = ShowFolderCardMetrics(image: source).size
    let width = Int((size.width * 2.5).rounded()), height = Int((size.height * 2.5).rounded())
    let hdr = source.colorSpace?.isHDR() == true || source.contentHeadroom > 1 ||
      source.bitmapInfo.contains(.floatComponents)
    guard let bitmap = Self.bitmap(width: width, height: height, hdr: hdr) else { return nil }
    let scale = max(CGFloat(width) / CGFloat(source.width), CGFloat(height) / CGFloat(source.height))
    let w = CGFloat(source.width) * scale, h = CGFloat(source.height) * scale
    bitmap.interpolationQuality = .high
    bitmap.draw(source, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
    guard let texture = Self.upload(bitmap, queue: queue), let data = bitmap.data else { return nil }

    // Favor the colored midtones over black mattes and white highlights.
    var tint = SIMD3<Float>(repeating: 0.01)
    for y in stride(from: 10, to: bitmap.height, by: 20) {
      for x in stride(from: 10, to: bitmap.width, by: 20) {
        let row = data.advanced(by: y * bitmap.bytesPerRow)
        let rgb: SIMD3<Float>
        if hdr {
          let pixel = row.assumingMemoryBound(to: Float16.self).advanced(by: x * 4)
          let linear = SIMD3(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]))
          rgb = (simd_max(linear, .zero) / max(1, linear.max())).squareRoot()
        } else {
          let pixel = row.assumingMemoryBound(to: UInt8.self).advanced(by: x * 4)
          rgb = SIMD3(Float(pixel[0]), Float(pixel[1]), Float(pixel[2])) / 255
        }
        let chroma = rgb.max() - rgb.min()
        tint += rgb * (chroma * chroma + 0.002)
      }
    }
    tint /= tint.max()
    let contrast = max(0.45, 1 - tint.min())
    tint = 1 - (1 - tint) * (0.65 / contrast)
    return Artwork(texture: texture, accent: SIMD4(tint, 1))
  }

  /// Keep the play symbol in a separate strip of the native text mask.
  /// This lets narrow or tall cards wrap their titles without touching it.
  @MainActor func labels(for show: ShowFolder, metrics: ShowFolderCardMetrics) -> Labels? {
    let size = metrics.size
    guard let bitmap = Self.bitmap(width: Int(size.width * 2) + 72, height: Int(size.height * 2)) else { return nil }
    bitmap.scaleBy(x: 2, y: 2)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
    let inset = metrics.inset
    let contentWidth = size.width - inset * 2
    let narrow = size.width < 150
    let bottom: CGFloat = narrow ? 42 : 17
    let titleWidth = contentWidth - (narrow ? 0 : 30)
    let title = show.primaryTitle as NSString
    let titleFont = NSFontManager.shared.convert(.preferredFont(forTextStyle: .title2), toHaveTrait: .boldFontMask)
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    var font = titleFont
    if title.size(withAttributes: [.font: font]).width > titleWidth {
      font = .systemFont(ofSize: narrow ? 14 : 16, weight: .bold)
    }
    while true {
      let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: style]
      let lineHeight = ceil(font.ascender - font.descender + font.leading)
      let room = max(1, Int((size.height - bottom - 39) / lineHeight))
      let limit = min(narrow ? 5 : 2, room)
      let text = NSAttributedString(string: show.primaryTitle, attributes: attributes)
      let setter = CTTypesetterCreateWithAttributedString(text)
      var lines: [NSString] = []
      var start = 0
      while start < title.length, lines.count < limit {
        let length = CTTypesetterSuggestLineBreak(setter, start, titleWidth)
        guard length > 0 else { break }
        let line = title.substring(with: NSRange(location: start, length: length))
        lines.append(line.trimmingCharacters(in: .whitespaces) as NSString)
        start += length
      }
      if start < title.length, font.pointSize > 12 {
        font = .systemFont(ofSize: font.pointSize - 1, weight: .bold)
        continue
      }
      if start < title.length, let last = lines.popLast() {
        lines.append((String(last) + " " + title.substring(from: start)) as NSString)
      }
      for (row, line) in lines.reversed().enumerated() {
        line.draw(in: CGRect(x: inset, y: bottom + CGFloat(row) * lineHeight,
                             width: titleWidth, height: lineHeight + 2), withAttributes: attributes)
      }
      break
    }

    let episode = show.secondaryTitle as NSString
    let episodeFont = NSFont.preferredFont(forTextStyle: .footnote)
    var episodeWidth: CGFloat = 0
    if episode.length > 0 {
      episodeWidth = min(contentWidth, ceil(episode.size(withAttributes: [.font: episodeFont]).width) + 16)
      style.alignment = .center
      episode.draw(in: CGRect(x: size.width - min(15, inset) - episodeWidth + 7, y: size.height - 32,
                              width: episodeWidth - 14, height: 14),
                   withAttributes: [.font: episodeFont, .foregroundColor: NSColor.white, .paragraphStyle: style])
    }
    let config = NSImage.SymbolConfiguration(pointSize: 26, weight: .bold)
    let symbol = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config)
    symbol?.draw(in: CGRect(x: size.width + 5, y: size.height / 2 - 14, width: 26, height: 28))
    guard let texture = Self.upload(bitmap, queue: queue) else { return nil }
    return Labels(texture: texture, episodeWidth: Float(episodeWidth))
  }

  // Only nonzero defocus needs intermediate pixels. Each tile holds one
  // already projected card in display pixels, including its transparent halo.
  private struct Tile {
    let x: Int
    let y: Int
    let filter: Filter
  }

  // Matches BlurFilter in ShowCarousel.metal. Each linear sample combines
  // two adjacent coefficients of the same Gaussian, on each side of center.
  private struct Filter {
    var source: SIMD4<Float>
    var axis = SIMD2<Float>(1, 0)
    var center: Float = 1
    var count: UInt32
    var taps = SIMD16<Float>(repeating: 0)

    init(row: Int, width: Int, height: Int, sigma: Float) {
      source = SIMD4(0, Float(row), Float(width), Float(height))
      // Cover three standard deviations per side with up to eight pairs.
      count = UInt32(min(8, ceil(1.5 * sigma)))
      let factor = -0.5 / (sigma * sigma)
      var total: Float = 1
      for i in 0..<Int(count) {
        let d = Float(2 * i + 1)
        let a = exp(factor * d * d), b = exp(factor * (d + 1) * (d + 1))
        taps[2 * i] = d + b / (a + b)
        taps[2 * i + 1] = a + b
        total += 2 * (a + b)
      }
      center = 1 / total
      for i in 0..<Int(count) { taps[2 * i + 1] *= center }
    }
  }

  // Reuse both surfaces on the same ordered queue. Grow in blocks so
  // the cards can tilt without reallocating on each display tick.
  private var scratch: (raw: MTLTexture, horizontal: MTLTexture)?
  func releaseBlurSurfaces() { scratch = nil }

  private func surfaces(width: Int, height: Int, format: MTLPixelFormat) -> (MTLTexture, MTLTexture)? {
    if let scratch, scratch.raw.width >= width, scratch.raw.height >= height { return scratch }
    func capacity(_ n: Int) -> Int { (n + 127) / 128 * 128 }
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
      width: capacity(max(scratch?.raw.width ?? 0, width)),
      height: capacity(max(scratch?.raw.height ?? 0, height)), mipmapped: false)
    desc.storageMode = .private
    desc.usage = [.renderTarget, .shaderRead]
    guard let raw = device.makeTexture(descriptor: desc),
          let horizontal = device.makeTexture(descriptor: desc) else { return nil }
    scratch = (raw, horizontal)
    return (raw, horizontal)
  }

  private func encoder(_ buffer: MTLCommandBuffer, target: MTLTexture) -> MTLRenderCommandEncoder? {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    pass.colorAttachments[0].storeAction = .store
    return buffer.makeRenderCommandEncoder(descriptor: pass)
  }

  private func blur(_ tile: Tile, source: MTLTexture, vertical: Bool, in encoder: MTLRenderCommandEncoder) {
    var filter = tile.filter
    let rect = filter.source
    if vertical { filter.axis = [0, 1] }
    encoder.setViewport(MTLViewport(originX: vertical ? Double(tile.x) : 0,
      originY: vertical ? Double(tile.y) : Double(rect.y), width: Double(rect.z),
      height: Double(rect.w), znear: 0, zfar: 1))
    encoder.setRenderPipelineState(blurPipeline)
    encoder.setVertexBytes(&filter, length: MemoryLayout<Filter>.stride, index: 0)
    encoder.setFragmentBytes(&filter, length: MemoryLayout<Filter>.stride, index: 0)
    encoder.setFragmentTexture(source, index: 0)
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
  }

  /// The caller presents the drawable only after every visible card has been
  /// encoded. No readback or GPU waits on the window's display link.
  func encode(_ draws: [Draw], size: CGSize, into target: MTLTexture,
              backdrop: Bool = false, headroom: Float = 1, expandSDR: Bool = false) -> MTLCommandBuffer? {
    guard size.width > 0, size.height > 0, let buffer = queue.makeCommandBuffer() else { return nil }
    let scale = CGFloat(target.width) / size.width
    var width = 0, height = 0
    let tiles: [Tile?] = draws.map { draw in
      let p = draw.pose
      // Convert the lens radius from local card points to screen pixels.
      let sigma = min(5.3, 0.66 * p.blur * p.scale * Float(scale))
      guard sigma > 0.28 else { return nil }
      // The vertex shader extends the plane by 50–52 points for the
      // reflection and shadow. Allow for its perspective near the edge.
      let pad = CGFloat(p.scale) * 58
      let bounds = p.frame.insetBy(dx: -pad, dy: -pad)
        .applying(CGAffineTransform(scaleX: scale, y: scale)).integral
      let w = Int(bounds.width), h = Int(bounds.height)
      let filter = Filter(row: height, width: w, height: h, sigma: sigma)
      width = max(width, w)
      height += h
      return Tile(x: Int(bounds.minX), y: Int(bounds.minY), filter: filter)
    }
    let viewport = MTLViewport(originX: 0, originY: 0, width: Double(target.width),
                               height: Double(target.height), znear: 0, zfar: 1)
    let range: Float = target.pixelFormat == .rgba16Float ? max(1, headroom) : 0
    func paint(_ draw: Draw, in encoder: MTLRenderCommandEncoder) {
      encoder.setRenderPipelineState(pipeline)
      let p = draw.pose
      let image = draw.image ?? placeholder
      let previous = draw.previous ?? placeholder
      var accent = previous.accent + (image.accent - previous.accent) * draw.blend
      accent.w = backdrop ? 1 : 0
      var uniforms = Uniforms(
        projection: p.projection,
        viewport: SIMD4(Float(size.width), Float(size.height), p.alpha, p.blur),
        layers: SIMD4(p.parallax.x, p.parallax.y, p.light.x, p.light.y),
        progress: draw.progress,
        lighting: SIMD4(p.cast.x, p.cast.y, p.radiance * (1 - 0.92 * p.depth), 0.19 * (1 - p.depth)),
        surface: SIMD4(draw.blend, draw.labels.episodeWidth, draw.play, draw.image == nil ? 1 : 0),
        tint: accent, geometry: p.metrics.dimensions,
        display: SIMD4(range, image.texture.pixelFormat == .rgba16Float ? 1 : 0,
                       previous.texture.pixelFormat == .rgba16Float ? 1 : 0,
                       expandSDR && draw.image != nil ? 1 : 0),
        light: draw.light)
      encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
      encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
      encoder.setFragmentTexture(image.texture, index: 0)
      encoder.setFragmentTexture(previous.texture, index: 1)
      encoder.setFragmentTexture(draw.labels.texture, index: 2)
      encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // Draw each returning card in isolation. Integer viewport translations
    // preserve the native pixel grid and let parallax move under the blur.
    var softened: MTLTexture?
    if height > 0, let (raw, horizontal) = surfaces(width: width, height: height, format: target.pixelFormat) {
      guard let first = encoder(buffer, target: raw) else { return nil }
      for (index, tile) in tiles.enumerated() {
        guard let tile else { continue }
        let rect = tile.filter.source
        var shifted = viewport
        shifted.originX = -Double(tile.x)
        shifted.originY = Double(rect.y) - Double(tile.y)
        first.setViewport(shifted)
        first.setScissorRect(MTLScissorRect(x: 0, y: Int(rect.y), width: Int(rect.z), height: Int(rect.w)))
        paint(draws[index], in: first)
      }
      first.endEncoding()
      guard let second = encoder(buffer, target: horizontal) else { return nil }
      for case let tile? in tiles { blur(tile, source: raw, vertical: false, in: second) }
      second.endEncoding()
      softened = horizontal
    }

    // Fold the vertical blur into the normal back-to-front compositing pass.
    guard let final = encoder(buffer, target: target) else { return nil }
    for (index, draw) in draws.enumerated() {
      if let tile = tiles[index], let softened {
        blur(tile, source: softened, vertical: true, in: final)
      } else {
        final.setViewport(viewport)
        paint(draw, in: final)
      }
    }
    final.endEncoding()
    return buffer
  }
}
