import AppKit
import Metal
import QuartzCore

// Only enabled by --measure. The interactive path has no GPU completion
// handler, image capture, frame counter or polling timer.
final class FrameProbe {
  var sawText = false
  private var frame = 0
  private let warmup = 48, block = 144
  private let order = [false,true,true,false,true,false,false,true]
  private var count: Int { order.count * block }
  private var recorded: [(Bool,Double)] = []
  private var failed = ""
  private var began = 0.0, cpu = 0.0, elapsed = 0.0, consumed = 0.0
  private var previousDrops: [String:Int64] = [:]
  private var drops: [String:Int64] = [:]
  private var displayDrops = [false: Int64(0), true: Int64(0)]
  private var previousCPU = 0.0
  private var sampledCPU = [false:0.0,true:0.0]
  private var enabled = true
  var capturing: Bool { !enabled }
  private var snapshot: String?
  private var captured = 0
  private var total = 0
  private var lastFormat: MTLPixelFormat?
  private var draws = 0
  private var readNext = false
  private var follow = false
  // Evaluate the same field used by the fragment shader. Ignore cells in
  // the whitespace when comparing the left and right halves of the cue.
  private struct Reading {
    let cells: [SIMD4<Float>]
    var low = Float.infinity, high: Float = 0
    var left: Float = 0, right: Float = 0

    init(_ buffer:MTLBuffer) {
      cells = Array(UnsafeBufferPointer(start:buffer.contents().assumingMemoryBound(to:SIMD4<Float>.self),
                                        count:Light.rows*Light.columns))
      var weight = SIMD2<Float>.zero, total = SIMD2<Float>.zero
      for (i,cell) in cells.enumerated() where cell.w > 0 {
        let p = pow(cell.x,32/2523)
        let nits = 10000 * pow(max(4096*p-3424,0)/(77216-76544*p),16384/2610)
        low = min(low,nits)
        high = max(high,nits)
        let side = i%Light.columns < Light.columns/2 ? 0 : 1
        total[side] += nits*cell.w
        weight[side] += cell.w
      }
      left = total.x/max(1,weight.x)
      right = total.y/max(1,weight.y)
    }
  }
  private var readings = [Reading]()

  func readMeterIfNeeded(_ command: MTLCommandBuffer, _ light: Light) {
    guard readNext || follow else {return}
    readNext = false
    let data = command.device.makeBuffer(length:Light.fieldBytes,options:.storageModeShared)!
    light.readField(command,into:data)
    command.addCompletedHandler { cb in
      guard cb.status == .completed else {return}
      let reading = Reading(data)
      DispatchQueue.main.async {self.readings.append(reading)}
    }
  }

  // The VO counter is local to each loop. Count only observed increments
  // and start a new baseline at each reset.
  func counter(_ key:String, _ value:Int64) {
    if let last = previousDrops[key], began > 0, recorded.count < count {
      let increment = value >= last ? value-last : value
      drops[key,default:0] += increment
      if key == "frame-drop-count" && increment > 0 {
        let current = order[recorded.count / block]
        displayDrops[current,default:0] += increment
        print("Display drops +\(increment) near sample \(recorded.count) in \(current ? "Auto HDR" : "Original")")
      }
    }
    previousDrops[key] = value
  }

  private func usage() -> Double {
    var r = rusage()
    getrusage(RUSAGE_SELF,&r)
    return Double(r.ru_utime.tv_sec+r.ru_stime.tv_sec) +
           Double(r.ru_utime.tv_usec+r.ru_stime.tv_usec)/1e6
  }

  func beginFrame(_ light:Light) {
    sawText = false
    guard enabled, frame < warmup + count else { return }
    let phase = frame-warmup
    let adapt = phase < 0 ? frame >= warmup/2 : order[phase / block]
    if adapt != light.adaptive { light.adaptive = adapt }
  }

  func present(_ cmd:MTLCommandBuffer, _ target:MTLTexture, adapted:Bool) {
    if let path = snapshot {
      snapshot = nil
      capture(cmd,target,path:path)
      return
    }
    guard enabled else { return }
    total += 1
    lastFormat = target.pixelFormat
    guard sawText, frame < warmup+count else {return}
    if adapted { draws += 1 }
    let index = frame-warmup
    frame += 1
    if index < 0 { return }
    if index == 0 {
      DispatchQueue.main.async {
        self.began=CACurrentMediaTime()
        self.cpu=self.usage()
        self.previousCPU=self.cpu
      }
    }
    let expected = order[index / block]
    cmd.addCompletedHandler { cb in
      let span = (cb.gpuEndTime - cb.gpuStartTime)*1000
      DispatchQueue.main.async {
        if cb.status != .completed || !(span>0) || expected != adapted {
          self.failed="Missing expected GPU work on frame \(index) (adapted \(adapted), duration \(span), \(String(describing:cb.error)))"
          return
        }
        self.recorded.append((adapted,span))
        if self.recorded.count % self.block == 0 {
          let next = self.usage()
          self.sampledCPU[adapted,default:0] += next-self.previousCPU
          self.previousCPU = next
        }
        if self.recorded.count == self.count {
          self.elapsed = CACurrentMediaTime()-self.began
          self.consumed = self.usage()-self.cpu
        }
      }
    }
  }

  // These two snapshots are taken only after timing has ended.
  private func capture(_ cmd:MTLCommandBuffer,_ tex:MTLTexture,path:String) {
    let width = tex.width, height = tex.height
    let pq = tex.pixelFormat == .bgra10_xr
    let stride = (width*(pq ? 8:4) + 255) & ~255
    let buffer = tex.device.makeBuffer(length:stride*height, options:.storageModeShared)!
    let blit = cmd.makeBlitCommandEncoder()!
    blit.copy(from:tex,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),
              sourceSize:MTLSize(width:width,height:height,depth:1),to:buffer,destinationOffset:0,
              destinationBytesPerRow:stride,destinationBytesPerImage:stride*height)
    blit.endEncoding()
    cmd.addCompletedHandler { cb in
      guard cb.status == .completed else {return}
      var table = [UInt8](repeating:0,count:1024)
      for code in 0..<1024 {
        let value = max(0,(Double(code)-384)/510)
        let n = pow(value,32/2523)
        let light = 1e4*pow(max(0,(4096*n-3424)/(77216-76544*n)),16384/2610)
        table[code] = UInt8(clamping:Int(255*pow(1.158*light/(light+85),1/2.2)))
      }
      let c = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                        space:CGColorSpace(name:CGColorSpace.sRGB)!,
                        bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
      for y in 0..<height {
        let dest = c.data!.advanced(by:y*width*4).assumingMemoryBound(to:UInt8.self)
        let line = buffer.contents().advanced(by:y*stride)
        for x in 0..<width {
          for k in 0..<3 {
            let i = x*4+2-k
            dest[4*x+k] = pq ? table[Int(line.assumingMemoryBound(to:UInt16.self)[i] >> 6)] :
                               line.assumingMemoryBound(to:UInt8.self)[i]
          }
          dest[4*x+3] = 255
        }
      }
      let file = URL(fileURLWithPath:path)
      let out = CGImageDestinationCreateWithURL(file as CFURL,"public.png" as CFString,1,nil)!
      CGImageDestinationAddImage(out,c.makeImage()!,nil)
      if CGImageDestinationFinalize(out) { DispatchQueue.main.async { self.captured += 1 } }
    }
  }

  @MainActor func measure(_ player:Playback, folder:URL) throws {
    func advance(_ seconds:Double) { RunLoop.main.run(until:Date(timeIntervalSinceNow:seconds)) }
    let deadline = Date(timeIntervalSinceNow:75)
    player.report = { self.failed=$0 }
    player.play()
    while recorded.count < count && failed.isEmpty && Date() < deadline {
      advance(0.04)
    }
    player.drawQueue.sync {
      self.enabled = false
      print("Presented \(self.total), text \(self.frame), adaptive \(self.draws), format \(String(describing:self.lastFormat?.rawValue))")
    }
    print("Decoder \(player.string("hwdec-current")) gamma \(player.string("video-params/gamma")) sid \(player.string("sid")) \(player.string("sub-text"))")
    guard failed.isEmpty, recorded.count == count, lastFormat == .bgra10_xr else {
      throw PreviewError("Measurement failed after \(recorded.count) samples. \(failed)")
    }
    var means = [Double]()
    for adapt in [false,true] {
      let values = recorded.filter { $0.0==adapt }.map { $0.1 }.sorted()
      let avg = values.reduce(0,+)/Double(values.count)
      means.append(avg)
      print(adapt ? "Auto HDR" : "Original", values.count,
            String(format:"frames GPU mean %.4f ms median %.4f ms p95 %.4f ms, process CPU %.4f s",avg,
                   values[values.count/2],values[95*values.count/100],sampledCPU[adapt] ?? 0))
    }
    print("Drop counters", previousDrops.keys.sorted().map { "\($0) +\(drops[$0,default:0])" })
    print("Display drops by active mode: Original \(displayDrops[false]!), Auto HDR \(displayDrops[true]!)")
    print(String(format:"Delta %+.4f ms. %.2f s (%.2f s CPU).",means[1]-means[0],elapsed,consumed))
    if CommandLine.arguments.contains("--timing-only") {return}
    player.command("set","pause","yes")
    let room = player.drawQueue.sync { player.layer.light!.headroom }
    // Repeat the sweep with fixed headroom so the directional checks also
    // run when the attached screen is already at its SDR ceiling.
    let checks: [(Double,Float)] = [(0.12,room),(1.50,room),(1.98,room),(2.90,room),
                                   (0.12,4),(1.50,4),(1.98,4),(2.90,4),(1.98,1)]
    for (index, test) in checks.enumerated() {
      let (position,headroom) = test
      player.command("seek",String(position),"absolute+exact")
      advance(0.35)
      player.drawQueue.sync { player.layer.light?.headroom = headroom }
      player.setAdaptive(true)
      player.drawQueue.sync { self.readNext = true }
      player.setAdaptive(true)
      for _ in 0..<90 where readings.count <= index { advance(0.02) }
      guard readings.count > index else {throw PreviewError("Missing brightness reading")}
      let r = readings[index]
      print(String(format:"%.2f s at %.2fx: %.1f–%.1f nits, left %.1f right %.1f",
                   position,headroom,r.low,r.high,r.left,r.right))
      guard r.low >= 179.8, r.high >= r.low, r.high <= Light.ceiling(headroom)+0.2 else {
        throw PreviewError("Auto HDR field was outside the expected range")
      }
    }
    guard readings[4].high < 230, readings[5].left > readings[5].right+50,
          readings[6].low > 203, readings[6].high > 600,
          readings[7].right > readings[7].left+50, readings[8].high <= 203.2 else {
      throw PreviewError("Expected local HDR highlights over the moving reflection")
    }
    player.command("seek","0.5","absolute+exact")
    advance(0.25)
    player.drawQueue.sync { player.layer.light?.headroom = 4 }
    player.setAdaptive(true)
    player.drawQueue.sync { self.follow = true }
    player.command("set","pause","no")
    let stop = Date(timeIntervalSinceNow:6)
    while readings.count < checks.count+66 && Date() < stop {advance(0.04)}
    player.drawQueue.sync { self.follow = false }
    player.command("set","pause","yes")
    advance(0.1)
    let live = Array(readings.dropFirst(checks.count))
    var step:Float = 0
    for (a,b) in zip(live,live.dropFirst()) {
      for (before,after) in zip(a.cells,b.cells) where before.w > 0 && after.w > 0 {
        step = max(step,abs(before.x-after.x))
      }
    }
    let spread = live.filter { $0.high-$0.low > 100 }.count
    print("Moving frames \(live.count) at 4x, spread above 100 nits \(spread), largest PQ step \(step)")
    print("Left/right",live.enumerated().filter{$0.offset%4 == 0}.map {
      "\(Int($0.element.left.rounded()))/\(Int($0.element.right.rounded()))"
    }.joined(separator:" "))
    guard live.count >= 60, step < 0.035, spread > 12,
          let first = live.firstIndex(where:{ $0.left > $0.right+50 }),
          live.dropFirst(first+1).contains(where:{ $0.right > $0.left+50 }) else {
      throw PreviewError("Expected a smooth sweep across the moving subtitles")
    }
    player.drawQueue.sync { player.layer.light?.headroom = room }
    player.command("seek","1.50","absolute+exact")
    advance(0.35)
    player.drawQueue.sync { player.layer.framebufferOnly = false }
    for (i,label) in ["Original","Adaptive"].enumerated() {
      player.setAdaptive(i==1)
      advance(0.08)
      player.drawQueue.sync { self.snapshot = folder.appendingPathComponent(label+".png").path }
      player.setAdaptive(i==1)
      for _ in 0..<120 where captured <= i { advance(0.02) }
      if captured <= i { throw PreviewError("Failed to read the paused \(label) frame.") }
    }
  }
}
