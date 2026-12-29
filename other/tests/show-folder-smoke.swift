// xcrun swiftc yina/AppEnvironment.swift yina/ShowFolder.swift other/tests/show-folder-smoke.swift -o /tmp/yina-show-folder-smoke
// /tmp/yina-show-folder-smoke
import Foundation

@main struct ShowFolderSmoke {
  static func main() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let root = URL(fileURLWithPath: "/shows/Breaking Bad", isDirectory: true)
    func item(_ name: String, ageDays: Double, position: Double = 0,
              duration: Double = 100) -> ShowFolderHistoryItem {
      ShowFolderHistoryItem(url: root.appendingPathComponent(name),
                            lastPlayedAt: now.addingTimeInterval(-ageDays * 86_400),
                            position: position, duration: duration,
                            thumbnailCacheName: name)
    }

    let shows = ShowFolder.make(from: [item("S01E01.mkv", ageDays: 4),
                                       item("S03E11.mkv", ageDays: 1, position: 50)])
    precondition(ShowFolder.groupedFolderPaths(
      from: [item("S01E01.mkv", ageDays: 4), item("S03E11.mkv", ageDays: 1)],
      volumeRootPaths: []).contains(root.standardizedFileURL.path))
    precondition(shows.count == 1)
    precondition(shows[0].primaryTitle == "Breaking Bad")
    precondition(shows[0].secondaryTitle == "S03E11")
    precondition(shows[0].resumeActionLabel == "Resume S03E11")
    precondition(shows[0].resumeActionHelp ==
      "Opens S03E11 from Breaking Bad at your saved position")
    precondition(shows[0].resumeURL.lastPathComponent == "S03E11.mkv")
    precondition(shows[0].progress == 0.5)

    let tip = ShowFolderCardMetrics.standard.progressTip(for: shows[0])
    precondition(tip == [120, 133.5, 0, 1])
    for aspect in [CGFloat(9) / 16, 1, 4.0 / 3, 2.39] {
      let shape = ShowFolderCardMetrics(aspect: aspect)
      precondition(abs(shape.size.width / shape.size.height - aspect) < 0.01)
      let tip = shape.progressTip(for: shows[0])
      precondition(tip.x == Float(shape.size.width / 2) && tip.y == Float(shape.size.height) - 1.5)
    }

    let fargoRoot = URL(fileURLWithPath: "/Volumes/and/Fargo", isDirectory: true)
    let fargoItems = [
      ShowFolderHistoryItem(url: fargoRoot.appendingPathComponent("S01E10.mkv"),
                            lastPlayedAt: now.addingTimeInterval(-1), position: 0, duration: 100,
                            thumbnailCacheName: "fargo-old"),
      ShowFolderHistoryItem(url: fargoRoot.appendingPathComponent("S02E01.mkv"),
                            lastPlayedAt: now, position: 0, duration: 100,
                            thumbnailCacheName: "fargo-latest"),
    ]
    let fargo = ShowFolder.make(from: fargoItems,
                                folderPaths: [fargoRoot.standardizedFileURL.path],
                                now: now,
                                volumeRootPaths: [])
    precondition(fargo.count == 1)
    precondition(fargo[0].primaryTitle == "Fargo")
    precondition(fargo[0].secondaryTitle == "S02E01")

    let moviesRoot = URL(fileURLWithPath: NSHomeDirectory() + "/Movies/Actual Movies", isDirectory: true)
    let movieItems = [
      ShowFolderHistoryItem(url: moviesRoot.appendingPathComponent("Another Movie.mkv"),
                            lastPlayedAt: now.addingTimeInterval(-1), position: 0, duration: 100,
                            thumbnailCacheName: "movie-old"),
      ShowFolderHistoryItem(url: moviesRoot.appendingPathComponent("Apartment.mkv"),
                            lastPlayedAt: now, position: 0, duration: 100,
                            thumbnailCacheName: "apartment"),
    ]
    let movieFolderPaths = ShowFolder.groupedFolderPaths(from: movieItems, volumeRootPaths: [])
    precondition(!movieFolderPaths.contains(moviesRoot.standardizedFileURL.path))
    precondition(ShowFolder.make(from: movieItems, now: now, volumeRootPaths: []).isEmpty)

    precondition(ShowFolder.isEpisodeFileURL(URL(fileURLWithPath: "Fargo.S02E01.mkv")))
    precondition(ShowFolder.isEpisodeFileURL(URL(fileURLWithPath: "Show S01.E02.mkv")))
    precondition(ShowFolder.isEpisodeFileURL(URL(fileURLWithPath: "Show 1x02.mkv")))
    precondition(ShowFolder.isEpisodeFileURL(URL(fileURLWithPath: "Show Episode 02.mkv")))
    precondition(!ShowFolder.isEpisodeFileURL(URL(fileURLWithPath: "Apartment.mkv")))

    let mixedRoot = URL(fileURLWithPath: "/shows/Mixed", isDirectory: true)
    let mixedItems = [
      ShowFolderHistoryItem(url: mixedRoot.appendingPathComponent("S01E01.mkv"),
                            lastPlayedAt: now, position: 0, duration: 100,
                            thumbnailCacheName: "episode"),
      ShowFolderHistoryItem(url: mixedRoot.appendingPathComponent("Movie.mkv"),
                            lastPlayedAt: now, position: 0, duration: 100,
                            thumbnailCacheName: "movie"),
    ]
    precondition(!ShowFolder.groupedFolderPaths(from: mixedItems, volumeRootPaths: [])
      .contains(mixedRoot.standardizedFileURL.path))

    precondition(ShowFolder.make(from: [item("Movie.mkv", ageDays: 1)]).isEmpty)
    precondition(ShowFolder.make(from: [item("S01E01.mkv", ageDays: 61),
                                        item("S01E02.mkv", ageDays: 62)], now: now).isEmpty)
    precondition(ShowFolder.make(from: [item("S01E01.mkv", ageDays: 59),
                                        item("S01E02.mkv", ageDays: 61)], now: now).count == 1)

    let shareRoot = URL(fileURLWithPath: "/Volumes/and", isDirectory: true)
    let shareRootItems = [
      ShowFolderHistoryItem(url: shareRoot.appendingPathComponent("Superbad.mkv"),
                            lastPlayedAt: now, position: 0, duration: 100,
                            thumbnailCacheName: "superbad"),
      ShowFolderHistoryItem(url: shareRoot.appendingPathComponent("Other.mkv"),
                            lastPlayedAt: now.addingTimeInterval(-1), position: 0, duration: 100,
                            thumbnailCacheName: "other"),
    ]
    precondition(ShowFolder.isVolumeRootPath("/Volumes/and"))
    precondition(ShowFolder.make(from: shareRootItems).isEmpty)

    let suite = "ShowFolderSmoke-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let cachedPaths = Set([shows[0].folderURL.standardizedFileURL.path])
    ShowFolderSnapshotStore.save(cachedPaths, defaults: defaults)
    precondition(ShowFolderSnapshotStore.load(defaults: defaults) == cachedPaths)
    ShowFolderSnapshotStore.save(shows, defaults: defaults)
    precondition(ShowFolderSnapshotStore.loadCards(now: now, defaults: defaults) == shows)
    // Older snapshots mixed a standalone recent file in with the shows.
    let key = "YINAWelcomeShelfCardsV1"
    let data = defaults.data(forKey: key)!
    var records = try! PropertyListSerialization.propertyList(from: data, format: nil) as! [[String: Any]]
    var standalone = records[0]
    standalone["isFolder"] = false
    records.insert(standalone, at: 0)
    defaults.set(try! PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0),
                 forKey: key)
    precondition(ShowFolderSnapshotStore.loadCards(now: now, defaults: defaults) == shows)
    func launch(_ stamp: Date) -> [ShowFolder] {
      ShowFolderSnapshotStore.loadCards(now: now, matching: stamp, defaults: defaults)
    }
    let updated = now.addingTimeInterval(1)
    precondition(launch(now).isEmpty, "Unverified legacy snapshot")
    let next = item("S03E12.mkv", ageDays: 0)
    let stop = ShowFolder.episodeCard(folderURL: root, latest: item("S03E12.mkv", ageDays: 0, position: 72))
    for checkpointFirst in [true, false] {
      ShowFolderSnapshotStore.save(shows, historyDate: now, defaults: defaults)
      precondition(launch(now) == shows && launch(updated).isEmpty)
      if checkpointFirst {
        ShowFolderSnapshotStore.checkpoint(stop, defaults: defaults)
        precondition(launch(now).isEmpty, "New episode published against old history")
      }
      ShowFolderSnapshotStore.reconcile([next], historyDate: updated, dismissals: [:], defaults: defaults)
      if !checkpointFirst { ShowFolderSnapshotStore.checkpoint(stop, defaults: defaults) }
      precondition(launch(updated) == [stop], "Archive and checkpoint writes have to commute")
      ShowFolderSnapshotStore.reconcile([next], historyDate: updated, dismissals: [root.path: now], defaults: defaults)
      ShowFolderSnapshotStore.checkpoint(stop, defaults: defaults)
      precondition(launch(updated).isEmpty, "Late close revived a dismissed episode")
    }
    print("PASS: only episode-pattern folders become shows; cards use the correct hierarchy and resume progress.")
  }
}
