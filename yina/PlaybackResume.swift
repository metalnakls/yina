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
  static func loadArguments(_ load: [String], options: [String: String], key: String, seconds: Double) -> [String] {
    guard seconds.isFinite, seconds > 0,
          options["resume-playback"] == "yes", options["start"] == "none",
          options["watch-later-options"]?.split(separator: ",").contains("start") == true,
          let directory = options["watch-later-directory"], directory.hasPrefix("/"),
          Utility.playbackProgressFromWatchLater(key, in: URL(fileURLWithPath: directory)) == nil else { return load }
    return load + ["replace", "-1", "start=\(seconds)"]
  }
}
