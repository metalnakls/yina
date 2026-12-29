import Cocoa
import Metal
import QuartzCore
import simd

struct PreviewError: LocalizedError {
  let errorDescription: String?
  init(_ text: String) { errorDescription = text }
}

// Solely the preview renderer calls these two selectors, on mpv's render queue.
// The original pass is still available for A/B and every unsupported overlay.
final class CaptionLayer: CAMetalLayer, @unchecked Sendable {
  var light: Light?
  var probe: FrameProbe?
  var firstPresentation: (() -> Void)?
  var renderQueue: DispatchQueue?
  private weak var pending: CAMetalDrawable?

  override func nextDrawable() -> CAMetalDrawable? {
    let drawable = super.nextDrawable()
    if firstPresentation != nil { pending = drawable }
    return drawable
  }

  @objc(drawCaption:destination:coverage:parts:count:)
  func drawCaption(_ command: MTLCommandBuffer, destination: MTLTexture, coverage: MTLTexture,
                   parts: UnsafeRawPointer, count: Int32) -> Bool {
    probe?.sawText = true
    return light?.draw(command, destination, coverage, parts, Int(count)) == true
  }

  @objc(willPresent:texture:)
  func willPresent(_ cmd: MTLCommandBuffer, texture: MTLTexture) {
    guard let light else { return }
    if firstPresentation != nil, light.overlays > 0, let pending, let renderQueue {
      pending.addPresentedHandler { [weak self] presented in
        guard presented.presentedTime > 0 else { return }
        renderQueue.async { [weak self] in
          guard let report = self?.firstPresentation else { return }
          self?.firstPresentation = nil
          DispatchQueue.main.async { report() }
        }
      }
    }
    if light.overlays > 0 { probe?.readMeterIfNeeded(cmd,light) }
    probe?.present(cmd, texture, adapted: light.overlays > 0)
    light.didPresent()
  }

}

private struct Settings {
  var target: SIMD2<Float>
  var dt, limit: Float
  var clear, paused, parts: UInt32
  var origin, scale: SIMD2<Float>
}

final class Light {
  static let columns = 16, rows = 4
  static let fieldBytes = columns * rows * MemoryLayout<SIMD4<Float>>.stride
  private let settle: MTLComputePipelineState
  private var shapes: [MTLPixelFormat: MTLRenderPipelineState] = [:]
  private let fields: [MTLBuffer]
  private var last = CACurrentMediaTime()
  private var active = 0
  private(set) var overlays = 0
  var paused = false
  var needsPausedSample: Bool { paused && adaptive }
  var headroom: Float = 1
  static func ceiling(_ room:Float) -> Float { min(1000,203*max(1,room)) }
  var adaptive = true { didSet { if oldValue != adaptive { reset() } } }

  init(_ device: MTLDevice) throws {
    guard let url = Bundle.main.url(forResource:"Exposure", withExtension:"metal") else {
      throw PreviewError("Missing subtitle shader")
    }
    let options = MTLCompileOptions()
    options.preprocessorMacros = ["COLUMNS":Self.columns as NSNumber, "ROWS":Self.rows as NSNumber]
    let library = try device.makeLibrary(source: String(contentsOf:url, encoding:.utf8), options:options)
    settle = try device.makeComputePipelineState(function: library.makeFunction(name:"settle")!)
    for format: MTLPixelFormat in [.bgra8Unorm, .bgra10_xr] {
      let pipeline = MTLRenderPipelineDescriptor()
      pipeline.colorAttachments[0].pixelFormat = format
      pipeline.vertexFunction = library.makeFunction(name:"shape")
      pipeline.fragmentFunction = library.makeFunction(name:"illuminate")
      shapes[format] = try device.makeRenderPipelineState(descriptor:pipeline)
    }
    // One short GPU-only light history per simultaneous text track.
    fields = (0..<2).map { _ in device.makeBuffer(length:Self.fieldBytes, options:.storageModePrivate)! }
    precondition(MemoryLayout<Settings>.stride == 48 && Self.columns * Self.rows <= 256)
  }

  func reset() { active = 0 }

  func draw(_ command: MTLCommandBuffer, _ target: MTLTexture, _ atlas: MTLTexture,
            _ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
    guard adaptive, !target.isFramebufferOnly, overlays < fields.count, let pipeline = shapes[target.pixelFormat],
          count > 0, count <= 80 else { return false }
    // Fit the field to the visible libass quads. No video pixels cross to the CPU.
    var low = SIMD2<Float>(repeating:.infinity), high = -low
    for i in 0..<count {
      let part = bytes.advanced(by:48*i)
      guard part.load(fromByteOffset:44,as:Float.self) > 0 else { continue }
      let rect = part.loadUnaligned(fromByteOffset:16,as:SIMD4<Float>.self)
      low = simd_min(low,SIMD2(rect.x,rect.y))
      high = simd_max(high,SIMD2(rect.z,rect.w))
    }
    guard high.x > low.x, high.y > low.y else { return false }
    let dt = Float(CACurrentMediaTime() - last)
    let pq = target.pixelFormat == .bgra10_xr
    var settings = Settings(target: SIMD2(Float(target.width),Float(target.height)),
                            dt:min(0.08,max(0,dt)),limit:pq ? Self.ceiling(headroom) : 1,
                            clear:overlays >= active || dt > 0.4 ? 1 : 0, paused:paused ? 1 : 0,
                            parts:UInt32(count),origin:low,
                            scale:SIMD2(Float(Self.columns),Float(Self.rows))/(high-low))
    let field = fields[overlays]
    let size = MemoryLayout<Settings>.stride
    guard let compute = command.makeComputeCommandEncoder() else { return false }
    compute.setComputePipelineState(settle)
    compute.setBuffer(field, offset:0,index:0)
    compute.setBytes(&settings,length:size,index:1)
    compute.setBytes(bytes,length:48*count,index:2)
    compute.setTexture(atlas,index:0)
    compute.setTexture(target,index:1)
    compute.dispatchThreadgroups(MTLSize(width:1,height:1,depth:1),
                                 threadsPerThreadgroup:MTLSize(width:256,height:1,depth:1))
    compute.endEncoding()

    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .load
    pass.colorAttachments[0].storeAction = .store
    guard let enc = command.makeRenderCommandEncoder(descriptor:pass) else { return false }
    enc.setRenderPipelineState(pipeline)
    enc.setVertexBytes(bytes,length:48*count,index:0)
    enc.setVertexBytes(&settings,length:size,index:1)
    enc.setFragmentTexture(atlas,index:0)
    enc.setFragmentBuffer(field,offset:0,index:0)
    enc.drawPrimitives(type:.triangleStrip,vertexStart:0,vertexCount:4,instanceCount:count)
    enc.endEncoding()
    overlays += 1
    return true
  }

  func didPresent() {
    active = overlays
    overlays = 0
    last = CACurrentMediaTime()
  }

  // Test-only. Sample the meter after timing, never during normal playback.
  func readField(_ command: MTLCommandBuffer, into result: MTLBuffer) {
    guard let blit = command.makeBlitCommandEncoder() else { return }
    blit.copy(from:fields[0],sourceOffset:0,to:result,destinationOffset:0,size:Self.fieldBytes)
    blit.endEncoding()
  }
}
