// xcrun swiftc -parse-as-library yina/SubtitleLanguagePairing.swift other/tests/subtitle-language-pairing-smoke.swift -o /tmp/yina-language-pairing-smoke
import Foundation

@main struct PairingSmoke {
  static func main() {
    typealias Candidate = SubtitleLanguagePairing.Candidate
    let tracks = [Candidate(id: 1, language: "eng", isDefault: true, isForced: false),
                  Candidate(id: 2, language: "rus", isDefault: false, isForced: false),
                  Candidate(id: 3, language: "ru", isDefault: true, isForced: true)]
    func select(_ audio: String?, _ pairs: [String: String] = [:]) -> Int? {
      SubtitleLanguagePairing.selection(audioLanguage: audio, overrides: pairs, candidates: tracks)
    }
    precondition(select("ru-RU") == 2, "Prefer full subtitles over a forced-only track")
    precondition(select("eng") == 1)
    precondition(select("rus", ["ru": "en"]) == 1, "Respect an explicit Russian audio / English subtitle pair")
    precondition(select("eng", ["ru": "en"]) == 1)
    precondition(select("rus", ["ru": "en"]) == 1, "Switching back restores the explicit pair")
    precondition(select("ru", ["ru": "off"]) == 0, "Remember an explicit off toggle")
    precondition(select("ja") == nil, "Do not invent a fallback when matching subtitles are missing")
    precondition(select(nil) == nil)
    precondition(select("und") == nil)
    precondition(select("---") == nil)
    let sidecars = tracks + [
      Candidate(id: 5, language: "en", isDefault: false, isForced: false, externalRank: 2),
      Candidate(id: 7, language: "ru", isDefault: false, isForced: false, externalRank: 1)
    ]
    // The first file failed to load. Follow matcher order, not track order.
    precondition(SubtitleLanguagePairing.selection(audioLanguage: "en", overrides: [:], candidates: sidecars) == 7)
    precondition(SubtitleLanguagePairing.selection(audioLanguage: nil, overrides: [:], candidates: sidecars) == 7)
    precondition(SubtitleLanguagePairing.selection(audioLanguage: "en", overrides: ["en": "en"], candidates: sidecars) == 5)
    precondition(SubtitleLanguagePairing.selection(audioLanguage: "en", overrides: ["en": "off"], candidates: sidecars) == 0)
    precondition(SubtitleLanguagePairing.language("fre") == "fr")
    precondition(SubtitleLanguagePairing.language("de_DE") == "de")
    precondition(TrackSelectionPolicy.firstAvailableSubtitleID([2, 3], otherSelected: 2) == 3)
    precondition(TrackSelectionPolicy.firstAvailableSubtitleID([2], otherSelected: 2) == nil)
    precondition(!TrackSelectionPolicy.canSelectSubtitle(2, otherSelected: 2))
    precondition(TrackSelectionPolicy.canSelectSubtitle(3, otherSelected: 2))
    precondition(TrackSelectionPolicy.validSecondaryID(2, primary: 2, available: [2, 3]) == 0)
    precondition(TrackSelectionPolicy.validSecondaryID(3, primary: 2, available: [2, 3]) == 3)
    precondition(TrackSelectionPolicy.validSecondaryID(3, primary: 2, available: [2]) == 0)
    print("PASS: language aliases, preferred tracks, explicit mixed-language pairs, and secondary uniqueness")
  }
}
