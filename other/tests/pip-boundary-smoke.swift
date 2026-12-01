import Cocoa
import YINAPiPBridge

// Compile the actual Swift importer surface, including the subclass initializer
// and each delegate callback used by MainWindowController.
final class PiPBoundaryController: PIPViewController {}
final class PiPBoundaryDelegate: NSObject, PIPViewControllerDelegate {
  func pipWillClose(_ pip: PIPViewController) {}
  func pipDidClose(_ pip: PIPViewController) {}
  func pipActionPlay(_ pip: PIPViewController) {}
  func pipActionPause(_ pip: PIPViewController) {}
  func pipActionStop(_ pip: PIPViewController) {}
  func pipAction(_ pip: PIPViewController, skipInterval: TimeInterval) {}
}
func checkImportedSurface(_ controller: PiPBoundaryController, _ delegate: PiPBoundaryDelegate, _ video: NSViewController) {
  controller.delegate = delegate
  controller.playing = true
  controller.aspectRatio = .init(width: 16, height: 9)
  controller.replacementWindow = nil
  controller.replacementRect = .zero
  controller.presentAsPicture(inPicture: video)
  controller.updatePlaybackState { state in
    state.contentDuration = 1
    state.contentType = 1
    state.setPlaybackRate(1, elapsedTime: 0, timeControlStatus: 2)
  }
}
