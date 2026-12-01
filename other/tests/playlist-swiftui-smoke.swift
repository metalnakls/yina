
@main private struct PlaylistSwiftUITest {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)

    let original = playlistRowIDs([(11, "a.mkv"), (12, "b.mkv"), (13, "a.mkv")])
    let reordered = playlistRowIDs([(13, "a.mkv"), (11, "a.mkv"), (12, "b.mkv")])
    precondition(Set(original) == Set(reordered), "mpv entry identities changed after reorder")
    precondition(original[0] != original[2], "duplicate paths lost their distinct entry identities")
    let selection: Set<PlaylistRowID> = [original[0], original[1]]
    precondition(playlistTargetIndexes(selected: selection, clicked: original[0], displayed: reordered, current: reordered) == IndexSet([1, 2]))
    precondition(playlistTargetIndexes(selected: selection, clicked: original[2], displayed: reordered, current: reordered) == IndexSet(integer: 0))
    precondition(playlistTargetIndexes(selected: selection, clicked: original[0], displayed: original, current: reordered) == nil,
                 "a stale context menu or drag must not act on new positions")
    let fallback = playlistRowIDs([(nil, "a"), (nil, "b"), (nil, "a")])
    precondition(Set(fallback).count == 3 && fallback[0] != fallback[2], "fallback identities must distinguish duplicate paths")

    let drag = playlistDragProvider(paths: ["/tmp/synthetic-a.mkv", "/tmp/synthetic-b.mkv"], rows: IndexSet([1, 2]))
    let dragTypes = Set(drag.registeredTypeIdentifiers)
    precondition(dragTypes.contains("public.file-url"), "file drag lost the standard file URL representation")
    precondition(dragTypes.contains(NSPasteboard.PasteboardType.iinaPlaylistItem.rawValue))
    precondition(dragTypes.contains(NSPasteboard.PasteboardType.nsFilenames.rawValue))

    func redPixels(progress: Double) -> Int {
      let row = PlaylistRow(id: .entry(11), filename: "a.mkv", playing: false, title: "Synthetic title", prefix: nil, progress: progress)
      let content = PlaylistRowContent(row: row, height: 30).frame(width: 240, height: 30).accentColor(.red)
      let renderer = ImageRenderer(content: content)
      renderer.scale = 2
      guard let image = renderer.cgImage else { fatalError("playlist row did not render") }
      let width = image.width, height = image.height
      var pixels = [UInt8](repeating: 0, count: width * height * 4)
      pixels.withUnsafeMutableBytes { storage in
        let context = CGContext(data: storage.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      }
      return stride(from: 0, to: pixels.count, by: 4).filter { pixels[$0] > 160 && pixels[$0 + 1] < 100 && pixels[$0 + 2] < 100 && pixels[$0 + 3] > 100 }.count
    }
    let empty = redPixels(progress: 0)
    let partial = redPixels(progress: 0.75)
    precondition(partial > empty + 500, "production SwiftUI row did not render its progress")
    print("PASS: playlist entry selection, stale actions, duplicate identities and offscreen progress row")
  }
}
