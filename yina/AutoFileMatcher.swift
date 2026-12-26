//
//  AutoFileMatcher.swift
//  yina
//
//  Created by lhc on 7/7/2017.
//  Copyright © 2017 lhc. All rights reserved.
//

import Foundation

class AutoFileMatcher {

  weak private var player: PlayerCore!
  var ticket: Int

  private let fm = FileManager.default
  private let searchOptions: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants]

  private var currentFolder: URL!
  private var filesGroupedByMediaType: [MPVTrack.TrackType: [FileInfo]] = [.video: [], .audio: [], .sub: []]
  private var videosGroupedBySeries: [String: [FileInfo]] = [:]
  private var subtitles: [FileInfo] = []
  private var subsGroupedBySeries: [String: [FileInfo]] = [:]
  private var unmatchedVideos: [FileInfo] = []
  private var matches: [String: [URL]] = [:]

  struct Result {
    let videos: [FileInfo]
    let subtitles: [FileInfo]
    let matches: [String: [URL]]
  }

  private let subsystem: Logger.Subsystem

  private func log(_ message: @autoclosure () -> String, level: Logger.Level = .debug) {
    Logger.log(message, level: level, subsystem: subsystem)
  }

  init(player: PlayerCore, ticket: Int) {
    self.player = player
    self.ticket = ticket
    subsystem = Logger.makeSubsystem("fmatcher\(player.playerNumber)", ["square.stack.3d.up"])
  }

  /// checkTicket
  private func checkTicket() throws {
    try player.checkTicket(ticket)
  }

  private var mediaFiles: [FileInfo] {
    filesGroupedByMediaType[.video]!
  }

  private var mediaFilesForSubtitleMatching: [FileInfo] {
    mediaFiles.sorted {
      if $0.filename.count == $1.filename.count {
        return $0.filename.localizedStandardCompare($1.filename) == .orderedAscending
      }
      return $0.filename.count > $1.filename.count
    }
  }

  private func getAllMediaFiles() throws -> [URL] {
    // get all files in current directory
    guard let files = try? fm.contentsOfDirectory(at: currentFolder, includingPropertiesForKeys: [.isDirectoryKey],
                                                  options: searchOptions) else { return [] }

    log("Getting all media files...")
    // group by extension
    for file in files {
      try checkTicket()
      if let mediaType = Utility.mediaType(forExtension: file.pathExtension), !file.isExistingDirectory {
        filesGroupedByMediaType[mediaType]!.append(FileInfo(file))
      }
    }

    log("Got all media files, video=\(filesGroupedByMediaType[.video]!.count), audio=\(filesGroupedByMediaType[.audio]!.count)")

    // natural sort
    filesGroupedByMediaType[.video]!.sort { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
    filesGroupedByMediaType[.audio]!.sort { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
    return files
  }

  private func getAllPossibleSubs(currentFiles: [URL]) throws -> [FileInfo] {
    try checkTicket()
    log("Getting all sub files...")

    // search subs
    let subExts = Utility.supportedFileExt[.sub]!
    var subDirs: [URL] = []

    // search subs in other directories
    let rawUserDefinedSearchPaths = Preference.string(for: .subAutoLoadSearchPath) ?? "./*"
    let userDefinedSearchPaths = rawUserDefinedSearchPaths.components(separatedBy: ":").filter { !$0.isEmpty }
    for path in userDefinedSearchPaths {
      var p = path
      // handle `~`
      if path.hasPrefix("~") {
        p = NSString(string: path).expandingTildeInPath
      }
      if path.hasSuffix("/") { p.deleteLast(1) }
      // only check wildcard at the end
      let hasWildcard = path.hasSuffix("/*")
      if hasWildcard { p.deleteLast(2) }
      // handle absolute paths
      let pathURL = path.hasPrefix("/") || path.hasPrefix("~") ? URL(fileURLWithPath: p, isDirectory: true) : currentFolder.appendingPathComponent(p, isDirectory: true)
      try checkTicket()
      if hasWildcard {
        let contents: [URL]
        if pathURL.standardizedFileURL.path == currentFolder.standardizedFileURL.path {
          contents = currentFiles
        } else {
          contents = (try? fm.contentsOfDirectory(at: pathURL, includingPropertiesForKeys: [.isDirectoryKey],
                                                  options: searchOptions)) ?? []
        }
        subDirs.append(contentsOf: contents.filter { $0.isExistingDirectory })
      } else {
        subDirs.append(pathURL)
      }
    }

    // The playlist pass already collected subtitles in the media directory.
    var visited = Set([currentFolder.standardizedFileURL.path])
    subDirs = subDirs.filter { visited.insert($0.standardizedFileURL.path).inserted }
    log("Searching subtitles from \(subDirs.count) directories...")
    log("\(subDirs)", level: .verbose)
    // get all possible sub files
    var subtitles = filesGroupedByMediaType[.sub]!
    for subDir in subDirs {
      try checkTicket()
      if let contents = try? fm.contentsOfDirectory(at: subDir, includingPropertiesForKeys: [.isDirectoryKey], options: searchOptions) {
        subtitles.append(contentsOf: contents.compactMap { subExts.contains($0.pathExtension.lowercased()) && !$0.isExistingDirectory ? FileInfo($0) : nil })
      }
    }

    // Directory enumeration order varies across volumes. Preserve the later
    // priority pass, breaking equal names by their full path.
    subtitles.sort {
      let order = $0.filename.localizedStandardCompare($1.filename)
      return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
    }
    log("Got \(subtitles.count) subtitles")
    return subtitles
  }

  private func matchVideoAndSubSeries() throws -> [String: String] {
    // A Levenshtein distance cannot be smaller than the length difference.
    // Keep only each side's closest candidate instead of a full distance matrix.
    // Preserve the original traversal order on equal distances. Dictionary.filter
    // builds a new hash table whose iteration order may differ.
    let videos = videosGroupedBySeries.compactMap { prefix, files -> (prefix: String, length: Int)? in
      guard files.count > 2 else { return nil }
      return (prefix, prefix.count)
    }
    let subs = subsGroupedBySeries.keys.map { (prefix: $0, length: $0.count) }
    var closestVideoForSub: [String: (prefix: String, distance: UInt)] = [:]
    var closestSubForVideo: [String: (prefix: String, distance: UInt)] = [:]

    log("Matching video and sub series...")
    for sub in subs {
      try checkTicket()
      for (index, video) in videos.enumerated() {
        if index.isMultiple(of: 64) { try checkTicket() }
        let lowerBound = UInt(abs(sub.length - video.length))
        let subBest = closestVideoForSub[sub.prefix]?.distance ?? .max
        let videoBest = closestSubForVideo[video.prefix]?.distance ?? .max
        if lowerBound >= subBest && lowerBound >= videoBest { continue }
        let distance = ObjcUtils.levDistance(video.prefix, and: sub.prefix)
        if distance < subBest {
          closestVideoForSub[sub.prefix] = (video.prefix, distance)
        }
        if distance < videoBest {
          closestSubForVideo[video.prefix] = (sub.prefix, distance)
        }
      }
    }
    log("Calculated editing distance")

    var matchedPrefixes: [String: String] = [:]  // video: sub
    for video in videos {
      try checkTicket()
      guard let best = closestSubForVideo[video.prefix] else { continue }
      let threshold = UInt(Double(video.length + best.prefix.count) * 0.6)
      if closestVideoForSub[best.prefix]?.prefix == video.prefix && best.distance < threshold {
        matchedPrefixes[video.prefix] = best.prefix
        log("Matched \(video.prefix) with \(best.prefix)")
      }
    }

    log("Finished matching")
    return matchedPrefixes
  }

  private func matchSubs(withMatchedSeries matchedPrefixes: [String: String]) throws {
    log("Matching subs with matched series, prefixes=\(matchedPrefixes.count)...")

    // get auto load option
    let subAutoLoadOption: Preference.YINAAutoLoadAction = Preference.enum(for: .subAutoLoadYINA)
    guard subAutoLoadOption != .disabled else { return }

    // Match more specific filenames first so a prefix cannot claim their subtitles.
    for video in mediaFilesForSubtitleMatching {
      var matchedSubs = Set<FileInfo>()
      log("Matching for \(video.filename)")

      // match video and sub if both are the closest one to each other
      if subAutoLoadOption.shouldLoadSubsMatchedByYINA() {
        log("Matching by yina...", level: .verbose)
        // is in series
        if !video.prefix.isEmpty, let matchedSubPrefix = matchedPrefixes[video.prefix] {
          // find sub with same name
          for sub in subtitles {
            guard let vn = video.nameInSeries, let sn = sub.nameInSeries else { continue }
            var nameMatched: Bool
            if let vnInt = Int(vn), let snInt = Int(sn) {
              nameMatched = vnInt == snInt
            } else {
              nameMatched = vn == sn
            }
            if nameMatched {
              log("Matched \(video.filename)(\(vn)) and \(sub.filename)(\(sn)) ...", level: .verbose)
              video.relatedSubs.append(sub)
              if sub.prefix == matchedSubPrefix {
                try checkTicket()
                matches[video.path, default: []].append(sub.url)
                sub.isMatched = true
                matchedSubs.insert(sub)
              }
            }
          }
        }
        log("Finished", level: .verbose)
      }

      // add subs that contains video name
      if subAutoLoadOption.shouldLoadSubsContainingVideoName() {
        log("Matching subtitles containing video name...", level: .verbose)
        try subtitles.filter {
          $0.filename.contains(video.filename) && !$0.isMatched
        }.forEach { sub in
          try checkTicket()
          log("Matched \(sub.filename) and \(video.filename)", level: .verbose)
          matches[video.path, default: []].append(sub.url)
          sub.isMatched = true
          matchedSubs.insert(sub)
        }
        log("Finished", level: .verbose)
      }

      // if no match
      if matchedSubs.isEmpty {
        log("No matched sub for this file")
        unmatchedVideos.append(video)
      } else {
        log("Matched \(matchedSubs.count) subtitles")
      }

      // move the sub to front if it contains priority strings
      if let priorString = Preference.string(for: .subAutoLoadPriorityString), !matchedSubs.isEmpty {
        log("Moving sub containing priority strings...", level: .verbose)
        let stringList = priorString
          .components(separatedBy: ",")
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
          .filter { !$0.isEmpty }
        // find the min occurrence count first
        var minOccurrences = Int.max
        matchedSubs.forEach { sub in
          sub.priorityStringOccurrences = stringList.reduce(0, { $0 + sub.filename.countOccurrences(of: $1, in: nil) })
          if sub.priorityStringOccurrences < minOccurrences {
            minOccurrences = sub.priorityStringOccurrences
          }
        }
        try checkTicket()
        let preferred = Set(matchedSubs.filter { $0.priorityStringOccurrences > minOccurrences }.map(\.url))
        if !preferred.isEmpty, let urls = matches[video.path] {
          matches[video.path] = urls.filter { preferred.contains($0) } + urls.filter { !preferred.contains($0) }
        }
        log("Finished", level: .verbose)
      }
    }

    try checkTicket()
  }

  private func forceMatchUnmatchedVideos() throws {
    let unmatchedSubs = subtitles.filter { !$0.isMatched }
    guard unmatchedVideos.count * unmatchedSubs.count < 100 * 100 else {
      log("Stopped force matching subs - too many files", level: .warning)
      return
    }

    log("Force matching unmatched videos, video=\(unmatchedVideos.count), sub=\(unmatchedSubs.count)...")
    guard !unmatchedVideos.isEmpty, !unmatchedSubs.isEmpty else { return }
    // Keep only candidate indices. FileInfo objects must never retain each
    // other through the distance computation, even when checkTicket throws.
    var subBest = Array(repeating: UInt.max, count: unmatchedSubs.count)
    var videoBest = Array(repeating: UInt.max, count: unmatchedVideos.count)
    var candidates = Array(repeating: [Int](), count: unmatchedVideos.count)
    for (s, sub) in unmatchedSubs.enumerated() {
      for (v, video) in unmatchedVideos.enumerated() {
        try checkTicket()
        let threshold = UInt(Double(video.filename.count + sub.filename.count) * 0.6)
        let distance = ObjcUtils.levDistance(video.prefix, and: sub.prefix) +
          ObjcUtils.levDistance(video.suffix, and: sub.suffix)
        guard distance < threshold else { continue }
        subBest[s] = min(subBest[s], distance)
        if distance < videoBest[v] {
          videoBest[v] = distance
          candidates[v].removeAll(keepingCapacity: true)
        }
        if distance == videoBest[v] { candidates[v].append(s) }
      }
    }
    for (v, video) in unmatchedVideos.enumerated() {
      try checkTicket()
      for s in candidates[v] where subBest[s] == videoBest[v] {
        matches[video.path, default: []].append(unmatchedSubs[s].url)
      }
    }
  }

  func startMatching(for url: URL) throws -> Result {
    try checkTicket()
    currentFolder = url.deletingLastPathComponent()
    let currentFiles = try getAllMediaFiles()
    subtitles = try getAllPossibleSubs(currentFiles: currentFiles)
    try checkTicket()
    player.addFolderFilesToPlaylist(mediaFiles.map(\.path), currentPath: url.path, ticket: ticket)

    if !subtitles.isEmpty && !mediaFiles.isEmpty {
      videosGroupedBySeries = FileGroup.group(files: mediaFiles).flatten()
      subsGroupedBySeries = FileGroup.group(files: subtitles).flatten()
      try matchSubs(withMatchedSeries: matchVideoAndSubSeries())
      try forceMatchUnmatchedVideos()
    }
    try checkTicket()
    return Result(videos: mediaFiles, subtitles: subtitles, matches: matches)
  }
}
