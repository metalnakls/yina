// xcrun swiftc -parse-as-library other/tests/file-open-architecture-smoke.swift -o /tmp/yina-file-open-architecture-smoke
// /tmp/yina-file-open-architecture-smoke
import Foundation

@main struct FileOpenArchitectureSmoke {
  static func main() throws {
    let playerCore = try String(contentsOfFile: "yina/PlayerCore.swift", encoding: .utf8)
    func body(from signature: String, to nextSignature: String) -> Substring {
      let start = playerCore.range(of: signature)!.lowerBound
      let end = playerCore[start...].range(of: nextSignature)!.lowerBound
      return playerCore[start..<end]
    }

    let open = body(from: "private func openMainWindow", to: "private func prepareWindowLoad")
    let begin = open.range(of: "transport.beginOpen(")!.lowerBound
    let window = open.range(of: "let _ = mainWindow.window")!.lowerBound
    let ready = open.range(of: "mpv.whenRenderingReady")!.lowerBound
    let submit = open.range(of: "self.prepareWindowLoad(")!.lowerBound
    let present = open.range(of: "presentOpeningWindow(url)")!.lowerBound
    precondition(begin < window && window < present && present < ready && ready < submit)

    let started = body(from: "func fileStarted(", to: "private func loadPlaybackExtras")
    precondition(!started.contains("NowPlayingInfoManager") && !started.contains("backgroundQueue.async"))
    let output = body(from: "func notifyWindowVideoSizeChanged()", to: "func updateObservedPlayback(")
    let readyOnce = output.range(of: "if becameReady {")!.lowerBound
    let playback = output[readyOnce...].range(of: "runTransport()")!.upperBound
    precondition(output[playback...].contains("loadPlaybackExtras(for:"))
    print("PASS: initial media loading starts after AppKit player-window setup.")
  }
}
