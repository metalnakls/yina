//
//  ThumbnailCache.swift
//  yina
//
//  Created by lhc on 14/6/2017.
//  Copyright © 2017 lhc. All rights reserved.
//

import Cocoa
import ImageIO
import UniformTypeIdentifiers

fileprivate let subsystem = Logger.makeSubsystem("thumbcache", ["photo.stack"])

class ThumbnailCache {
  private typealias CacheVersion = UInt8
  private typealias FileSize = UInt64
  private typealias FileTimestamp = Int64

  private static let version: CacheVersion = 4
  // An older Welcome JPEG can still be shown while its original is offline.
  // Version 5 records that the decoder had the chance to preserve HDR.
  private static let cardVersion: CacheVersion = 5
  
  private static let sizeofMetadata = MemoryLayout<CacheVersion>.size + MemoryLayout<FileSize>.size + MemoryLayout<FileTimestamp>.size

  private static let imageProperties: [NSBitmapImageRep.PropertyKey: Any] = [
    .compressionFactor: 0.75
  ]
  
  private static func log(_ message: @autoclosure () -> String, level: Logger.Level = .debug) {
    Logger.log(message, level: level, subsystem: subsystem)
  }

  static func fileExists(forName name: String) -> Bool {
    return FileManager.default.fileExists(atPath: urlFor(name).path)
  }

  static func fileIsCached(forName name: String, forVideo videoPath: URL?,
                           allowUnavailableVideo: Bool = false, requireCurrentFormat: Bool = false) -> Bool {
    if requireCurrentFormat {
      guard let file = try? FileHandle(forReadingFrom: urlFor(name)) else { return false }
      defer { file.closeFile() }
      guard file.read(type: CacheVersion.self) == version else { return false }
    }
    guard let videoPath, let cached = cachedMetadata(forName: name) else { return false }
    guard let videoMetadata = metadata(forVideo: videoPath) else {
      // Welcome snapshots remain useful when their network volume is disconnected.
      return allowUnavailableVideo
    }
    return cached == videoMetadata
  }

  /// Copy only a requested welcome preview, preserving existing yina cache entries.
  /// Call on the artwork queue: checking video metadata may touch a network volume.
  @discardableResult
  static func importLegacyPreview(forName name: String, forVideo videoURL: URL?,
                                  sourceDirectory: URL? = AppEnvironment.legacyThumbnailCacheURL,
                                  destinationDirectory: URL = Utility.thumbnailCacheURL) -> Bool {
    guard !AppEnvironment.isCleanStart, let sourceDirectory,
          !name.isEmpty, name != ".", name != "..", !name.contains("/"),
          let videoURL else { return false }
    let fm = FileManager.default
    let destination = destinationDirectory.appendingPathComponent(name)
    guard !fm.fileExists(atPath: destination.path) else { return false }
    let source = sourceDirectory.appendingPathComponent(name)
    guard let cached = cachedMetadata(at: source) else { return false }
    if let expected = metadata(forVideo: videoURL), cached != expected { return false }
    // The cache key comes from the saved card. Offline media cannot be restatted,
    // but its previously generated preview can still represent that same card.
    do {
      try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
      try fm.copyItem(at: source, to: destination)
      CacheManager.shared.needsRefresh = true
      return true
    } catch {
      log("Could not import a cached IINA preview: \(error.localizedDescription)", level: .warning)
      return false
    }
  }

  /// Recovers a pre-bookmark history entry after a Finder rename. Requiring one
  /// exact metadata match avoids redirecting a stale card to an unrelated file.
  static func uniquelyRenamedVideo(forName name: String, originalURL: URL) -> URL? {
    guard originalURL.isFileURL,
          let expected = cachedMetadata(forName: name),
          let siblings = try? FileManager.default.contentsOfDirectory(
            at: originalURL.deletingLastPathComponent(),
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return nil }

    let originalExtension = originalURL.pathExtension.lowercased()
    var match: URL?
    for candidate in siblings where candidate.pathExtension.lowercased() == originalExtension {
      guard metadata(forVideo: candidate) == expected else { continue }
      guard match == nil else { return nil }
      match = candidate
    }
    return match
  }

  private struct Metadata: Equatable {
    let size: FileSize
    let timestamp: FileTimestamp
  }

  private static func metadata(forVideo url: URL) -> Metadata? {
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey,
                                                          .contentModificationDateKey]),
          values.isRegularFile == true,
          let size = values.fileSize,
          let modificationDate = values.contentModificationDate else { return nil }
    return Metadata(size: FileSize(size),
                    timestamp: FileTimestamp(modificationDate.timeIntervalSince1970))
  }

  private static func cachedMetadata(forName name: String) -> Metadata? {
    cachedMetadata(at: urlFor(name))
  }

  private static func cachedMetadata(at url: URL) -> Metadata? {
    guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { file.closeFile() }
    guard let cacheVersion = file.read(type: CacheVersion.self), [2, version, cardVersion].contains(cacheVersion),
          let size = file.read(type: FileSize.self),
          let timestamp = file.read(type: FileTimestamp.self) else { return nil }
    return Metadata(size: size, timestamp: timestamp)
  }

  /// Write thumbnail cache to file.
  /// This method is expected to be called when the file doesn't exist.
  static func write(_ thumbnails: [FFThumbnail], forName name: String, forVideo videoPath: URL?,
                    cardArtwork: Bool = false) {
    log("Writing thumbnail cache...")

    guard Preference.integer(for: .maxThumbnailPreviewCacheSize) > 0 else { return }
    guard let videoPath, let metadata = metadata(forVideo: videoPath) else {
      log("Cannot get video file attributes", level: .error)
      return
    }

    // Coalesce all data into a single write to reduce I/O syscalls
    var outputData = Data()

    // version
    outputData.append(Data(bytesOf: cardArtwork ? cardVersion : version))
    // file size
    outputData.append(Data(bytesOf: metadata.size))
    // modified date
    outputData.append(Data(bytesOf: metadata.timestamp))

    // data blocks
    for tb in thumbnails {
      let timestampData = Data(bytesOf: tb.realTime)
      guard let cgImage = tb.image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        log("Cannot resolve thumbnail image.", level: .error)
        return
      }
      let imageData: Data
      if cardArtwork, cgImage.colorSpace?.isHDR() == true || cgImage.contentHeadroom > 1 {
        // Store only the one dedicated frame as a 10-bit HDR image. Never
        // silently replace it with a permanently clipped JPEG.
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else { return }
        let properties: [CFString: Any] = [kCGImageDestinationEncodeRequest: kCGImageDestinationEncodeToISOHDR,
                                           kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        imageData = data as Data
      } else if let data = NSBitmapImageRep(cgImage: cgImage).representation(
        using: .jpeg, properties: cardArtwork ? [.compressionFactor: 0.93] : imageProperties) {
        imageData = data
      } else {
        log("Cannot encode thumbnail image.", level: .error)
        return
      }
      let headroom: Float = max(1, cgImage.contentHeadroom)
      let headroomData = Data(bytesOf: headroom)
      let blockLength = Int64(timestampData.count + headroomData.count + imageData.count)
      outputData.append(Data(bytesOf: blockLength))
      outputData.append(timestampData)
      outputData.append(headroomData)
      outputData.append(imageData)
    }

    do {
      try CacheManager.shared.write(outputData, to: urlFor(name))
      log("Finished writing thumbnail cache.")
    } catch {
      log("Cannot write thumbnail cache: \(error.localizedDescription)", level: .error)
    }
  }

  /// A second close at the same checkpoint needs no decode or rewrite.
  static func cardPosition(forName name: String) -> Double? {
    guard !name.contains("/"), let file = try? FileHandle(forReadingFrom: urlFor(name)) else { return nil }
    defer { file.closeFile() }
    guard file.read(type: CacheVersion.self) == cardVersion else { return nil }
    let eof = file.seekToEndOfFile()
    guard eof > UInt64(sizeofMetadata) else { return nil }
    file.seek(toFileOffset: UInt64(sizeofMetadata))
    return readFrameHeader(from: file, version: cardVersion, eof: eof)?.timestamp
  }

  /// Bootstrap an older shelf that predates saved framing. Read just the
  /// local image header without decoding pixels or touching the movie URL.
  static func cardDimensions(forName name: String) -> (width: Int, height: Int)? {
    guard !name.contains("/"), let file = try? FileHandle(forReadingFrom: urlFor(name)) else { return nil }
    defer { file.closeFile() }
    let eof = file.seekToEndOfFile()
    file.seek(toFileOffset: 0)
    guard eof > UInt64(sizeofMetadata),
          let v = file.read(type: CacheVersion.self), [2, version, cardVersion].contains(v) else { return nil }
    file.seek(toFileOffset: UInt64(sizeofMetadata))
    guard let header = readFrameHeader(from: file, version: v, eof: eof) else { return nil }
    let data = file.readData(ofLength: min(header.dataLength, 64 * 1024))
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
          let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
    return (width, height)
  }

  /// Read a single preview from the cache without keeping the whole catalog.
  ///
  /// `read(forName:)` decodes every thumbnail in the file and returns them all.
  /// A 101-frame cache costs megabytes once decoded, so a caller that only needs
  /// one frame must not hold the rest.
  ///
  /// - Parameter name:       cache file name.
  /// - Parameter targetTime: when set, return the frame nearest this time.
  /// - Parameter maximumDistance: reject a stale frame farther from the requested time.
  /// - Returns: the requested preview, or `nil` when the file cannot be read.
  static func readOne(forName name: String, nearest targetTime: Double? = nil,
                      maximumDistance: Double? = nil) -> NSImage? {
    readOneFrame(forName: name, nearest: targetTime, maximumDistance: maximumDistance)?.image
  }

  static func readOneFrame(forName name: String, nearest targetTime: Double? = nil,
                           maximumDistance: Double? = nil) -> (image: NSImage, position: Double, preservesHDR: Bool)? {
    guard targetTime?.isFinite != false,
          maximumDistance.map({ $0.isFinite && $0 >= 0 && targetTime != nil }) != false else { return nil }
    let pathURL = urlFor(name)
    guard let file = try? FileHandle(forReadingFrom: pathURL) else { return nil }
    defer { file.closeFile() }
    let eof = file.seekToEndOfFile()
    file.seek(toFileOffset: 0)
    guard eof >= UInt64(sizeofMetadata),
          let cacheVersion = file.read(type: CacheVersion.self), [2, version, cardVersion].contains(cacheVersion) else { return nil }
    file.seek(toFileOffset: UInt64(sizeofMetadata))

    var selected: FrameHeader?
    while file.offsetInFile < eof {
      guard let header = readFrameHeader(from: file, version: cacheVersion, eof: eof) else {
        deleteCacheFile(at: pathURL)
        return nil
      }
      if selected == nil || (targetTime.map { abs(header.timestamp - $0) < abs(selected!.timestamp - $0) } ?? false) {
        selected = header
      }
      // Image payloads are skipped, so only the chosen frame is decoded.
      file.seek(toFileOffset: header.dataOffset + UInt64(header.dataLength))
    }
    guard let selected else { return nil }
    if let targetTime, let maximumDistance,
       abs(selected.timestamp - targetTime) > maximumDistance { return nil }
    file.seek(toFileOffset: selected.dataOffset)
    guard let image = decodeImage(file.readData(ofLength: selected.dataLength), headroom: selected.headroom) else {
      deleteCacheFile(at: pathURL)
      return nil
    }
    return (image, selected.timestamp, cacheVersion == cardVersion)
  }

  private struct FrameHeader {
    let timestamp: Double
    let headroom: Float
    let dataOffset: UInt64
    let dataLength: Int
  }

  private static func readFrameHeader(from file: FileHandle, version: CacheVersion, eof: UInt64) -> FrameHeader? {
    guard let length = file.read(type: Int64.self),
          let timestamp = file.read(type: Double.self), timestamp.isFinite else { return nil }
    let headroom: Float
    if version >= 3 {
      guard let value = file.read(type: Float.self), value.isFinite, value >= 1 else { return nil }
      headroom = value
    } else {
      headroom = 1
    }
    let headerSize = MemoryLayout<Double>.size + (version >= 3 ? MemoryLayout<Float>.size : 0)
    let offset = file.offsetInFile
    guard length > Int64(headerSize), offset <= eof,
          UInt64(length - Int64(headerSize)) <= eof - offset else { return nil }
    return FrameHeader(timestamp: timestamp, headroom: headroom,
                       dataOffset: offset, dataLength: Int(length) - headerSize)
  }

  private static func decodeImage(_ data: Data, headroom: Float) -> NSImage? {
    let options = [kCGImageSourceShouldAllowFloat: true,
                   kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let decoded = CGImageSourceCreateImageAtIndex(source, 0, options) else { return nil }
    let tagged = headroom > 1 ? CGImageCreateCopyWithContentHeadroom(headroom, decoded) ?? decoded : decoded
    return NSImage(cgImage: tagged, size: .zero)
  }

  /// Read thumbnail cache to file.
  /// This method is expected to be called when the file exists.
  static func read(forName name: String) -> [FFThumbnail]? {
    log("Reading thumbnail cache...")

    let pathURL = urlFor(name)
    guard let file = try? FileHandle(forReadingFrom: pathURL) else {
      log("Cannot open file.", level: .error)
      return nil
    }
    log("Reading from \(pathURL.path)")

    var result: [FFThumbnail] = []

    // get file length
    file.seekToEndOfFile()
    let eof = file.offsetInFile

    file.seek(toFileOffset: 0)
    guard eof >= UInt64(sizeofMetadata),
          let cacheVersion = file.read(type: CacheVersion.self), [2, version, cardVersion].contains(cacheVersion) else {
      file.closeFile()
      return nil
    }
    // skip metadata
    file.seek(toFileOffset: UInt64(sizeofMetadata))

    // data blocks
    while file.offsetInFile < eof {
      guard let header = readFrameHeader(from: file, version: cacheVersion, eof: eof) else {
        log("Cannot read image header. Cache file will be deleted.", level: .warning)
        file.closeFile()
        deleteCacheFile(at: pathURL)
        return nil
      }
      guard let image = decodeImage(file.readData(ofLength: header.dataLength), headroom: header.headroom) else {
        log("Cannot read image. Cache file will be deleted.", level: .warning)
        file.closeFile()
        deleteCacheFile(at: pathURL)
        return nil
      }
      // construct
      let tb = FFThumbnail()
      tb.realTime = header.timestamp
      tb.image = image
      result.append(tb)
    }

    file.closeFile()
    log("Finished reading thumbnail cache, \(result.count) in total")
    return result
  }

  static func clearThumbnailCache() {
    try? FileManager.default.removeItem(atPath: Utility.thumbnailCacheURL.path)
    Utility.createDirIfNotExist(url: Utility.thumbnailCacheURL)
    CacheManager.shared.needsRefresh = true
  }

  private static func deleteCacheFile(at pathURL: URL) {
    // try deleting corrupted cache
    do {
      try FileManager.default.removeItem(at: pathURL)
      CacheManager.shared.needsRefresh = true
    } catch {
      log("Cannot delete corrupted cache.", level: .error)
    }
  }

  private static func urlFor(_ name: String) -> URL {
    return Utility.thumbnailCacheURL.appendingPathComponent(name)
  }

}
