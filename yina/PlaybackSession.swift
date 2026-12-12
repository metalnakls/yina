import Foundation

/// Main-thread checkpoint policy, independent of whether playback controls are visible.
/// Tokens prevent a reply for the previous file from changing the current file's policy.
struct PlaybackPositionCheckpoint {
  static let interval: TimeInterval = 10
  private(set) var generation: UInt64 = 0
  private(set) var failures = 0
  private var lastPosition: Double?
  private var lastRequestAt: TimeInterval?
  private var inFlight = false
  private var forcePending = false
  private var completed = false

  mutating func reset() {
    generation &+= 1
    failures = 0
    lastPosition = nil
    lastRequestAt = nil
    inFlight = false
    forcePending = false
    completed = false
  }

  mutating func begin(position: Double, now: TimeInterval, force: Bool) -> UInt64? {
    guard position.isFinite, position >= 0 else { return nil }
    if completed { reset() }
    if inFlight {
      forcePending = forcePending || force
      return nil
    }
    guard force || lastPosition != position,
          force || (lastRequestAt.map({ now - $0 >= Self.interval }) ?? true) else { return nil }
    lastPosition = position
    lastRequestAt = now
    inFlight = true
    return generation
  }

  mutating func finish(token: UInt64, success: Bool) -> Bool {
    guard token == generation else { return false }
    inFlight = false
    if success {
      failures = 0
    } else {
      failures += 1
      lastPosition = nil
    }
    let pending = forcePending
    forcePending = false
    return pending
  }

  mutating func finishMedia() -> Bool {
    guard !completed else { return false }
    reset()
    completed = true
    return true
  }
}

/// Main-thread recovery state. A connection failure must not become a completed video.
struct RemotePlaybackRecovery {
  struct Target {
    let url: URL
    let position: Double
    let playlistEntryID: Int64
    let tracks: [String: Int]
  }

  private(set) var generation: UInt64 = 0
  private(set) var target: Target?
  private(set) var retrying = false
  private var observedURL: URL?
  private var position: Double = 0
  private var duration: Double?

  var waiting: Bool { target != nil }

  mutating func record(url: URL, position: Double?, duration: Double?, eof: Bool) {
    guard !waiting else { return }
    if observedURL != url {
      observedURL = url
      self.position = 0
      self.duration = nil
    }
    if let duration, duration.isFinite, duration > 0 { self.duration = duration }
    // eof-reached causes the UI to display duration. Retain the last real position.
    if !eof, let position, position.isFinite, position >= 0 { self.position = position }
  }

  mutating func begin(url: URL, remote: Bool, failed: Bool, completed: Bool,
                      playlistEntryID: Int64, tracks: [String: Int]) -> Bool {
    guard remote else { return false }
    let prematureEOF = completed && observedURL == url &&
      duration.map { $0 - position > 2 } == true
    guard failed || prematureEOF else { return false }
    if let target, target.url != url { return false }
    if target == nil {
      target = Target(url: url, position: observedURL == url ? position : 0,
                      playlistEntryID: playlistEntryID, tracks: tracks)
    }
    generation &+= 1
    retrying = false
    return true
  }

  mutating func beginRetry() -> UInt64? {
    guard waiting, !retrying else { return nil }
    generation &+= 1
    retrying = true
    return generation
  }

  mutating func cancel() {
    generation &+= 1
    target = nil
    retrying = false
    observedURL = nil
    position = 0
    duration = nil
  }
}

/// Delay the spinner for fast resumes, then keep it until the playback clock moves.
struct PlaybackResumeWait {
  static let indicatorDelay: TimeInterval = 0.25
  private var startedAt: TimeInterval?
  private var position: Double?

  var pending: Bool { startedAt != nil }
  func visible(now: TimeInterval) -> Bool {
    startedAt.map { now - $0 >= Self.indicatorDelay } ?? false
  }
  mutating func begin(position: Double?, now: TimeInterval) {
    self.position = position
    startedAt = now
  }
  mutating func observe(position: Double?, playing: Bool) -> Bool {
    guard pending, playing, let position, position.isFinite else { return false }
    guard let previous = self.position else { self.position = position; return false }
    guard abs(position - previous) > 0.01 else { return false }
    cancel()
    return true
  }
  mutating func cancel() { startedAt = nil; position = nil }
}
