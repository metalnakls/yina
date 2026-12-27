#!/usr/bin/env python3
"""Exercise the production card artwork conversion with synthetic pixel data."""
from pathlib import Path
import os
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
fixture = '''
import Cocoa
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
func framed(_ rect: CGRect, width: Int = 960, height: Int = 540,
            known: ShowCardFraming? = nil) -> ShowFolderCardArtwork {
  let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  c.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
  c.fill(CGRect(x: 0, y: 0, width: width, height: height))
  c.setFillColor(red: 0.70, green: 0.28, blue: 0.10, alpha: 1)
  c.fill(rect)
  let image = NSImage(cgImage: c.makeImage()!, size: .zero)
  return ShowFolderCardArtwork.make(from: image, known: known)!
}

func checkCardFraming() {
  let scope = framed(CGRect(x: 0, y: 70, width: 960, height: 400))
  precondition(scope.image.height == 400 && scope.framing.y == 70 && !scope.isDark)
  let pillar = framed(CGRect(x: 120, y: 0, width: 720, height: 540))
  precondition(pillar.image.width == 720 && pillar.framing.x == 120)
  let dark = framed(.zero)
  precondition(dark.isDark && dark.image.height == 540)
  precondition(framed(.zero, known: scope.framing).image.height == 400)
  precondition(framed(.zero, width: 480, height: 270, known: scope.framing).image.height == 200)
  precondition(framed(.zero, width: 540, height: 960, known: scope.framing).image.height == 960)
  precondition(framed(CGRect(x: 0, y: 0, width: 960, height: 540), known: scope.framing).image.height == 540)
  precondition(framed(CGRect(x: 0, y: 70, width: 960, height: 470)).image.height == 540)
  precondition(framed(CGRect(x: 370, y: 70, width: 220, height: 400)).image.height == 540)
  let unchanged = ShowCardPicture().applying(to: scope.image)
  precondition(unchanged === scope.image)
  let mono = ShowCardPicture(saturation: -100).applying(to: scope.image)
  let values = mono.dataProvider!.data! as Data
  precondition(abs(Int(values[0]) - Int(values[1])) < 2 && abs(Int(values[1]) - Int(values[2])) < 2)
}
@main struct Test {
  static func main() {
    checkCardFraming()
    precondition(!ShowFolderCardArtwork.make(from: makeImage(240, 128))!.isSuitableCachedArtwork)
    precondition(!ShowFolderCardArtwork.make(from: makeImage(479, 255))!.isSuitableCachedArtwork)
    precondition(ShowFolderCardArtwork.make(from: makeImage(270, 480))!.isSuitableCachedArtwork)
    precondition(ShowFolderCardArtwork.make(from: makeImage(960, 200))!.isSuitableCachedArtwork)
    let art = ShowFolderCardArtwork.make(from: makeImage(960, 540))!
    precondition(art.image.width == 960 && art.image.height == 540)
    let data = art.image.dataProvider!.data! as Data
    precondition(data[0] != data[4], "adjacent synthetic stripes must remain distinct")
    print("PASS: low-resolution covers rejected and full-resolution pixels preserved")
  }
}
'''
with tempfile.TemporaryDirectory(prefix='yina-artwork-quality-') as directory:
    path = Path(directory)
    (path / 'test.swift').write_text(fixture)
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-module-cache-path',
                    os.environ.get('SWIFT_MODULE_CACHE_PATH', str(path / 'modules')),
                    str(repo / 'yina/AppEnvironment.swift'), str(repo / 'yina/ShowFolder.swift'),
                    str(path / 'test.swift'), '-o', str(path / 'test')], check=True)
    subprocess.run([str(path / 'test')], check=True, timeout=10)
