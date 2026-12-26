#!/usr/bin/env python3
"""Fit the full list of shows in one viewport without resizing as the selection moves."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
checks = r'''
import Cocoa
@main struct WelcomeHeightSmoke {
  static func main() {
    for size in [CGSize(width: 800, height: 450), CGSize(width: 480, height: 270)] {
      for count in 0...20 {
        var motion = ShowCarouselMotion()
        for step in 0...count {
          motion.reset(to: step)
          let poses = ShowCarouselLayout.poses(count: count, size: size, motion: motion,
            pointer: .zero, attention: 0, time: 0, reduced: true)
          precondition(Set(poses.map(\.index)).count == poses.count)
          if count <= 10 { precondition(poses.count == count) }
          else { precondition(poses.count <= 10) }
          if count == 0 { precondition(poses.isEmpty); continue }
          let front = poses.last!
          precondition(front.index == step % count)
          for pose in poses {
            precondition(CGRect(origin: .zero, size: size).contains(pose.frame))
            precondition(pose.contains(pose.project(.zero)))
            precondition(!pose.contains(pose.project([-119, -63])))
          }
          if count == 4 {
            precondition(poses.filter { $0.depth < 0.1 }.count == 2)
            precondition(poses.filter { $0.depth > 0.5 }.count == 2)
          } else if count == 2 || count == 3 {
            let order = poses.sorted { $0.frame.midX < $1.frame.midX }.map(\.index)
            precondition(order == (count == 2 ? [0, 1] : [2, 0, 1]))
          }
        }
      }
    }
    print("PASS: stable viewport, compact rows, front/back pairs and unique visible shows")
  }
}
'''
with tempfile.TemporaryDirectory(prefix='yina-welcome-height-') as directory:
    folder = Path(directory)
    swift, binary = folder / 'Smoke.swift', folder / 'smoke'
    swift.write_text(checks)
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-module-cache-path',
                    os.environ.get('SWIFT_MODULE_CACHE_PATH', str(folder / 'modules')),
                    str(root / 'yina/AppEnvironment.swift'), str(root / 'yina/ShowFolder.swift'),
                    str(root / 'yina/ShowCarousel.swift'), str(swift), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
