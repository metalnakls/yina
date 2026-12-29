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
  // Xcode compiles the shaders into the app. Create device-specific
  // pipelines off main once and reuse them across Welcome windows.
  static let welcome: ShowCarouselRenderer? = {
    do { return try ShowCarouselRenderer() }
    catch {
      NSLog("Welcome Metal pipeline: %@", error.localizedDescription)
      return nil
    }
  }()

  /// Nine local swatches in texture order. The fourth component is the
  /// amount of colored light that can reach this part of the glass.
  struct Glass {
    var top = simd_float3x4()
    var middle = simd_float3x4()
    var bottom = simd_float3x4()

    func toward(_ next: Glass, by t: Float) -> Glass {
      if t >= 1 { return next }
      return Glass(top: top + (next.top - top) * t,
                   middle: middle + (next.middle - middle) * t,
                   bottom: bottom + (next.bottom - bottom) * t)
    }
  }

  private struct Swatch {
    var light = SIMD3<Float>.zero
    var weight: Float = 0
    var luma: Float = 0
    var count: Float = 0

    mutating func sample(_ rgb: SIMD3<Float>, chroma: Float) {
      let value = simd_dot(rgb, SIMD3(0.213, 0.715, 0.072))
      let w = max(0, chroma - 0.024) * min(1, value * 10) * max(0, 1 - value * value)
      light += rgb * (w * w / max(0.03, rgb.max()))
      weight += w * w
      luma += value
      count += 1
    }

    var color: SIMD4<Float> {
      guard weight > 0 else { return .zero }
      let normalized = light / max(0.0001, light.max())
      let chroma = 1 - normalized.min()
      let darkness = 1 - min(1, max(0, (luma / count - 0.08) / 0.42))
      let confidence = min(1, weight / count * 2400) * min(1, chroma * 3)
      let hue = 1 - (1 - normalized) * (0.76 / max(0.25, chroma))
      return SIMD4(hue, confidence * (0.17 + 0.83 * darkness * darkness))
    }
  }

  struct Artwork {
    let texture: MTLTexture
    let accent: SIMD4<Float>
    var glass = Glass()

    /// Take the selected, already displayed image once. There is no read
    /// of the video drawable and no second correction or shader pass.
    func picture() -> CGImage? {
      let hdr = texture.pixelFormat == .rgba16Float
      guard let bitmap = ShowCarouselRenderer.bitmap(width: texture.width, height: texture.height, hdr: hdr),
            let data = bitmap.data else { return nil }
      texture.getBytes(data, bytesPerRow: bitmap.bytesPerRow,
                       from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
      return bitmap.makeImage()
    }
  }

  // ColorSync decodes PQ to 203 nits per unit. The player's PQ drawable
  // uses a 100-nit reference in the compositor. Plain SDR stays at 1.
  struct VideoWhite {
    var hdr = false
    var sdr = false

    func scale(forHDR sourceHDR: Bool) -> Float {
      (sourceHDR ? hdr : sdr) ? 203 / 100 : 1
    }

    /// Match the player on the native launch surface and the playback cover.
    /// A picture already processed by Metal needs only the white point.
    func cover(_ image: CGImage, midtones: Int = 0) -> CGImage {
      let sourceHDR = image.colorSpace?.isHDR() == true || image.contentHeadroom > 1 ||
        image.bitmapInfo.contains(.floatComponents)
      let scale = scale(forHDR: sourceHDR)
      guard scale != 1 || midtones > 0,
            let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return image }
      let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        .union([.floatComponents, .byteOrder32Little])
      guard let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 32,
                                   bytesPerRow: image.width * 16, space: space, bitmapInfo: format.rawValue),
            let data = bitmap.data else { return image }
      bitmap.setEDRTargetHeadroom(0)
      bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      let pixels = data.assumingMemoryBound(to: SIMD4<Float>.self)
      let knee: Float = sourceHDR ? 600 : 203
      let lift = 0.015 * Float(min(100, midtones))
      for index in 0..<(image.width * image.height) {
        var gain = scale
        if lift > 0 {
          // Same linear-light shoulder as cardMidtones in ShowCarousel.metal.
          let p = pixels[index]
          let peak = max(p.x, p.y, p.z) * 203
          if peak > 0 && peak < knee {
            let room = 1 - peak / knee
            gain *= 1 + lift * peak / (peak + 0.5) * room * room
          }
        }
        pixels[index] *= SIMD4(gain, gain, gain, 1)
      }
      guard let result = bitmap.makeImage() else { return image }
      return CGImageCreateCopyWithContentHeadroom(scale * max(1, image.contentHeadroom), result) ?? result
    }
  }

  struct Labels {
    let texture: MTLTexture
    let episodeWidth: Float
    let subtitleTop: Float
  }

  struct LabelMask {
    let bitmap: CGContext
    let episodeWidth: Float
    let subtitleTop: Float

    func overlay(inset: CGFloat) -> CGImage? {
      guard let mask = bitmap.makeImage(),
            let text = CGContext(data: nil, width: bitmap.width / 2, height: bitmap.height / 2,
                                 bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      let bounds = CGRect(x: 0, y: 0, width: text.width, height: text.height)
      if episodeWidth > 0 {
        let w = CGFloat(episodeWidth) * 2
        let pill = CGRect(x: bounds.width - 2 * min(16, inset) - w, y: bounds.height - 64, width: w, height: 36)
        text.addPath(CGPath(roundedRect: pill, cornerWidth: 18, cornerHeight: 18, transform: nil))
        text.setFillColor(gray: 0.06, alpha: 0.55)
        text.fillPath()
      }
      text.clip(to: bounds, mask: mask)
      text.setFillColor(gray: 1, alpha: 1)
      text.fill(bounds)
      return text.makeImage()
    }
  }

  // Raw values match the branches in developingLight.
  enum Exposure: UInt32, CaseIterable {
    case fire, sand, canopy, cobalt, frost, aurora, ink, silk, projector, prism

    // Speed is integrated by the card so a change of depth or tempo
    // never skips ahead in the motion.
    func pace(at age: Double, phase: Double) -> Double {
      switch self {
      case .fire:
        let pulse = 0.5 + 0.5 * sin(1.08 * age + phase + 0.81 * sin(0.61 * age - phase))
        return 0.16 + 0.31 * pulse * pulse
      case .sand:
        let wind = 0.5 + 0.5 * cos(0.73 * age + phase + 0.62 * sin(1.21 * age - phase))
        return 0.21 + 0.51 * wind * wind
      case .canopy:
        let breeze = 0.5 + 0.5 * cos(1.47 * age - phase)
        let gust = 0.5 + 0.5 * sin(1.06 * age + phase + 0.67 * sin(0.72 * age))
        return 0.28 + 0.22 * breeze + 0.85 * pow(gust, 5)
      case .cobalt:
        let swell = 0.5 + 0.5 * sin(0.82 * age + phase + 0.53 * cos(0.57 * age - phase))
        return 0.24 + 0.51 * swell * swell
      case .frost:
        return 0.36 + 0.21 * sin(0.84 * age + phase)
      case .aurora:
        return 0.42 + 0.26 * sin(1.13 * age - phase + 0.32 * sin(age))
      case .ink:
        return 0.25 + 0.14 * cos(1.51 * age + phase)
      case .silk:
        return 0.43 + 0.28 * cos(0.82 * age + phase + 0.53 * sin(age))
      case .projector:
        return 0.64 + 0.28 * sin(0.62 * age - phase)
      case .prism:
        return 0.32 + 0.23 * sin(0.87 * age + phase)
      }
    }

    var revealDuration: Double {
      switch self {
      case .fire: return 1.88
      case .sand: return 1.81
      case .canopy: return 2.08
      case .cobalt: return 1.63
      case .frost: return 1.92
      case .aurora: return 1.74
      case .ink: return 1.91
      case .silk: return 1.69
      case .projector: return 1.52
      case .prism: return 1.62
      }
    }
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
    var compression: Float = 0
    var developing = SIMD4<Float>(0, 0, 1, 0)
    var exposure: Exposure = .fire
    var playBend = SIMD2<Float>.zero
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
    let glass: Glass
    let playLens: SIMD4<Float>
    let developing: SIMD4<Float>
    let playBend: SIMD2<Float>
    let exposure: UInt32
    let labelOpacity: Float
  }

  let device: MTLDevice
  private let queue: MTLCommandQueue
  private let library: MTLLibrary
  private let midtoneLock = NSLock()
  private var midtonePipeline: MTLComputePipelineState?
  private let pipeline: MTLRenderPipelineState
  private let shadowPipeline: MTLRenderPipelineState
  private let blurPipeline: MTLRenderPipelineState
  private let placeholder: Artwork
  private let flow: MTLTexture
  private let foliagePipeline: MTLRenderPipelineState
  private var foliage: [MTLTexture] = []

  init?(source: URL? = nil, pixelFormat: MTLPixelFormat = ShowCarouselRenderer.surfaceFormat) throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
    let library: MTLLibrary
    if let source {
      // Standalone rendering fixtures can use the built library or a source file.
      library = source.pathExtension == "metallib"
        ? try device.makeLibrary(URL: source)
        : try device.makeLibrary(source: String(contentsOf: source, encoding: .utf8), options: nil)
    } else {
      library = try device.makeDefaultLibrary(bundle: .main)
    }
    self.library = library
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
    descriptor.vertexFunction = library.makeFunction(name: "groupShadowVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "groupShadowFragment")
    shadowPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    descriptor.vertexFunction = library.makeFunction(name: "blurVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "blurFragment")
    blurPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    descriptor.vertexFunction = library.makeFunction(name: "leafVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "leafShadow")
    color.pixelFormat = .rgba8Unorm
    color.destinationRGBBlendFactor = .oneMinusSourceColor
    foliagePipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    // Two low-frequency displacement fields for the passing light.
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: 128, height: 128, mipmapped: false)
    desc.storageMode = .shared
    desc.usage = .shaderRead
    guard let flow = device.makeTexture(descriptor: desc) else { return nil }
    let row = desc.width * 2
    var bytes = [UInt8](repeating: 0, count: row * desc.height)
    bytes.withUnsafeMutableBytes { data in
      guard let address = data.baseAddress else { return }
      arc4random_buf(address, data.count)
      // Adjacent noise slices share a texel so a flame can sample its
      // depth with one filtered lookup. See volumeNoise in the shader.
      for y in 0..<desc.height {
        for x in 0..<desc.width {
          let next = ((y + 17) % desc.height) * row + 2 * ((x + 37) % desc.width)
          data[y * row + 2 * x + 1] = data[next]
        }
      }
      flow.replace(region: MTLRegionMake2D(0, 0, desc.width, desc.height), mipmapLevel: 0,
                    withBytes: address, bytesPerRow: row)
    }
    self.flow = flow
    guard let image = Self.bitmap(width: 1, height: 1) else { return nil }
    image.setFillColor(gray: 0.52, alpha: 1)
    image.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
    guard let fallback = Self.upload(image, queue: queue) else { return nil }
    placeholder = Artwork(texture: fallback, accent: [1, 0.96, 0.91, 1])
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

  private static func upload(_ context: CGContext, queue: MTLCommandQueue,
                             midtones: MTLComputePipelineState? = nil, strength: Int = 0) -> MTLTexture? {
    let format: MTLPixelFormat = context.bitsPerPixel == 8 ? .r8Unorm :
      (context.bitsPerComponent == 16 ? .rgba16Float : .rgba8Unorm)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
      width: context.width, height: context.height, mipmapped: true)
    desc.usage = format == .rgba8Unorm ? [.shaderRead, .pixelFormatView] : .shaderRead
    if midtones != nil { desc.usage.insert(.shaderWrite) }
    desc.storageMode = .shared
    guard let bytes = context.data, let texture = queue.device.makeTexture(descriptor: desc),
          let buffer = queue.makeCommandBuffer() else { return nil }
    texture.replace(region: MTLRegionMake2D(0, 0, context.width, context.height), mipmapLevel: 0,
                    withBytes: bytes, bytesPerRow: context.bytesPerRow)
    if let midtones, let encoder = buffer.makeComputeCommandEncoder() {
      var control = SIMD2<Float>(Float(min(strength, 100)), format == .rgba16Float ? 1 : 0)
      encoder.setComputePipelineState(midtones)
      encoder.setTexture(texture, index: 0)
      encoder.setBytes(&control, length: MemoryLayout.size(ofValue: control), index: 0)
      encoder.dispatchThreads(MTLSize(width: context.width, height: context.height, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
      encoder.endEncoding()
    }
    guard let blit = buffer.makeBlitCommandEncoder() else { return nil }
    // Average SDR light in linear space. Sampling the original view keeps
    // the shader's perceptual RGB contract without a second image allocation.
    let mip = format == .rgba8Unorm ? texture.makeTextureView(pixelFormat: .rgba8Unorm_srgb) : nil
    blit.generateMipmaps(for: mip ?? texture)
    blit.endEncoding()
    buffer.commit()
    return texture
  }

  /// Preserve the episode's native shape. Only exceptionally narrow or wide
  /// sources need a crop to fit within the card's supported aspect range.
  func artwork(_ source: CGImage, midtones: Int = 0) -> Artwork? {
    let size = ShowFolderCardMetrics(image: source).size
    let width = Int((size.width * 2.5).rounded()), height = Int((size.height * 2.5).rounded())
    let hdr = source.colorSpace?.isHDR() == true || source.contentHeadroom > 1 ||
      source.bitmapInfo.contains(.floatComponents)
    guard let bitmap = Self.bitmap(width: width, height: height, hdr: hdr) else { return nil }
    let scale = max(CGFloat(width) / CGFloat(source.width), CGFloat(height) / CGFloat(source.height))
    let w = CGFloat(source.width) * scale, h = CGFloat(source.height) * scale
    bitmap.interpolationQuality = .high
    bitmap.draw(source, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
    // Compile on the artwork worker only if a card actually uses the control.
    let correction: MTLComputePipelineState? = midtones > 0 ? midtoneLock.withLock {
      if let midtonePipeline { return midtonePipeline }
      guard let function = library.makeFunction(name: "cardMidtones") else { return nil }
      midtonePipeline = try? device.makeComputePipelineState(function: function)
      return midtonePipeline
    } : nil
    guard let texture = Self.upload(bitmap, queue: queue, midtones: correction, strength: midtones),
          let data = bitmap.data else { return nil }

    // Favor the colored midtones over black mattes and white highlights.
    var tint = SIMD3<Float>(repeating: 0.01)
    var grid = [Swatch](repeating: Swatch(), count: 9)
    // Keep the outer fifth on each side independent of the center. Work
    // from the bitmap we're uploading, including HDR and picture controls.
    func region(_ i: Int, _ span: Int) -> Int {
      i * 5 < span ? 0 : (i * 5 >= 4 * span ? 2 : 1)
    }
    for y in stride(from: 4, to: bitmap.height, by: 10) {
      let base = 3 * region(y, bitmap.height)
      for x in stride(from: 4, to: bitmap.width, by: 10) {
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
        grid[base + region(x, bitmap.width)].sample(rgb, chroma: chroma)
      }
    }
    tint /= tint.max()
    let contrast = max(0.45, 1 - tint.min())
    tint = 1 - (1 - tint) * (0.65 / contrast)
    func row(_ i: Int) -> simd_float3x4 {
      simd_float3x4(grid[i].color, grid[i + 1].color, grid[i + 2].color)
    }
    let edges = Glass(top: row(0), middle: row(3), bottom: row(6))
    return Artwork(texture: texture, accent: SIMD4(tint, 1), glass: edges)
  }

  enum Lettering: CaseIterable {
    case headline, compact, original
  }
  @MainActor var lettering: Lettering = .headline

  /// Only text is rasterized. Metal builds the play prism inside its glass shell.
  @MainActor func labels(for show: ShowFolder, metrics: ShowFolderCardMetrics) -> Labels? {
    guard let mask = Self.labelMask(for: show, metrics: metrics, lettering: lettering) else { return nil }
    return labels(from: mask)
  }

  func labels(from mask: LabelMask) -> Labels? {
    guard let texture = Self.upload(mask.bitmap, queue: queue) else { return nil }
    return Labels(texture: texture, episodeWidth: mask.episodeWidth, subtitleTop: mask.subtitleTop)
  }

  @MainActor static func labelMask(for show: ShowFolder, metrics: ShowFolderCardMetrics,
                                   lettering: Lettering = .headline) -> LabelMask? {
    let size = metrics.size
    // A 4x single-channel mask costs the same as the previous 2x RGBA
    // texture and preserves small counters when the card tilts on Retina.
    guard let bitmap = CGContext(data: nil, width: Int(size.width * 4), height: Int(size.height * 4),
                                 bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
    bitmap.scaleBy(x: 4, y: 4)
    bitmap.setShouldSmoothFonts(false)
    bitmap.setShouldAntialias(true)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
    let inset = metrics.inset
    let contentWidth = size.width - inset * 2
    let narrow = size.width < 150
    let caption = show.episodeCaption
    let subtitle = caption.title as NSString
    let subtitleFont = NSFont.systemFont(ofSize: narrow ? 10.5 : 11.5,
                                         weight: lettering == .original ? .regular : .medium)
    let hasSubtitle = subtitle.length > 0
    let bottom: CGFloat = hasSubtitle ? (lettering == .headline ? 28 : 26) : 16
    let title = show.primaryTitle as NSString
    let weight: NSFont.Weight = lettering == .compact ? .semibold : .bold
    let tracking: CGFloat = lettering == .headline ? -0.38 : 0
    var font: NSFont
    switch lettering {
    case .headline: font = .systemFont(ofSize: narrow ? 16 : 19.5, weight: weight)
    case .compact: font = .systemFont(ofSize: narrow ? 13.5 : 15, weight: weight)
    case .original:
      font = NSFontManager.shared.convert(.preferredFont(forTextStyle: .title2), toHaveTrait: .boldFontMask)
    }
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    if lettering == .original && title.size(withAttributes: [.font: font]).width > contentWidth {
      font = .systemFont(ofSize: narrow ? 14 : 16, weight: .bold)
    }
    while true {
      let attributes: [NSAttributedString.Key: Any] = [.font: font, .kern: tracking,
                                                       .foregroundColor: NSColor.white, .paragraphStyle: style]
      let lineHeight = ceil(font.ascender - font.descender + font.leading)
      let top: CGFloat = caption.number.isEmpty ? 12 : 36
      let room = max(1, Int((size.height - bottom - top) / lineHeight))
      let limit = min(narrow ? 5 : 2, room)
      let text = NSAttributedString(string: show.primaryTitle, attributes: attributes)
      let setter = CTTypesetterCreateWithAttributedString(text)
      var lines: [NSString] = []
      var start = 0
      while start < title.length, lines.count < limit {
        let length = CTTypesetterSuggestLineBreak(setter, start, contentWidth)
        guard length > 0 else { break }
        let line = title.substring(with: NSRange(location: start, length: length))
        lines.append(line.trimmingCharacters(in: .whitespaces) as NSString)
        start += length
      }
      if font.pointSize > 12 && (start < title.length || (lines.count > 1 && !narrow && font.pointSize > 16)) {
        font = .systemFont(ofSize: max(12, font.pointSize - 1), weight: weight)
        continue
      }
      if start < title.length, let last = lines.popLast() {
        lines.append((String(last) + " " + title.substring(from: start)) as NSString)
      }
      for (row, line) in lines.reversed().enumerated() {
        line.draw(in: CGRect(x: inset, y: bottom + CGFloat(row) * lineHeight,
                             width: contentWidth, height: lineHeight + 2), withAttributes: attributes)
      }
      break
    }

    if hasSubtitle {
      subtitle.draw(in: CGRect(x: inset, y: 13, width: contentWidth, height: 16),
                    withAttributes: [.font: subtitleFont, .foregroundColor: NSColor.white, .paragraphStyle: style])
    }
    let episode = caption.number as NSString
    let episodeFont = NSFont.monospacedDigitSystemFont(ofSize: narrow ? 10 : 10.5, weight: .semibold)
    var episodeWidth: CGFloat = 0
    if episode.length > 0 {
      episodeWidth = min(contentWidth, ceil(episode.size(withAttributes: [.font: episodeFont]).width) + 14)
      style.alignment = .center
      episode.draw(in: CGRect(x: size.width - min(16, inset) - episodeWidth + 5, y: size.height - 30,
                              width: episodeWidth - 10, height: 14),
                   withAttributes: [.font: episodeFont, .foregroundColor: NSColor.white, .paragraphStyle: style])
    }
    return LabelMask(bitmap: bitmap, episodeWidth: Float(episodeWidth),
                     subtitleTop: hasSubtitle ? Float(size.height - 29) : 0)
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
  func releaseBlurSurfaces() {
    scratch = nil
    foliage.removeAll()
  }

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

  // Keep the two shadow depths, transmitted sunlight and edge light
  // separate. Only a visible canopy needs this reusable pass.
  private func leafShadows(_ draw: Draw, slot: Int, buffer: MTLCommandBuffer) -> MTLTexture? {
    if slot == foliage.count {
      let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
        width: 512, height: 320, mipmapped: false)
      desc.storageMode = .private
      desc.usage = [.renderTarget, .shaderRead]
      guard let map = device.makeTexture(descriptor: desc) else { return nil }
      foliage.append(map)
    }
    let map = foliage[slot]
    guard let pass = encoder(buffer, target: map) else { return nil }
    var light = draw.developing
    let size = draw.pose.metrics.dimensions
    light.w = size.x / size.y
    pass.setRenderPipelineState(foliagePipeline)
    pass.setVertexBytes(&light, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
    // Eight boughs, six twigs per bough, two stems and eight leaves per twig.
    pass.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 8 * 6 * 10)
    pass.endEncoding()
    return map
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

  /// Cast one continuous shadow into the gaps. Fade a departing card's
  /// contribution toward the group center before it leaves the draw list.
  private func shadow(_ draws: [Draw], size: CGSize, in encoder: MTLRenderCommandEncoder) {
    var center = SIMD2<Float>.zero
    var weight: Float = 0, opacity: Float = 0
    for draw in draws {
      let p = draw.pose, c = p.projection.columns.2
      center += SIMD2(c.x, c.y) * (p.alpha / c.z)
      weight += p.alpha
      opacity = max(opacity, p.alpha)
    }
    guard weight > 0, opacity > 0 else { return }
    center /= weight
    var low = center, high = center
    for draw in draws {
      let frame = draw.pose.frame
      let amount = draw.pose.alpha / opacity
      let a = SIMD2(Float(frame.minX), Float(frame.minY))
      let b = SIMD2(Float(frame.maxX), Float(frame.maxY))
      low = simd_min(low, center + (a - center) * amount)
      high = simd_max(high, center + (b - center) * amount)
    }
    // Leave the soft perimeter inside the existing transparent window padding.
    let view = SIMD2(Float(size.width), Float(size.height))
    low = simd_max(.zero, low - SIMD2(26, 18))
    high = simd_min(view, high + SIMD2(26, 42))
    var bounds = SIMD4(low.x / view.x, low.y / view.y, high.x / view.x, high.y / view.y)
    encoder.setRenderPipelineState(shadowPipeline)
    encoder.setVertexBytes(&bounds, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
    encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.size, index: 0)
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
  }

  /// The caller presents the drawable only after every visible card has been
  /// encoded. No readback or GPU waits on the window's display link.
  func encode(_ draws: [Draw], size: CGSize, into target: MTLTexture,
              backdrop: Bool = false, headroom: Float = 1, videoWhite: VideoWhite = VideoWhite()) -> MTLCommandBuffer? {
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
    var branches: [Int: MTLTexture] = [:]
    for (index, draw) in draws.enumerated() where draw.exposure == .canopy && draw.developing.z < 1 {
      guard let map = leafShadows(draw, slot: branches.count, buffer: buffer) else { return nil }
      branches[index] = map
    }
    func paint(_ index: Int, in encoder: MTLRenderCommandEncoder) {
      let draw = draws[index]
      encoder.setRenderPipelineState(pipeline)
      let p = draw.pose
      let image = draw.image ?? placeholder
      let previous = draw.previous ?? placeholder
      var accent = previous.accent + (image.accent - previous.accent) * draw.blend
      accent.w = backdrop ? 1 : 0
      let play = draw.play * p.playVisibility
      var sphere = play > 0 ? p.playLens(play) : SIMD4<Float>.zero
      sphere.z *= 1 - 0.115 * draw.compression
      var uniforms = Uniforms(
        projection: p.projection,
        viewport: SIMD4(Float(size.width), Float(size.height), p.alpha, p.blur),
        layers: SIMD4(p.parallax.x, p.parallax.y, p.light.x, p.light.y),
        progress: draw.progress,
        lighting: SIMD4(p.cast.x, p.cast.y, p.radiance * (1 - 0.92 * p.depth), 0.16 * (1 - 0.46 * p.depth)),
        surface: SIMD4(draw.blend, draw.labels.episodeWidth, draw.labels.subtitleTop, p.glint),
        tint: accent, geometry: p.metrics.dimensions,
        display: SIMD4(range, image.texture.pixelFormat == .rgba16Float ? 1 : 0,
                       previous.texture.pixelFormat == .rgba16Float ? 1 : 0,
                       draw.image == nil ? 1 : videoWhite.scale(forHDR: image.texture.pixelFormat == .rgba16Float)),
        light: draw.light,
        glass: previous.glass.toward(image.glass, by: draw.blend),
        playLens: sphere, developing: draw.developing, playBend: draw.playBend,
        exposure: draw.exposure.rawValue, labelOpacity: p.labelOpacity)
      encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
      encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
      encoder.setFragmentTexture(image.texture, index: 0)
      encoder.setFragmentTexture(previous.texture, index: 1)
      encoder.setFragmentTexture(draw.labels.texture, index: 2)
      encoder.setFragmentTexture(flow, index: 3)
      encoder.setFragmentTexture(branches[index] ?? flow, index: 4)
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
        paint(index, in: first)
      }
      first.endEncoding()
      guard let second = encoder(buffer, target: horizontal) else { return nil }
      for case let tile? in tiles { blur(tile, source: raw, vertical: false, in: second) }
      second.endEncoding()
      softened = horizontal
    }

    // Fold the vertical blur into the normal back-to-front compositing pass.
    guard let final = encoder(buffer, target: target) else { return nil }
    shadow(draws, size: size, in: final)
    for index in draws.indices {
      if let tile = tiles[index], let softened {
        blur(tile, source: softened, vertical: true, in: final)
      } else {
        final.setViewport(viewport)
        paint(index, in: final)
      }
    }
    final.endEncoding()
    return buffer
  }
}
