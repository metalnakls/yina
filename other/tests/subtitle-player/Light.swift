import Cocoa
import Metal
import QuartzCore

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
    if let report = firstPresentation, light.overlays > 0, let pending {
      firstPresentation = nil
      pending.addPresentedHandler { presented in
        if presented.presentedTime > 0 { DispatchQueue.main.async { report() } }
      }
    }
    probe?.present(cmd, texture, adapted: light.overlays > 0)
    light.didPresent()
  }
}

private struct Settings {
  var target: SIMD2<Float>
  var left, width, dt, radius, boost: Float
  var clear: UInt32
  var origin, extent: SIMD2<Float>
  var parts: UInt32
}

final class Light {
  private let settle: MTLComputePipelineState
  private var shapes: [MTLPixelFormat: MTLRenderPipelineState] = [:]
  private let fields: [MTLBuffer]
  private let wash: MTLTexture
  private var last = CACurrentMediaTime()
  private var active = 0
  private(set) var overlays = 0
  var headroom: Float = 1
  var adaptive = true { didSet { if oldValue != adaptive { reset() } } }

  init(_ device: MTLDevice) throws {
    guard let url = Bundle.main.url(forResource:"Exposure", withExtension:"metal") else {
      throw PreviewError("Missing subtitle shader")
    }
    let library = try device.makeLibrary(source: String(contentsOf:url, encoding:.utf8), options:nil)
    settle = try device.makeComputePipelineState(function: library.makeFunction(name:"prepare")!)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm, width:512, height:192,
                                                        mipmapped:false)
    desc.storageMode = .private
    desc.usage = [.shaderRead, .shaderWrite]
    guard let field = device.makeTexture(descriptor:desc) else { throw PreviewError("Light field unavailable") }
    wash = field
    guard settle.threadExecutionWidth == 32 else { throw PreviewError("This preview needs Apple silicon.") }
    for format: MTLPixelFormat in [.bgra8Unorm, .bgra10_xr] {
      let pipeline = MTLRenderPipelineDescriptor()
      pipeline.colorAttachments[0].pixelFormat = format
      pipeline.vertexFunction = library.makeFunction(name:"shape")
      pipeline.fragmentFunction = library.makeFunction(name:"illuminate")
      shapes[format] = try device.makeRenderPipelineState(descriptor:pipeline)
    }
    // One short GPU-only light history per simultaneous text track.
    fields = (0..<2).map { _ in device.makeBuffer(length: 1024, options:.storageModePrivate)! }
    precondition(MemoryLayout<Settings>.stride == 56)
  }

  func reset() { active = 0 }

  func draw(_ command: MTLCommandBuffer, _ target: MTLTexture, _ atlas: MTLTexture,
            _ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
    guard adaptive, overlays < fields.count, let pipeline = shapes[target.pixelFormat],
          count > 0, count <= 80 else { return false }
    var left = Float(target.width), right: Float = 0
    var top = Float(target.height), bottom:Float = 0
    let data = bytes.assumingMemoryBound(to: Float.self)
    for n in 0..<count where data[12*n+11] > 0 {
      left = min(left, data[12*n+4])
      right = max(right, data[12*n+6])
      top = min(top,data[12*n+5])
      bottom = max(bottom,data[12*n+7])
    }
    guard right > left, bottom > top else { return false }
    let step = max(2, (Float(target.height)/264).rounded())
    let extent = SIMD2(right-left,bottom-top)
    let width = Int(ceil(extent.x/step))+10
    let height = Int(ceil(extent.y/step))+10
    guard width <= wash.width, height <= wash.height else {return false}
    let dt = Float(CACurrentMediaTime() - last)
    // The 18% cap is about 0.0173 in PQ signal space. No lift on an SDR display.
    let maxGain = min(1.18, max(1,headroom))
    let lift = Float(0.104) * log(maxGain)
    let pq = target.pixelFormat == .bgra10_xr
    var settings = Settings(target: SIMD2(Float(target.width),Float(target.height)),
                            left:left, width:right-left, dt:min(0.08,max(0,dt)),
                            radius:step, boost:pq ? lift : -1,
                            clear:overlays >= active || dt > 0.4 ? 1 : 0,
                            origin:SIMD2(left,top) - step*5,
                            extent:SIMD2(Float(width),Float(height))*step,parts:UInt32(count))
    let field = fields[overlays]
    let size = MemoryLayout<Settings>.stride
    guard let compute = command.makeComputeCommandEncoder() else { return false }
    compute.setComputePipelineState(settle)
    compute.setBuffer(field, offset:0,index:0)
    compute.setBytes(&settings,length:size,index:1)
    compute.setBytes(bytes,length:48*count,index:2)
    compute.setTexture(atlas,index:0)
    compute.setTexture(wash,index:1)
    let group = MTLSize(width:32,height:1,depth:1)
    compute.dispatchThreads(MTLSize(width:max(32,width),height:height+1,depth:1),threadsPerThreadgroup:group)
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
    enc.setFragmentTexture(wash,index:1)
    enc.setFragmentBuffer(field,offset:0,index:0)
    enc.setFragmentBytes(&settings,length:size,index:1)
    enc.drawPrimitives(type:.triangleStrip,vertexStart:0,vertexCount:4,instanceCount:count+1)
    enc.endEncoding()
    overlays += 1
    return true
  }

  func didPresent() {
    active = overlays
    overlays = 0
    last = CACurrentMediaTime()
  }
}
