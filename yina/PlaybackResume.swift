import Foundation

enum PlaybackResume {
  static func lastPosition(for url: URL) -> Double? {
    guard url.isFileURL,
          Preference.url(for: .iinaLastPlayedFilePath)?.standardizedFileURL == url.standardizedFileURL else { return nil }
    let seconds = Preference.double(for: .iinaLastPlayedFilePosition)
    return seconds.isFinite && seconds > 0 ? seconds : nil
  }

  /// Never override an explicit start, disabled resume, or a valid native
  /// bookmark (including an intentional rewind to zero).
  static func shouldResume(options: [String: String], key: String) -> Bool {
    guard options["resume-playback"] == "yes", options["start"] == "none",
          options["watch-later-options"]?.split(separator: ",").contains("start") == true,
          let directory = options["watch-later-directory"], directory.hasPrefix("/") else { return false }
    return Utility.playbackProgressFromWatchLater(key, in: URL(fileURLWithPath: directory)) == nil
  }
}
