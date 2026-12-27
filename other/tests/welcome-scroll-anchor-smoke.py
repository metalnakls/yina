#!/usr/bin/env python3
"""Check window drag and carousel motion across interruptions and display rates."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
checks = r'''
import Cocoa
import simd
@main struct AnchorSmoke {
  static func main() {
    var lag = [Float]()
    for fps in [60, 90, 120] {
      let dt = 1.0 / Double(fps)
      var drag = ShowCardDrag(at: .zero)
      var drift = ShowCardDrift()
      drift.advance(by: 1, dragging: false)
      var held = ShowCardSpring(), near = ShowCardSpring(), far = ShowCardSpring()
      var biggestStep: Float = 0
      for frame in 1...(fps / 2) {
        // Coalesced input on a fast display. AppKit's window frame can
        // stay unchanged for this entire drag.
        let tick = fps == 120 ? frame - frame % 2 : frame
        let time = Double(tick) * dt
        drag.sample(CGPoint(x: time * 420, y: time * 210), elapsed: dt)
        let before = near.offset
        drift.advance(by: dt, dragging: true)
        held.advance(by: dt, dragVelocity: drag.velocity, index: 0, role: .held)
        near.advance(by: dt, dragVelocity: drag.velocity, index: 1, role: .trailing)
        far.advance(by: dt, dragVelocity: drag.velocity, index: 2, role: .trailing)
        biggestStep = max(biggestStep, simd_distance(before, near.offset))
      }
      precondition(drift.time == 1 && near.offset.x < -13 && near.offset.y > 5 && biggestStep < 6)
      precondition(abs(held.offset.x) < abs(near.offset.x) * 0.6)
      let separation = simd_distance(near.offset, far.offset)
      precondition(separation > 1.5)
      print("\(fps) Hz, independent lag \(separation) pt, largest step \(biggestStep) pt")
      lag.append(near.offset.x)
      var rebound: Float = 0
      for frame in 1...fps {
        near.advance(by: dt, dragVelocity: .zero, index: 1, role: .trailing)
        drift.advance(by: dt, dragging: false)
        if frame == fps / 10 { precondition(drift.time == 1 && near.offset.x < -3) }
        if frame == fps / 2 { precondition((1.05...1.21).contains(drift.time)) }
        rebound = max(rebound, near.offset.x)
      }
      precondition(rebound > 0.5 && rebound < 4 && !near.moving)
      precondition(abs(drift.time - 1.56) < 0.001)
      drift.advance(by: dt, dragging: true)
      let paused = drift.time
      drift.advance(by: dt, dragging: false)
      precondition(drift.time == paused)

      // A quick pull lasts only four display ticks at 60 Hz. The trailing
      // card should already have moved before the pointer is released.
      var quick = ShowCardDrag(at: .zero), trail = ShowCardSpring()
      for frame in 1...(fps / 15) {
        quick.sample(CGPoint(x: 2000 * Double(frame) * dt, y: 0), elapsed: dt)
        trail.advance(by: dt, dragVelocity: quick.velocity, index: 1, role: .trailing)
      }
      precondition(trail.offset.x < -9 && trail.offset.x > -20)
      print("\(fps) Hz, fast pull \(-trail.offset.x) pt before release")
    }
    precondition(lag.max()! - lag.min()! < 0.5)
    var swipe = ShowCarouselMotion()
    swipe.begin(at: 0)
    precondition(swipe.drag(by: 0.015, at: 0.01) == nil)
    precondition(swipe.drag(by: 0.09, at: 0.09) == .nudge)
    precondition(swipe.drag(by: 0.8, at: 0.17) == .step)
    precondition(swipe.drag(by: 0.015, at: 0.18) == nil)
    swipe.end(at: 0.18)
    let selected = swipe.selectedIndex(count: 9)
    precondition(selected != nil && selected! > 1, "Lost projected momentum")
    var samples = [Double]()
    for fps in [60, 90, 120] {
      var motion = swipe
      let dt = 1.0 / Double(fps)
      for _ in 0..<(fps / 10) { motion.advance(by: dt, count: 9, reduced: false) }
      samples.append(motion.position)
      for _ in 0..<(2 * fps) { motion.advance(by: dt, count: 9, reduced: false) }
      precondition(motion.selectedIndex(count: 9) == selected && !motion.moving)
    }
    precondition(samples.max()! - samples.min()! < 0.00001)
    for count in 2...20 {
      var motion = ShowCarouselMotion()
      motion.step(-1)
      precondition(motion.selectedIndex(count: count) == count - 1)
      motion.advance(by: 0.05, count: count, reduced: false)
      let captured = motion.position
      motion.begin(at: 1)
      precondition(motion.position == captured && motion.destination == nil)
      motion.drag(by: 0.6, at: 1.06)
      motion.end(at: 1.06, cancelled: true)
      motion.advance(by: 0.01, count: count, reduced: true)
      precondition(motion.position == captured.rounded() && !motion.moving)
      motion.reset(to: count - 1)
      motion.step(1)
      motion.advance(by: 0.01, count: count, reduced: true)
      precondition(motion.position == 0)
    }
    print("PASS: independent drag springs, momentum, detents, display rates, interruption and wrap")
  }
}
'''
with tempfile.TemporaryDirectory(prefix='yina-scroll-anchor-') as directory:
    folder = Path(directory)
    swift, binary = folder / 'Smoke.swift', folder / 'smoke'
    swift.write_text(checks)
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-module-cache-path',
                    os.environ.get('SWIFT_MODULE_CACHE_PATH', str(folder / 'modules')),
                    str(root / 'yina/AppEnvironment.swift'), str(root / 'yina/ShowFolder.swift'),
                    str(root / 'yina/ShowCarousel.swift'), str(swift), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
