#!/usr/bin/env python3
"""Exercise the production card artwork conversion with synthetic pixel data."""
from pathlib import Path
import os
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
source = (repo / 'yina/ShowFolder.swift').read_text()
metrics = source[source.index('private enum ShowFolderCardMetrics'):source.index('struct ShowFolderCardArtwork')]
artwork = source[source.index('struct ShowFolderCardArtwork'):source.index('private final class ShowFolderCardKeyboardSelectionRingView')]
fixture = '''
import Cocoa
// PRODUCTION
func makeImage(_ width: Int, _ height: Int) -> NSImage {
  let colorSpace = CGColorSpaceCreateDeviceRGB()
  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                          bytesPerRow: width * 4, space: colorSpace,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.setFillColor(NSColor.black.cgColor)
  context.fill(CGRect(x: 0, y: 0, width: width, height: height))
  context.setFillColor(NSColor.white.cgColor)
  for x in stride(from: 0, to: width, by: 2) {
    context.fill(CGRect(x: x, y: 0, width: 1, height: height))
  }
  return NSImage(cgImage: context.makeImage()!, size: .zero)
}
@main struct Test {
  static func main() {
    precondition(!ShowFolderCardArtwork.make(from: makeImage(240, 128))!.isSuitableCachedArtwork)
    precondition(!ShowFolderCardArtwork.make(from: makeImage(480, 255))!.isSuitableCachedArtwork)
    precondition(ShowFolderCardArtwork.make(from: makeImage(960, 200))!.isSuitableCachedArtwork)
    let art = ShowFolderCardArtwork.make(from: makeImage(960, 540))!
    precondition(art.image.width == 960 && art.image.height == 540)
    let data = art.image.dataProvider!.data! as Data
    precondition(data[0] != data[4], "adjacent synthetic stripes must remain distinct")
    print("PASS: low-resolution covers rejected and full-resolution pixels preserved")
  }
}
'''.replace('// PRODUCTION', metrics + artwork)
with tempfile.TemporaryDirectory(prefix='yina-artwork-quality-') as directory:
    path = Path(directory)
    (path / 'test.swift').write_text(fixture)
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-module-cache-path', os.environ.get('SWIFT_MODULE_CACHE_PATH', str(path / 'modules')), str(path / 'test.swift'), '-o', str(path / 'test')], check=True)
    subprocess.run([str(path / 'test')], check=True, timeout=10)
