import Foundation

enum SubtitleSearchMessage {
  case startFindingSub(String)  // sub source
  case foundSub(Int)
  case downloadingSub(Int, String)  // download count, sub source
  case downloadedSub(String)  // filename
  case cannotLogin
  case fileError
  case networkError
  case canceled
  case cannotConnect
  case timedOut
  case onlineSubQuotaExceeded(String?)

  case customWithDetail(String, String)

  var text: (title: String, detail: String?) {
    switch self {
    case .startFindingSub(let source):
      return (
        NSLocalizedString("osd.find_online_sub", comment: "Finding online subtitles..."),
        NSLocalizedString("osd.find_online_sub.source", comment: "from") + " " + source
      )

    case .foundSub(let count):
      let str = count == 0 ?
        NSLocalizedString("osd.sub_not_found", comment: "No subtitles found.") :
        String(format: NSLocalizedString("osd.sub_found", comment: "%d subtitle(s) found."), count)
      return (str, nil)

    case .downloadingSub(let count, let source):
      let str = String(format: NSLocalizedString("osd.sub_downloading", comment: "Downloading %d subtitles"), count)
      return (str, NSLocalizedString("osd.find_online_sub.source", comment: "from") + " " + source)

    case .downloadedSub(let filename):
      return (
        NSLocalizedString("osd.sub_downloaded", comment: "Subtitle downloaded"),
        filename
      )

    case .networkError:
      return (
        NSLocalizedString("osd.network_error", comment: "Network error"),
        nil
      )

    case .fileError:
      return (
        NSLocalizedString("osd.file_error", comment: "Error reading file"),
        nil
      )

    case .cannotLogin:
      return (
        NSLocalizedString("osd.cannot_login", comment: "Cannot login"),
        nil
      )

    case .canceled:
      return (
        NSLocalizedString("osd.canceled", comment: "Canceled"),
        nil
      )

    case .cannotConnect:
      return (
        NSLocalizedString("osd.cannot_connect", comment: "Cannot connect"),
        nil
      )

    case .timedOut:
      return (
        NSLocalizedString("osd.timed_out", comment: "Timed out"),
        nil
      )

    case .onlineSubQuotaExceeded(let resetTime):
      let detail: String
      if let resetTime, !resetTime.isEmpty {
        detail = String(format: NSLocalizedString("osd.sub_quota_exceeded.detail", comment: "Try again after %@"), resetTime)
      } else {
        detail = NSLocalizedString("osd.sub_quota_exceeded.detail_unknown", comment: "Try again later")
      }
      return (
        NSLocalizedString("osd.sub_quota_exceeded", comment: "Subtitle download limit reached"),
        detail
      )

    case .customWithDetail(let message, let detail):
      return (message, detail)
    }
  }
}
