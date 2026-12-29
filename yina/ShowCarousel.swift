//
//  ShowCarousel.swift
//  yina
//

import CoreGraphics
import simd

/// Unwrapped card coordinates keep the last-to-first transition identical to
/// every other step. Only the model lookup wraps, never the spring's target.
struct ShowCarouselMotion {
  private(set) var position = 0.0
  private(set) var destination: Double?
  private(set) var bank: Float = 0
  private(set) var lean: Float = 0
  private var bankTarget: Float = 0
  private var velocity = 0.0
  private var frequency = 16.8
  private var start = 0.0
  private var lastSample = 0.0
  private var tracking = false
  private var unphased = false
  private var initialTravel = SIMD2<Double>.zero
  private var scrollAxis: Int?
  private var fingerPosition = 0.0
  private var varied = false
  private var hapticAnchor: Double?

  enum Crossing { case nudge, step }

  var moving: Bool { tracking || destination != nil || abs(bank - bankTarget) > 0.0001 || abs(lean) > 0.001 }

  func selectedIndex(count: Int) -> Int? {
    guard count > 0 else { return nil }
    let index = Int((destination ?? position).rounded()) % count
    return index < 0 ? index + count : index
  }

  mutating func reset(to index: Int) {
    self = ShowCarouselMotion()
    position = Double(index)
  }

  mutating func begin(at time: Double) {
    destination = nil
    tracking = true
    unphased = false
    initialTravel = .zero
    scrollAxis = nil
    fingerPosition = position
    varied = false
    hapticAnchor = nil
    velocity = 0
    start = position
    lastSample = time
  }

  /// A tiny first diagonal delta can point across the intended axis. Keep
  /// both components until two points of travel resolve it, then stay locked.
  mutating func scroll(by delta: SIMD2<Double>, stride: Double, at time: Double,
                       began: Bool, phased: Bool) -> Crossing? {
    if began || !tracking { begin(at: time) }
    unphased = !phased
    if let scrollAxis {
      guard delta[scrollAxis] != 0 else { return nil }
      return drag(by: -delta[scrollAxis] / stride, at: time)
    }
    initialTravel += delta
    let axis = abs(initialTravel.x) >= abs(initialTravel.y) ? 0 : 1
    guard abs(initialTravel[axis]) >= 2 else { return nil }
    scrollAxis = axis
    return drag(by: -initialTravel[axis] / stride, at: time)
  }

  /// Detents occur while the fingers are down. Use a little hysteresis so
  /// settling close to a card center does not keep retriggering its tap.
  @discardableResult
  mutating func drag(by distance: Double, at time: Double) -> Crossing? {
    if !tracking { begin(at: time) }
    let dt = max(0.005, time - lastSample)
    let response = 1 - exp(-dt / 0.032)
    velocity += (distance / dt - velocity) * response
    fingerPosition += distance
    // Ease individual low-speed ticks across display frames. Regular swipes
    // stay attached to the fingers, and release always uses the full travel.
    let lag = 0.006 * min(1, max(0, (1.2 - abs(velocity)) / 0.65))
    position = min(fingerPosition + lag, max(fingerPosition - lag, position))
    lastSample = time
    if !varied, abs(fingerPosition - start) > 0.09 {
      varyHeight()
      varied = true
    }
    if abs(fingerPosition - (hapticAnchor ?? start)) >= 0.86 {
      hapticAnchor = fingerPosition.rounded()
      return .step
    }
    if hapticAnchor == nil, abs(fingerPosition - start) >= 0.055 {
      hapticAnchor = start.rounded()
      return abs(velocity) > 5 ? .step : .nudge
    }
    return nil
  }

  private func target(for speed: Double) -> Double {
    let travel = abs(speed) * 0.165
    // Keep the normal throw intact. A faster flick can coast up to six
    // spaces, with diminishing returns instead of a hard stop at 2.6.
    let projection = travel <= 2.6 ? travel : 2.6 + 3.4 * (1 - exp((2.6 - travel) / 3.4))
    return (fingerPosition + (speed < 0 ? -projection : projection)).rounded()
  }

  private func speed(at time: Double) -> Double {
    velocity * max(0, 1 - max(0, time - lastSample - 0.015) / 0.07)
  }

  mutating func end(at time: Double, cancelled: Bool = false) {
    guard tracking else { return }
    let speed = speed(at: time)
    snap(to: cancelled ? start.rounded() : target(for: speed), speed: cancelled ? 0 : speed)
  }

  mutating func step(_ delta: Int) {
    varyHeight()
    snap(to: (destination ?? position.rounded()) + Double(delta), speed: velocity)
  }

  private mutating func varyHeight() {
    // Choose once per gesture, never per frame. Alternate the high side,
    // leaving the reading position in the middle fixed.
    bankTarget = bankTarget < 0.14 ? .random(in: 0.22...0.30) : .random(in: -0.045...0.048)
  }

  private mutating func snap(to target: Double, speed: Double) {
    tracking = false
    destination = target
    let distance = target - position
    frequency = 16.8 / sqrt(1 + 0.36 * min(2, max(0, abs(distance) - 1)))
    let limit = min(28, 12 * abs(distance))
    velocity = max(-limit, min(limit, distance * speed < 0 ? speed * 0.15 : speed))
  }

  /// Closed-form damped spring, independent of the display's refresh rate.
  mutating func advance(by dt: Double, count: Int, reduced: Bool, at time: Double? = nil) {
    guard count > 1 else { reset(to: 0); return }
    // Only devices that supply no end phase need a timeout. A slow
    // trackpad gesture can have long pauses while the fingers stay down.
    if tracking, unphased, let time, time - lastSample > 0.09 { end(at: lastSample) }
    if tracking {
      position += (fingerPosition - position) * (reduced ? 1 : 1 - exp(-dt / 0.014))
    }
    if let target = destination {
      let decay = frequency * 0.87
      let omega = sqrt(frequency * frequency - decay * decay)
      let x = position - target, fade = exp(-decay * dt)
      let c = cos(omega * dt), s = sin(omega * dt) / omega
      position = target + fade * (x * c + (velocity + decay * x) * s)
      velocity = fade * (velocity * c - (decay * velocity + frequency * frequency * x) * s)
      if reduced || (abs(position - target) < 0.0008 && abs(velocity) < 0.025) {
        position = target.truncatingRemainder(dividingBy: Double(count))
        destination = nil
        velocity = 0
      }
    }
    if reduced { bank = 0; bankTarget = 0; lean = 0; return }
    bank += (bankTarget - bank) * Float(1 - exp(-dt * 8))
    let tiltSpeed = tracking ? speed(at: time ?? lastSample) : velocity
    lean += (Float(max(-1, min(1, tiltSpeed / 6))) - lean) * Float(1 - exp(-dt * 18))
  }
}

/// WindowServer moves the window independently of AppKit's frame notifications.
/// Sample the pointer in screen space at display cadence, with y down in Metal.
struct ShowCardDrag {
  private var point: CGPoint
  private(set) var velocity = SIMD2<Float>.zero
  var releasePoint: CGPoint?

  init(at point: CGPoint) { self.point = point }

  mutating func sample(_ next: CGPoint, elapsed: Double) {
    guard elapsed > 0 else { return }
    let dt = Float(elapsed)
    let delta = SIMD2(Float(next.x - point.x), Float(point.y - next.y))
    point = next
    let speed = delta / max(0.004, dt)
    let bounded = speed * min(1, 2300 / max(1, simd_length(speed)))
    velocity += (bounded - velocity) * (1 - exp(-dt / 0.022))
    if delta == .zero && simd_length_squared(velocity) < 1 { velocity = .zero }
  }
}

/// Freeze the current pose, then bring back its speed. Never catch up on
/// time spent dragging or restart a card's idle path from a different phase.
struct ShowCardDrift {
  private(set) var time = 0.0
  private var released = Double.infinity

  mutating func advance(by dt: Double, dragging: Bool) {
    if dragging { released = 0; return }
    // Give the first rebound room before the ambient movement takes over.
    let t = min(1, max(0, (released + 0.5 * dt - 0.16) / 0.56))
    time += dt * t * t * (3 - 2 * t)
    released += dt
  }
}

/// Follow a bounded lag target. The exact damped step preserves velocity
/// through a reversal, even if the pointer moves a long way in one frame.
struct ShowCardSpring {
  enum Role { case held, trailing, playPiece }

  private(set) var offset = SIMD2<Float>.zero
  private var velocity = SIMD2<Float>.zero
  var moving: Bool { offset != .zero || velocity != .zero }

  mutating func advance(by seconds: Double, dragVelocity: SIMD2<Float>, index: Int, role: Role) {
    guard moving || dragVelocity != .zero else { return }
    let phase = Float(index) * 2.39996
    // A longer trail needs more travel at both slow and fast speeds.
    // Otherwise the delay can cancel the range difference on a steady drag.
    let weight = sin(phase + 0.65)
    let variation = sin(phase + 1.3)
    let extent, delay, frequency, damping: Float
    // A short flick can finish before the trailing cards reach their lag.
    // Load the springs faster at high speeds. Leave their return unchanged.
    let speed = simd_length(dragVelocity)
    let flick = min(1, max(0, (speed - 520) / 1100))
    switch role {
    case .held:
      (extent, delay, frequency, damping) = (7.5, 0.020, 28 + 7 * flick, 0.68)
    case .trailing:
      (extent, delay, frequency, damping) = (20 + 3 * weight, 0.068 + 0.019 * weight,
                                              19 + 3 * variation + 10 * flick, 0.57 + 0.10 * flick)
    case .playPiece:
      (extent, delay, frequency, damping) = (15 + 3 * weight, 0.045 + 0.012 * weight, 27 + 4.5 * variation, 0.51)
    }
    let pull = -dragVelocity * (delay / extent)
    let target = pull * (extent / sqrt(1 + simd_length_squared(pull)))
    let x = offset - target
    let dt = Float(min(0.064, max(0, seconds)))
    let decay = frequency * damping
    let omega = sqrt(frequency * frequency - decay * decay)
    let fade = exp(-decay * dt), c = cos(omega * dt), s = sin(omega * dt) / omega
    offset = target + fade * (x * c + (velocity + x * decay) * s)
    velocity = fade * (velocity * c - (velocity * decay + x * (frequency * frequency)) * s)
    if simd_length_squared(offset) < 0.0004 && simd_length_squared(velocity) < 0.16 {
      self = ShowCardSpring()
    }
  }
}

/// Each show owns a light. Keep its rhythm through reordering, artwork loads
/// and scrolling. No random numbers or new animations on display ticks.
struct ShowCardLight {
  private let phase: Double
  private let rate: Double
  private let spectrum: Float
  private let period: Double
  private var start: Double?
  private var from: Float = 0
  private var target: Float = 0
  private var position: Float = 0

  init(identity: String) {
    let seed = UInt(bitPattern: identity.hashValue)
    func unit(_ shift: Int) -> Double { Double((seed >> shift) & 0xffff) / 65535 }
    phase = unit(0) * 2 * .pi
    rate = 0.7 + 0.53 * unit(16)
    spectrum = Float(0.39 + 0.37 * unit(32))
    period = 4.7 + 3.3 * unit(48)
  }

  mutating func sample(_ fraction: Float, at time: Double, ambientTime: Double, reduced: Bool)
    -> (position: Float, light: SIMD4<Float>) {
    if fraction <= 0 || reduced {
      start = nil
      target = fraction
      position = fraction
      return (position, [1, 0, spectrum, 0])
    }
    if fraction != target {
      from = position
      target = fraction
      start = time
    }
    var reveal: Float = 1
    if let start {
      let duration = (0.42 + 0.57 * sqrt(Double(abs(target - from)))) / rate
      let t = Float(min(1, max(0, (time - start) / duration)))
      let eased = t * t * (3 - 2 * t)
      position = t == 1 ? target : from + (target - from) * eased
      if from == 0 { reveal = min(1, 4 * t) }
      if t == 1 { self.start = nil }
    }
    // Only the reflections drift past the tip. Keep the displayed time
    // stable once the progress sweep catches the actual resume position.
    let a = ambientTime * rate + phase
    let drift = 0.68 * sin(a * 0.83) + 0.32 * sin(a * 1.97 + phase)
    let breath = 0.12 * cos(a * 1.21) + 0.06 * sin(a * 0.49)
    let prism = spectrum + 0.12 * Float(sin(a * 1.08 - phase * 1.7))
    let sweep = ambientTime / period + phase / (2 * .pi) + 0.028 * sin(a * 0.79)
    return (position, [reveal * Float(1 + breath), Float(drift), prism, Float(sweep - floor(sweep))])
  }
}

/// A plane projects from centered card points to top-left-origin view points.
/// The Metal vertex stage and AppKit hit testing share exactly this homography.
struct ShowCardPose {
  static let focusDuration: TimeInterval = 0.16
  let index: Int
  let metrics: ShowFolderCardMetrics
  let scale: Float
  let projection: simd_float3x3
  let parallax: SIMD2<Float>
  let light: SIMD2<Float>
  let cast: SIMD2<Float>
  let radiance: Float
  let depth: Float
  var blur: Float
  var alpha: Float
  var glint: Float = 0
  var orbit = SIMD2<Float>.zero
  var labelOpacity: Float = 1

  func project(_ local: SIMD2<Float>) -> CGPoint {
    let p = projection * SIMD3(local, 1)
    return CGPoint(x: CGFloat(p.x / p.z), y: CGFloat(p.y / p.z))
  }

  /// Bring even a small rear card forward from its own location. Remove the
  /// perspective before handing the interior of the glass to the video layer.
  func playbackTarget(in bounds: CGRect) -> ShowCardPose {
    let factor = max(scale, Float(min(bounds.width / 800, bounds.height / 450)) * 1.12)
    let half = metrics.halfSize * factor
    let origin = projection.columns.2
    let center = simd_clamp(SIMD2(origin.x, origin.y), half + 4,
                            SIMD2(Float(bounds.width), Float(bounds.height)) - half - 4)
    let flat = simd_float3x3(columns: (SIMD3(factor, 0, 0), SIMD3(0, factor, 0), SIMD3(center, 1)))
    return ShowCardPose(index: index, metrics: metrics, scale: factor, projection: flat,
                        parallax: .zero, light: light, cast: cast, radiance: radiance,
                        depth: 0, blur: 0, alpha: 1)
  }

  func approaching(_ target: ShowCardPose, fraction t: Float) -> ShowCardPose {
    let remaining = 1 - t
    return ShowCardPose(index: index, metrics: metrics, scale: scale * remaining + target.scale * t,
                        projection: projection * remaining + target.projection * t,
                        parallax: parallax * remaining, light: light, cast: cast, radiance: radiance,
                        depth: depth * remaining, blur: blur * remaining, alpha: alpha * remaining + t,
                        glint: glint * remaining, orbit: orbit * remaining, labelOpacity: remaining)
  }

  /// Soften the pane and its lettering together, including cards
  /// already out of focus at the rear. Never resize the window for this.
  mutating func defocus(_ amount: Float) {
    blur += amount * 5.8 / max(scale, 0.25)
    alpha *= 1 - amount * amount
  }

  func recessed(leaving: Bool) -> ShowCardPose {
    var matrix = projection
    let shrink: Float = leaving ? 0.97 : 0.96
    matrix.columns.0 *= shrink
    matrix.columns.1 *= shrink
    matrix.columns.2.y += (leaving ? -3 : 4) * scale
    return ShowCardPose(index: index, metrics: metrics, scale: scale * shrink, projection: matrix,
                        parallax: .zero, light: light, cast: cast, radiance: radiance,
                        depth: depth, blur: blur + 5.8 / max(scale, 0.25), alpha: 0, orbit: orbit)
  }

  func moving(from origin: ShowCardPose, fraction t: Float) -> ShowCardPose {
    if t >= 1 { return self }
    // Match corners in normalized coordinates if the placeholder became portrait.
    var start = origin.projection
    let ratio = origin.metrics.halfSize / metrics.halfSize
    start.columns.0 *= ratio.x
    start.columns.1 *= ratio.y
    let s = 1 - t
    return ShowCardPose(index: index, metrics: metrics, scale: origin.scale * s + scale * t,
                        projection: start * s + projection * t,
                        parallax: origin.parallax * s + parallax * t, light: origin.light * s + light * t,
                        cast: origin.cast * s + cast * t, radiance: origin.radiance * s + radiance * t,
                        depth: origin.depth * s + depth * t, blur: origin.blur * s + blur * t,
                        alpha: origin.alpha * s + alpha * t, glint: origin.glint * s + glint * t,
                        orbit: origin.orbit * s + orbit * t)
  }

  /// Both near cards in a quartet are in focus. Pull the lens behind
  /// the face before the card enters the blur pass, even mid-hover.
  var playVisibility: Float {
    let t = min(1, max(0, (blur - 0.08) / 0.08))
    return 1 - t * t * (3 - 2 * t)
  }

  /// Follow the actual cubic corner from the underside to the right edge.
  /// The sphere gains depth, then settles partly in front of the picture.
  func playLens(_ amount: Float) -> SIMD4<Float> {
    let t = min(1.1, max(0, amount))
    let radius = metrics.radius
    let angle = 1.54 - 1.07 * t + 0.23 * parallax.y - 0.14 * parallax.x + 0.16 * (light.x - 0.5)
    let radial = SIMD2(cos(angle), sin(angle))
    let distance = radius / pow(simd_dot(radial * radial, radial), Float(1) / 3)
    // The card's silhouette hides the sphere at rest. It rounds the edge
    // at maximum separation, then settles in front of the picture.
    let arc = -23 + 16 * t + 37 * sin(.pi * t)
    // Its own slow orbit continues after the spring settles.
    let center = metrics.halfSize * 2 - radius + radial * (distance + arc) + orbit * t
    let r = min(26, metrics.halfSize.min() * 0.46) * (0.76 + 0.24 * t)
    return SIMD4(center.x, center.y, r, t)
  }

  func containsPlay(_ point: CGPoint, amount: Float) -> Bool {
    let amount = amount * playVisibility
    guard amount > 0.12, alpha > 0.2 else { return false }
    let lens = playLens(amount)
    let p = projection.inverse * SIMD3(Float(point.x), Float(point.y), 1)
    let delta = SIMD2(p.x, p.y) / p.z + metrics.halfSize - SIMD2(lens.x, lens.y)
    return simd_length(delta) < lens.z + 5 / max(scale, 0.5)
  }

  var frame: CGRect {
    let half = metrics.halfSize
    let a = project(-half), b = project([half.x, -half.y])
    let c = project([-half.x, half.y]), d = project(half)
    let x = min(a.x, c.x), y = min(a.y, b.y)
    return CGRect(x: x, y: y, width: max(b.x, d.x) - x, height: max(c.y, d.y) - y)
  }

  func contains(_ point: CGPoint, margin: Float = 0) -> Bool {
    guard alpha > 0.1 else { return false }
    let p = projection.inverse * SIMD3(Float(point.x), Float(point.y), 1)
    let radius = metrics.radius
    let corner = simd_max(simd_abs(SIMD2(p.x, p.y) / p.z) - metrics.halfSize + radius, .zero)
    let hitRadius = radius + margin / scale
    return simd_dot(corner * corner, corner) <= hitRadius * hitRadius * hitRadius
  }
}

/// Only layout changes start a transition. Normal scroll and pointer motion
/// continue to update the destination at the display's actual refresh rate.
struct ShowCardMove {
  let from: ShowCardPose?
  var delay: Double = 0
  var start: Double?

  mutating func sample(at time: Double, leaving: Bool) -> Float {
    if start == nil { start = time + delay }
    let t = Float(min(1, max(0, (time - (start ?? time)) / (leaving ? 0.26 : 0.43))))
    if leaving { return t * t * (3 - 2 * t) }
    return 1 - (1 - t) * (1 - t) * (1 - t) * (1 + 3 * t)
  }
}

enum ShowCarouselLayout {
  // Half-step samples from the approved motion study: horizontal offset,
  // height, apparent size and defocus. The return path passes below the cards.
  private static let orbit: [SIMD4<Float>] = [
    [0, 0.354, 1, 0], [0.166, 0.315, 0.808, 0],
    [0.341, 0.321, 0.628, 0], [0.395, 0.475, 0.45, 0.32],
    [0.376, 0.597, 0.398, 0.58], [0.314, 0.659, 0.328, 0.75],
    [0.230, 0.700, 0.285, 0.86], [0.159, 0.764, 0.275, 0.90],
    [0.088, 0.805, 0.275, 0.92], [0.016, 0.762, 0.256, 0.98],
    [-0.058, 0.717, 0.247, 1], [-0.136, 0.765, 0.278, 0.91],
    [-0.215, 0.809, 0.32, 0.78], [-0.303, 0.775, 0.339, 0.69],
    [-0.369, 0.695, 0.376, 0.56], [-0.394, 0.559, 0.449, 0.29],
    [-0.344, 0.420, 0.588, 0], [-0.166, 0.374, 0.806, 0]
  ]
  // Four shows follow an oblique path. Stagger both depth and lateral
  // position so the two distant cards do not line up with the front two.
  private static let quartet: [SIMD4<Float>] = [
    [-0.132, 0.324, 1, 0], [0.083, 0.287, 0.976, 0],
    [0.252, 0.396, 0.795, 0.02], [0.323, 0.589, 0.60, 0.36],
    [0.065, 0.748, 0.454, 0.85], [-0.154, 0.741, 0.484, 0.71],
    [-0.305, 0.623, 0.553, 0.53], [-0.307, 0.415, 0.761, 0.15]
  ]

  private static func sample(_ knots: [SIMD4<Float>], _ phase: Float) -> SIMD4<Float> {
    let i = Int(floor(phase)), t = phase - floor(phase), n = knots.count
    let a = knots[(i - 1 + n) % n], b = knots[(i + n) % n]
    let c = knots[(i + 1 + n) % n], d = knots[(i + 2 + n) % n]
    let quadratic = 2 * a - 5 * b + 4 * c - d
    let cubic = 3 * (b - c) + d - a
    return b + 0.5 * t * ((c - a) + t * (quadratic + t * cubic))
  }

  private static func offset(of index: Int, from position: Float, count: Int) -> Float {
    let delta = Float(index) - position
    return delta - (delta / Float(count)).rounded() * Float(count)
  }

  private static func placement(_ delta: Float, index: Int, position: Float, count: Int) -> SIMD4<Float> {
    if count == 1 { return [0, 0.5, 1, 0] }
    if count < 4 {
      // Keep a stable row for small sets. Share the available width as
      // focus moves, so no two cards ever have to pass through one another.
      let focus = 1 - smooth(abs(delta), 0, 1)
      if count == 2 {
        let scale = 0.83 + 0.17 * focus
        let x: Float = (index == 0 ? -1 : 1) * (0.37 - 0.18 * scale)
        return [x, 0.531 - 0.063 * focus, scale, 0.08 * (1 - focus)]
      }
      let scale = 0.61 + 0.36 * focus
      let x: Float
      if index == 0 {
        let left = abs(offset(of: 2, from: position, count: count))
        let right = abs(offset(of: 1, from: position, count: count))
        x = 0.0648 * (smooth(right, 0, 1) - smooth(left, 0, 1))
      } else {
        x = (index == 1 ? 1 : -1) * (0.438 - 0.18 * scale)
      }
      return [x, 0.541 - 0.106 * focus, scale, 0.14 * (1 - focus)]
    }
    if count == 4 { return sample(quartet, delta * 2) }
    // Keep the front three slots spaced the same for every library. Stretch
    // the back arc for small collections without ever duplicating a show.
    let side = min(count, 10)
    let t = abs(delta)
    let u = max(0, t - 1) / (Float(side) * 0.5 - 1)
    let distance = t + (9 - Float(side)) * 0.5 * smooth(u, 0, 1)
    var p = sample(orbit, (delta < 0 ? -1 : 1) * distance * 2)
    let expansion = Float(max(0, 9 - count)) * smooth(t, 1, Float(side) * 0.5)
    p.z += expansion * 0.029
    p.w -= expansion * 0.049
    return p
  }

  private static func smooth(_ x: Float, _ a: Float, _ b: Float) -> Float {
    let t = min(1, max(0, (x - a) / (b - a)))
    return t * t * (3 - 2 * t)
  }

  static func poses(count: Int, size: CGSize, motion: ShowCarouselMotion,
                    pointer: SIMD2<Float>, attention: Float, time: Double,
                    reduced: Bool, displacement: (Int) -> SIMD2<Float> = { _ in .zero },
                    play: (Int) -> Float = { _ in 0 },
                    rearOffset: (Int) -> SIMD3<Float> = { _ in .zero },
                    metrics: (Int) -> ShowFolderCardMetrics = { _ in .standard }) -> [ShowCardPose] {
    guard count > 0, size.width > 0, size.height > 0 else { return [] }
    let view = SIMD2(Float(size.width), Float(size.height))
    let fit = min(view.x / 666.667, view.y / 375)
    let position = Float(reduced ? motion.position.rounded() : motion.position)
    var result = [ShowCardPose]()
    result.reserveCapacity(min(count, 10))
    for i in 0..<count {
      let delta = offset(of: i, from: position, count: count)
      if count > 10, abs(delta) >= 5 { continue }
      let face = metrics(i)
      var p = placement(delta, index: i, position: position, count: count)
      // Keep the landing positions exact. Behind them, each card has a
      // different bend, height and depth. Evaluate from position so a
      // reversed swipe retraces the turn without rolling new offsets.
      let back = reduced ? 0 : smooth(p.w, 0.14, 0.73)
      let variation = rearOffset(i) * back
      if back > 0 {
        let room = min(1, max(0, (0.5 - abs(p.x) - 0.19 * p.z) / 0.12))
        let spread: Float = count == 4 ? 0.095 : 0.037
        p.x += spread * room * (variation.x + p.x * variation.z)
        p.y += 0.102 * variation.y - 0.14 * p.x * variation.x
        p.z *= 1 + 0.21 * variation.z
        p.w -= 0.14 * variation.z
      }
      let depth = min(1, max(0, p.w)), weight = smooth(1 - p.z, 0.01, 0.58)
      let seed = Float(i) * 2.39996 + 0.87
      let front = 1 - smooth(depth, 0.06, 0.64)
      let lean = reduced ? 0 : motion.lean
      let hover = reduced ? 0 : max(0, play(i)) * front
      var center = SIMD2(p.x + 0.5, p.y)
      let extraHeight = max(0, Float(face.size.height) - 135)
      if count <= 4 {
        center.x -= p.x * 0.48 * p.z * (1 - Float(face.size.width) / 240)
      }
      if count >= 4 {
        center.y += extraHeight * (0.24 * depth - 0.34 * front) / 375
      }
      center.x += weight * 0.005 * sin(seed) + depth * 0.008 * cos(seed * 1.83)
      center.y += p.x * motion.bank * (1 - depth * 0.85)
      center.y += weight * (0.023 * cos(seed) + 0.014 * sin(seed * 1.6))
      let local = (pointer - center) / (face.halfSize * fit / view)
      let near = reduced ? 0 : attention * (1 - smooth(simd_length(local), 0.12, 1.43))
      let gaze = simd_clamp(local / p.z, SIMD2(repeating: -1), SIMD2(repeating: 1)) * near
      let global = reduced ? .zero : (pointer * 2 - 1) * attention
      let parallax = (gaze + global * SIMD2(0.23, 0.19) + SIMD2(-0.85, 0.16 * sin(seed)) * lean) * front
      let scale = fit * p.z * (1 + 0.045 * sin(seed * 1.85) * weight) * (1 + near * 0.033 * front)
      center += global * (p.z * SIMD2(0.014, 0.019) - SIMD2(0.006, 0.009))
      center += SIMD2(gaze.x * 0.0038, -near * 0.012 * front + lean * 0.004 * sin(seed) * weight)
      let t = Float(time) * (0.72 + 0.105 * cos(seed)) + seed
      if !reduced {
        center.x += sin(t * 0.8) * (0.0018 + weight * 0.006) * p.z
        center.y += cos(t) * (0.005 + weight * 0.024) * p.z
      }
      center *= view
      center.x -= 3.5 * hover * fit
      let lag = reduced ? .zero : displacement(i)
      center += lag
      let pad = face.halfSize.y * scale + 12 * fit
      center.y = max(pad, min(view.y - pad, center.y))
      let tilt: Float = reduced ? 0 : 8
      // Give each pane its own long turn, independent of pointer input,
      // vertical bob and swipe speed. The three axes never reverse together.
      let seconds = Float(time)
      let turn = sin(seconds * (0.31 + 0.04 * cos(seed)) + seed * 1.32)
      let nod = cos(seconds * (0.25 + 0.04 * sin(seed)) + seed * 0.77)
      let sway = lag.x * (0.062 + 0.024 * sin(seed)) - lag.y * 0.035 * cos(seed) + 3.2 * variation.x
      let roll = (tilt * 0.105 * sin(seconds * (0.265 - 0.039 * cos(seed)) + seed) + sway - hover * 0.77) * .pi / 180
      let yaw = tilt * (max(-1.48, min(1.48, p.x * 2.15 - 0.98 * parallax.x - 0.24 * lean * front)) + 0.45 * turn) + lag.x * 0.22 - hover * 3.2
      let pitch = tilt * (max(-0.83, min(0.83, 0.73 * parallax.y + 0.4 * (p.y - 0.35) + 0.11 * weight * cos(seed))) + 0.28 * nod) - lag.y * 0.22
      let sx = sin(pitch * .pi / 180), cx = cos(pitch * .pi / 180)
      let sy = sin(yaw * .pi / 180), cy = cos(yaw * .pi / 180)
      let sr = sin(roll), cr = cos(roll)
      // Stretch slightly along the pull, compress across it. The same plane
      // drives the glass, text, backdrop, hit testing and playback handoff.
      let stretch = (lag.x * lag.x - lag.y * lag.y) * 0.000044
      let shear = lag.x * lag.y * 0.000088
      let horizontal = SIMD2(cr, sr) * cy
      let vertical = SIMD2(cr, sr) * (sy * sx) + SIMD2(-sr, cr) * cx
      let xAxis = horizontal * (1 + stretch) + vertical * shear
      let yAxis = vertical * (1 - stretch) + horizontal * shear
      let w = SIMD2(sy, -cy * sx) / 600
      let projection = simd_float3x3(columns: (
        SIMD3(xAxis * scale + center * w.x, w.x),
        SIMD3(yAxis * scale + center * w.y, w.y),
        SIMD3(center, 1)))
      // Use different periods for spill and intensity. The light can wander
      // over the glass without changing the actual playback position.
      let drift: SIMD2<Float> = reduced ? .zero : SIMD2(sin(t * 1.16), cos(t * 1.91 + seed))
      let scroll = min(1, abs(lean) * 1.65) * front
      var light = SIMD2(0.37 + sin(seed) * 0.25 + p.x * 0.58, 0.07) + drift * 0.04 +
        parallax * SIMD2(0.33, 0.29) + SIMD2(-yaw * 0.023, pitch * 0.03)
      light.x += scroll * (p.x * 1.17 - lean * 0.33)
      let orbit: SIMD2<Float> = reduced ? .zero : SIMD2(2.4 * sin(1.41 * t), 3.5 * cos(1.67 * t))
      let cast = parallax * SIMD2(8.67, 4) + global * SIMD2(4, 2) +
        SIMD2(-0.83 * yaw - 7.33 * lean * front, 0.55 * pitch) + drift * SIMD2(8, 3)
      let radiance: Float = reduced ? 0.84 : 0.84 + 0.12 * sin(t * 1.63) + 0.06 * cos(t * 2.36)
      let fade = count > 10 ? 1 - smooth(abs(delta), 4, 5) : 1
      result.append(ShowCardPose(index: i, metrics: face, scale: scale, projection: projection,
                                 parallax: parallax, light: light, cast: cast, radiance: radiance, depth: depth,
                                 blur: 2.9 * depth / p.z, alpha: fade,
                                 glint: min(1, max(hover, scroll)), orbit: orbit))
    }
    return result.sorted { $0.scale < $1.scale }
  }
}
