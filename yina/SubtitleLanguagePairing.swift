import Foundation

/// Language matching is independent of track IDs, which change between files.
enum SubtitleLanguagePairing {
  struct Candidate {
    let id: Int
    let language: String?
    let isDefault: Bool
    let isForced: Bool
    var externalRank: Int? = nil
  }

  static func language(_ value: String?) -> String? {
    guard var value = value?.lowercased().replacingOccurrences(of: "_", with: "-"),
          !value.isEmpty, value != "und" else { return nil }
    let bibliographic = ["fre": "fra", "ger": "deu", "dut": "nld", "chi": "zho",
                         "cze": "ces", "gre": "ell", "rum": "ron", "slo": "slk", "wel": "cym"]
    guard let first = value.split(separator: "-").first else { return nil }
    let base = String(first)
    if let replacement = bibliographic[base] { value = replacement }
    return Locale.Language(identifier: value).languageCode?.identifier(.alpha2) ?? base
  }

  static func selection(audioLanguage: String?, overrides: [String: String],
                        candidates: [Candidate]) -> Int? {
    let audio = language(audioLanguage)
    let saved = audio.flatMap { overrides[$0] }
    if saved == "off" { return 0 }
    // An explicit language pair wins. Otherwise the first successful match
    // takes priority over an embedded track, even when the audio is untagged.
    if saved == nil, let first = candidates.filter({ $0.externalRank != nil }).min(by: {
      ($0.externalRank ?? .max) < ($1.externalRank ?? .max)
    }) { return first.id }
    guard let desired = language(saved) ?? audio else { return nil }
    return candidates.filter { language($0.language) == desired }.sorted {
      if $0.isForced != $1.isForced { return !$0.isForced }
      if $0.externalRank != $1.externalRank { return ($0.externalRank ?? .max) < ($1.externalRank ?? .max) }
      if $0.isDefault != $1.isDefault { return $0.isDefault }
      return $0.id < $1.id
    }.first?.id
  }
}

/// Track IDs are file-local. Keep selection rules independent of AppKit and mpv
/// so menus, sidebars, and the playback core agree on subtitle uniqueness.
enum TrackSelectionPolicy {
  static func firstAvailableSubtitleID(_ ids: [Int], otherSelected: Int?) -> Int? {
    ids.first { canSelectSubtitle($0, otherSelected: otherSelected) }
  }

  static func canSelectSubtitle(_ candidate: Int, otherSelected: Int?) -> Bool {
    candidate > 0 && candidate != otherSelected
  }

  static func validSecondaryID(_ selected: Int?, primary: Int?, available: Set<Int>) -> Int {
    guard let selected, selected > 0, selected != primary, available.contains(selected) else { return 0 }
    return selected
  }
}
