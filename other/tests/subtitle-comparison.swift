// Offscreen comparison only. Built by subtitle-style-smoke.py --compare DIRECTORY.
import AppKit
import Metal
import QuartzCore
import CryptoKit

private let captions = ["Look at the water.", "Смотри на воду."]
private typealias RGB = SIMD3<Float>

/// Keep both columns in the target's code space. Only the final presentation sheet packs to 16 bits.
private struct Band {
  let width, height: Int
  var pixels: [RGB]
  var background: RGB { pixels[width / 2] }

  init(width: Int, height: Int, color: RGB = .zero) {
    self.width = width
    self.height = height
    pixels = [RGB](repeating: color, count: width * height)
  }

  mutating func paint(_ mask: [UInt8], color: RGB, alpha: Float = 1) {
    for i in pixels.indices where mask[i] != 0 {
      pixels[i] += (color - pixels[i]) * (Float(mask[i]) / 255 * alpha)
    }
  }

  // Measure the spread of the ink in the central crop, ignoring single-code dithering.
  func bounds() -> CGRect {
    let base = background
    var left = width, right = 0, top = height, bottom = 0
    for i in pixels.indices {
      let d = pixels[i] - base
      if max(abs(d.x), abs(d.y), abs(d.z)) < 0.005 { continue }
      let x = i % width, y = i / width
      left = min(left, x); right = max(right, x)
      top = min(top, y); bottom = max(bottom, y)
    }
    precondition(right > left && left > 0 && right + 1 < width && top > 0 && bottom + 1 < height,
                 "Missing or clipped caption: \(left) \(right) \(top) \(bottom) on \(width) × \(height)")
    return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
  }

  var peak: Float { pixels.lazy.map(\.y).max()! }

  // The share of partially covered pixels only describes white type without a border.
  func edges(white: Float) -> Double {
    let dark = background.y
    var partial = 0, total = 0
    for pixel in pixels {
      let amount = (pixel.y - dark) / (white - dark)
      if amount > 0.1 { total += 1; if amount < 0.9 { partial += 1 } }
    }
    return 100 * Double(partial) / Double(max(1, total))
  }
}

private func pqNits(_ code: Float) -> Double {
  let x = pow(max(0, Double(code)), 32 / 2523)
  return 10000 * pow(max(0, x - 3424 / 4096) / ((2413 - 2392 * x) / 128), 16384 / 2610)
}

private final class CaptureLayer: CAMetalLayer, @unchecked Sendable {
  var texture: MTLTexture?
  override func nextDrawable() -> CAMetalDrawable? {
    let drawable = super.nextDrawable()
    texture = drawable?.texture
    return drawable
  }
}

private final class MetalCaptions {
  let probe = StyleProbe()
  let layer = CaptureLayer()
  let hdr: Bool
  let scale: Int
  let queue: MTLCommandQueue

  init(hdr: Bool, scale: Int) {
    self.hdr = hdr
    self.scale = scale
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
      fatalError("A Metal device is required")
    }
    self.queue = queue
    layer.device = device
    layer.maximumDrawableCount = 3
    layer.drawableSize = CGSize(width: 1280 * scale, height: 720 * scale)
    let mpv = probe.mpv
    SubtitleStyles.apply(.bitchy)
    probe.readStyle()
    let output = ["config": "no", "load-scripts": "no", "vo": "libmpv", "ao": "null",
                  "hwdec": "no", "pause": "yes", "sub-auto": "no", "osd-level": "0",
                  "target-trc": hdr ? "pq" : "srgb", "target-prim": hdr ? "bt.2020" : "bt.709",
                  "target-peak": "auto", "tone-mapping": hdr ? "clip" : "auto", "inverse-tone-mapping": "no",
                  "sub-scale-by-window": "yes", "sub-scale-with-window": "no", "sub-use-margins": "no",
                  "sub-pos": "85", "sub-margin-y": "22", "sub-margin-x": "0"]
    for (key, value) in probe.options.merging(output, uniquingKeysWith: { $1 }) {
      precondition(mpv_set_option_string(mpv, key, value) >= 0, key)
    }
    precondition(mpv_initialize(mpv) >= 0)
    var metal = mpv_metal_init_params(layer: Unmanaged.passUnretained(layer).toOpaque(),
                                      metal_device: Unmanaged.passUnretained(device as AnyObject).toOpaque())
    "metal".withCString { api in
      withUnsafeMutablePointer(to: &metal) { ptr in
        var params = [mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: api)),
                      mpv_render_param(type: MPV_RENDER_PARAM_METAL_INIT_PARAMS, data: ptr), mpv_render_param()]
        precondition(mpv_render_context_create(&probe.render, mpv, &params) >= 0)
      }
    }
    layer.framebufferOnly = false
    probe.command(["loadfile", Utility.cacheURL.appendingPathComponent(hdr ? "hdr.mkv" : "sdr.mkv").path])
    let deadline = Date().addingTimeInterval(10)
    while true {
      let event = mpv_wait_event(mpv, 0.005).pointee.event_id
      if event == MPV_EVENT_PLAYBACK_RESTART { break }
      precondition(event != MPV_EVENT_END_FILE && Date() < deadline, "Could not decode the calibration frame")
      if mpv_render_context_update(probe.render) != 0 { draw() }
    }
    let transfer = mpv_get_property_string(mpv, "video-params/gamma")!
    defer { mpv_free(transfer) }
    precondition((String(cString: transfer) == "pq") == hdr, "Frame transfer: \(String(cString: transfer))")
    probe.command(["sub-add", Utility.cacheURL.appendingPathComponent("caption.srt").path, "select"])
    Thread.sleep(forTimeInterval: 0.05)
  }

  private func draw() {
    autoreleasepool {
      var block: Int32 = 0
      withUnsafeMutablePointer(to: &block) { ptr in
        var params = [mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: ptr),
                      mpv_render_param()]
        precondition(mpv_render_context_render(probe.render, &params) >= 0)
      }
    }
  }

  /// The swapchain waits for the frame two submissions back. Retain its texture only.
  func capture(_ style: SubtitleStyleID, blur: Float?, bright: Bool) -> Band {
    SubtitleStyles.apply(style)
    if let blur { Preference.set(blur, for: .subBlur) }
    probe.readStyle()
    for (key, value) in probe.options { probe.set(key, value) }
    let position = bright ? 40 : 85
    probe.set("sub-pos", String(position))
    for _ in 0..<3 { _ = mpv_render_context_update(probe.render); draw() }
    let texture = layer.texture!
    for _ in 0..<2 { _ = mpv_render_context_update(probe.render); draw() }
    precondition(texture.width == 1280 * scale && texture.height == 720 * scale)
    precondition(texture.pixelFormat == (hdr ? .bgra10_xr : .bgra8Unorm), "\(texture.pixelFormat)")
    let w = (style == .bitchy ? 344 : 468) * scale
    let h = (style == .bitchy ? 118 : 148) * scale
    let bpp = hdr ? 8 : 4
    let stride = (w * bpp + 255) & ~255
    let buffer = layer.device!.makeBuffer(length: h * stride, options: .storageModeShared)!
    let cmd = queue.makeCommandBuffer()!
    let blit = cmd.makeBlitCommandEncoder()!
    // SRT margins are whole script units at 288 lines before scaling into the viewport.
    let margin = floor(22.0 * 288 / 720) * 720 / 288
    let bottom = (720 - margin) * Double(position) / 100
    let center = Int(((bottom - Double(Preference.float(for: .subTextSize))) * Double(scale)).rounded())
    blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
              sourceOrigin: MTLOrigin(x: (texture.width - w) / 2, y: center - h / 2, z: 0),
              sourceSize: MTLSize(width: w, height: h, depth: 1), to: buffer, destinationOffset: 0,
              destinationBytesPerRow: stride, destinationBytesPerImage: h * stride)
    blit.endEncoding()
    cmd.commit()
    cmd.waitUntilCompleted()
    precondition(cmd.status == .completed, "\(String(describing: cmd.error))")
    var result = Band(width: w, height: h)
    for y in 0..<h {
      let bytes = buffer.contents().advanced(by: y * stride)
      let p8 = bytes.assumingMemoryBound(to: UInt8.self), p16 = bytes.assumingMemoryBound(to: UInt16.self)
      for x in 0..<w {
        func channel(_ index: Int) -> Float {
          hdr ? (Float(p16[4*x + index] >> 6) - 384) / 510 : Float(p8[4*x + index]) / 255
        }
        result.pixels[y*w + x] = RGB(channel(2), channel(1), channel(0))
      }
    }
    return result
  }
}

/// Match libass's size unit (Windows ascender + descender) before shaping with Core Text.
/// Never stretch a finished glyph or use a screenshot as the Core Text column.
private struct NativeCaptions {
  let lines: [CTLine]
  let lineHeight, descent: CGFloat
  let scale: CGFloat
  let hdr: Bool
  let w, h: Int

  init(like video: Band, scale: Int, hdr: Bool) {
    w = video.width
    h = video.height
    self.scale = CGFloat(scale)
    self.hdr = hdr
    let height = CGFloat(Preference.float(for: .subTextSize)) * CGFloat(scale)
    lineHeight = height
    let face = SubtitleStyles.Preview.current().font
    let table = CTFontCopyTable(face as CTFont, 0x4F532F32, [])! as Data
    func word(_ offset: Int) -> CGFloat { CGFloat(Int(table[offset]) * 256 + Int(table[offset+1])) }
    let up = word(74), down = word(76)
    let size = height * CGFloat(CTFontGetUnitsPerEm(face)) / (up + down)
    descent = height * down / (up + down)
    let font = CTFontCreateWithName(face.fontName as CFString, size, nil)
    lines = captions.map { text in
      let string = NSAttributedString(string: text, attributes: [
        .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
      ])
      let line = CTLineCreateWithAttributedString(string)
      for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        let actual = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
        precondition(CTFontCopyPostScriptName(actual) as String == face.fontName, "Font fallback for \(text)")
      }
      return line
    }
  }

  func mask(outline: CGFloat = 0, shift: CGFloat = 0, boxed: Bool = false) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: w * h)
    bytes.withUnsafeMutableBytes { ptr in
      let c = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
      c.setAllowsAntialiasing(true)
      c.setShouldAntialias(true)
      c.setShouldSmoothFonts(false)
      c.setShouldSubpixelPositionFonts(true)
      c.setShouldSubpixelQuantizeFonts(false)
      c.setFillColor(gray: 1, alpha: 1)
      c.setStrokeColor(gray: 1, alpha: 1)
      c.setLineWidth(outline * 2)
      c.setLineJoin(.round)
      c.setTextDrawingMode(outline > 0 ? .fillStroke : .fill)
      for (i, line) in lines.enumerated() {
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let x = (CGFloat(w) - width) / 2 + shift
        let y = CGFloat(h) / 2 - CGFloat(i) * lineHeight - shift
        if boxed {
          c.fill(CGRect(x: x, y: y, width: width, height: lineHeight).insetBy(dx: -outline, dy: -outline))
        } else {
          c.textPosition = CGPoint(x: x, y: y + descent)
          CTLineDraw(line, c)
        }
      }
    }
    return bytes
  }

  // SRT conversion uses PlayResY 288. Match libass's nominal Gaussian width on the mask.
  func soften(_ data: [UInt8]) -> [UInt8] {
    let sigma = Double(Preference.float(for: .subBlur)) * 720 / 288 * Double(scale) * 2 / sqrt(log(256))
    guard sigma > 0 else { return data }
    let radius = Int(ceil(3 * sigma))
    let kernel = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
    let sum = kernel.reduce(0, +)
    var source = data, dest = data
    for step in [1, w] {
      for index in radius * w ..< (h - radius) * w {
        var value = 0.0
        for i in -radius...radius { value += Double(source[index + i*step]) * kernel[i + radius] }
        dest[index] = UInt8((value / sum).rounded())
      }
      swap(&source, &dest)
    }
    return source
  }

  func render(background: RGB) -> Band {
    var result = Band(width: w, height: h, color: background)
    let style = SubtitleStyles.Preview.current()
    let outline = style.outlineSize * scale
    let offset = style.shadowSize * scale
    func color(_ c: NSColor) -> RGB {
      let space = CGColorSpace(name: hdr ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB)!
      let components = c.cgColor.converted(to: space, intent: .relativeColorimetric, options: nil)!.components!
      return RGB(Float(components[0]), Float(components[1]), Float(components[2]))
    }
    if offset > 0 && style.shadowColor.alphaComponent > 0 {
      result.paint(soften(mask(outline: outline, shift: offset)), color: color(style.shadowColor),
                   alpha: Float(style.shadowColor.alphaComponent))
    }
    if outline > 0 || style.isBox {
      result.paint(soften(mask(outline: outline, boxed: style.isBox)), color: color(style.outlineColor))
    }
    result.paint(outline > 0 ? mask() : soften(mask()), color: color(style.textColor))
    return result
  }
}

private struct Pair {
  let label: String
  let mpv, native: Band
}

private func sheet(_ rows: [Pair], scale: Int, hdr: Bool, url: URL) {
  let tileWidth = rows[0].mpv.width, tileHeight = rows[0].mpv.height
  let margin = 12 * scale, gap = 4 * scale, header = 38 * scale, labelHeight = 26 * scale
  let w = tileWidth * 2 + gap + 2 * margin, h = header + (labelHeight + tileHeight) * rows.count + margin
  let space = CGColorSpace(name: hdr ? CGColorSpace.itur_2100_PQ : CGColorSpace.sRGB)!
  let format = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
  let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 16, bytesPerRow: 0,
                    space: space, bitmapInfo: format)!
  c.setFillColor(NSColor(srgbRed: 0.052, green: 0.054, blue: 0.060, alpha: 1).cgColor)
  c.fill(CGRect(x: 0, y: 0, width: w, height: h))
  func label(_ title: String, center: CGFloat, top: Int, small: Bool = false) {
    let f = NSFont.systemFont(ofSize: CGFloat((small ? 12 : 17) * scale), weight: small ? .medium : .semibold)
    let text = NSAttributedString(string: title, attributes: [
      .font: f, .foregroundColor: NSColor(srgbRed: small ? 0.67 : 0.96, green: small ? 0.69 : 0.96,
                                         blue: small ? 0.73 : 0.96, alpha: 1)])
    let line = CTLineCreateWithAttributedString(text)
    c.textPosition = CGPoint(x: (center - CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) / 2).rounded(),
                             y: CGFloat(h - top))
    CTLineDraw(line, c)
  }
  let x = [margin, margin + tileWidth + gap]
  for column in 0...1 {
    label(column == 0 ? "mpv" : "Core Text", center: CGFloat(x[column] + tileWidth / 2), top: 26 * scale)
  }
  for (i, pair) in rows.enumerated() {
    let top = header + i * (labelHeight + tileHeight)
    label(pair.label, center: CGFloat(w / 2), top: top + 17 * scale, small: true)
    for (column, tile) in [pair.mpv, pair.native].enumerated() {
      // Copy native pixels into the sheet without a color conversion or a resize.
      for row in 0..<tile.height {
        let address = c.data!.advanced(by: (top + labelHeight + row) * c.bytesPerRow + x[column] * 8)
        let line = address.assumingMemoryBound(to: UInt16.self)
        for j in 0..<tile.width {
          let rgb = tile.pixels[row * tile.width + j]
          for k in 0..<3 { line[4*j+k] = UInt16((max(0, min(1, rgb[k])) * 65535).rounded()) }
          line[4*j+3] = 65535
        }
      }
    }
  }
  let dst = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
  CGImageDestinationAddImage(dst, c.makeImage()!, nil)
  precondition(CGImageDestinationFinalize(dst))
}

@MainActor func compareSubtitles(in output: URL) async throws {
  // The local merge can be registered directly in a test process without installing or copying it.
  if let index = CommandLine.arguments.firstIndex(of: "--font") {
    let face = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    CTFontManagerRegisterFontsForURL(face as CFURL, .process, nil)
  }
  let active = await SubtitleGaramond.activate()
  precondition(active, "Use --font with the merged face or pass --download")
  let font = NSFont(name: SubtitleGaramond.name, size: 42)!
  let file = CTFontCopyAttribute(font, kCTFontURLAttribute) as! URL
  let digest = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
  precondition(digest == "c594b55d5675c7b847b70a6c62973dacfd2ea25ece619fc6e16a4fbb71a971de")
  try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
  let srt = "1\n00:00:00,000 --> 00:00:02,000\n" + captions.joined(separator: "\n") + "\n"
  try srt.write(to: Utility.cacheURL.appendingPathComponent("caption.srt"), atomically: true, encoding: .utf8)
  for hdr in [false, true] {
    for scale in [2, 1] {
      autoreleasepool {
        let engine = MetalCaptions(hdr: hdr, scale: scale)
        let suffix = (hdr ? "-HDR" : "") + (scale == 1 ? "-1x" : "") + ".png"
        func render(_ style: SubtitleStyleID, _ label: String, blur: Float? = nil, bright: Bool = false) -> Pair {
          let mpv = engine.capture(style, blur: blur, bright: bright)
          if hdr {
            let nits = pqNits(mpv.background.y)
            precondition((bright ? 170...190 : 1.8...2.2).contains(nits), "Wrong PQ field at \(nits) nits")
          }
          let ct = NativeCaptions(like: mpv, scale: scale, hdr: hdr).render(background: mpv.background)
          let m = mpv.bounds(), n = ct.bounds()
          let white = hdr ? Float(0.58069) : 1
          print(hdr ? "PQ" : "SDR", "\(scale)×", label, "\(Int(m.width))×\(Int(m.height)) vs \(Int(n.width))×\(Int(n.height))",
                String(format: "background %.3f peak %.3f / %.3f", mpv.background.y, mpv.peak, ct.peak),
                hdr ? String(format: "nits %.1f → %.1f / %.1f", pqNits(mpv.background.y), pqNits(mpv.peak), pqNits(ct.peak)) : "",
                style == .bitchy && !bright ? String(format: "partial %.1f%% / %.1f%%", mpv.edges(white: white), ct.edges(white: white)) : "")
          return Pair(label: label, mpv: mpv, native: ct)
        }
        let blur = SubtitleStyles.profile(for: .bitchy)!.blur!
        let house = [render(.bitchy, "Garamond   ·   \(blur) blur"),
                     render(.bitchy, "Garamond   ·   \(blur / 2) blur", blur: blur / 2),
                     render(.bitchy, "Garamond   ·   no blur", blur: 0),
                     render(.bitchy, "Garamond   ·   \(blur) blur on light", bright: true)]
        sheet(house, scale: scale, hdr: hdr, url: output.appendingPathComponent("Garamond" + suffix))
        let styles = [render(.classicYellow, "Classic Yellow"), render(.whiteOnBlack, "White on Black"),
                      render(.netflix, "Netflix"), render(.beefy, "Beefy")]
        sheet(styles, scale: scale, hdr: hdr, url: output.appendingPathComponent("Styles" + suffix))
        fflush(stdout)
      }
    }
  }
}
