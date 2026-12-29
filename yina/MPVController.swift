//
//  MPVController.swift
//  yina
//
//  Created by lhc on 8/7/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa
import JavaScriptCore
import VideoToolbox
import os.log

fileprivate let yes_str = "yes"
fileprivate let no_str = "no"

// mpv 0.42 added this after the last generated option list.
fileprivate extension MPVOption.Subtitles {
  static let secondarySubScale = "secondary-sub-scale"
}

/// mpv stops reading ahead at the first limit it reaches. Apply the bounds
/// to saved values too, without migrating or rewriting a user's profile.
enum PlaybackCacheBudget {
  static let maximumKiB = 150 * 1024
  static let localSeconds = 30
  static let remoteSeconds = 60

  static func forwardKiB(_ preferred: Int) -> Int {
    min(max(preferred, 0), maximumKiB)
  }

  static func seconds(_ preferred: Int, remote: Bool) -> Int {
    min(max(preferred, 0), remote ? remoteSeconds : localSeconds)
  }
}

/// Change this variable to adjust mpv log level.
///
/// Available levels:
/// |  Level  | Output  |
/// | --- | --- |
/// | no  | complete silence |
/// | fatal | fatal messages only |
/// | error | error messages |
/// | warn  | warning messages |
/// | info | informational message |
/// | status | status messages (default) |
/// | v | verbose messages |
/// | debug | debug messages |
/// | trace | very noisy debug messages |
/// - Important: The mpv event system uses an event queue of limited size. If events are not read quickly enough the queue can
///     overflow resulting in events being dropped. Loss of events can trigger severe malfunctions. YINA's ability to include mpv log
///     messages in the YINA log file relies up the mpv `MPV_EVENT_LOG_MESSAGE` event. There is a danger that mpv will emit log
///     messages at a rate that exceeds YINA's ability to empty the event queue before it overflows. For this reason YINA intentionally
///     limits the mpv log level to `warn`. If you change the level to debug a problem be aware that the event queue could overflow
///     and drop events resulting in odd behavior.
fileprivate let playbackFailureLog = OSLog(subsystem: "tsmc.yina", category: "PlaybackFailure")
fileprivate let MPVLogLevel = "warn"
fileprivate let logLevelMap: [String: Logger.Level] = ["fatal": .error,
                                                       "error": .error,
                                                       "warn": .warning,
                                                       "info": .debug,
                                                       "v": .verbose,
                                                       "debug": .debug,
                                                       "trace": .verbose]

// FIXME: should be moved to a separated file
struct MPVHookValue {
  typealias Block = (@escaping () -> Void) -> Void

  var id: String?
  var isJavascript: Bool
  var block: Block?
  var jsBlock: JSManagedValue!
  var context: JSContext!

  init(withIdentifier id: String, jsContext context: JSContext, jsBlock block: JSValue, owner: JavascriptAPIMpv) {
    self.id = id
    self.isJavascript = true
    self.jsBlock = JSManagedValue(value: block)
    self.context = context
    context.virtualMachine.addManagedReference(self.jsBlock, withOwner: owner)
  }

  init(withBlock block: @escaping Block) {
    self.isJavascript = false
    self.block = block
  }

  func call(withNextBlock next: @escaping () -> Void) {
    if isJavascript {
      let block: @convention(block) () -> Void = { next() }
      guard let callback = jsBlock.value else {
        next()
        return
      }
      callback.call(withArguments: [JSValue(object: block, in: context)!])
      if callback.forProperty("constructor")?.forProperty("name")?.toString() != "AsyncFunction" {
        next()
      }
    } else {
      block!(next)
    }
  }
}

// Global functions

class MPVController: NSObject {
  struct UserData {
    static let screenshot: UInt64 = 1000000
  }

  // The mpv_handle
  private var mpv: OpaquePointer!
  var mpvRenderContext: OpaquePointer?
  let asyncClient = MPVAsyncClient()
  private var quitEnqueuePending = false
  private let initializationQueue = DispatchQueue(label: "tsmc.yina.engine-lifecycle", qos: .userInitiated)
  private var initializationStarted = false
  private(set) var supportsMidtones = false
  private(set) var supportsAutomaticMidtones = false
  private var initializationFinished = false
  private var initializationSucceeded = false
  @Atomic private var destructionRequested = false
  private var readyWaiters: [(Bool) -> Void] = []
  private var renderingWaiters: [(Bool) -> Void] = []
  private var renderingStarted = false
  private var renderingFinished = false
  private(set) var closingProgressDirectory: URL?
  private(set) var initialIgnorePathInWatchLaterConfig: Bool?

  func whenReady(_ completion: @escaping (Bool) -> Void) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { self.whenReady(completion) }
      return
    }
    if destructionRequested { completion(false) }
    else if initializationFinished { completion(initializationSucceeded) }
    else { readyWaiters.append(completion) }
  }

  func whenRenderingReady(_ completion: @escaping (Bool) -> Void) {
    precondition(Thread.isMainThread)
    if destructionRequested || (initializationFinished && !initializationSucceeded) { completion(false) }
    else if renderingFinished { completion(mpvRenderContext != nil) }
    else { renderingWaiters.append(completion) }
  }

  private func finishInitialization(_ success: Bool) {
    precondition(Thread.isMainThread)
    initializationFinished = true
    initializationSucceeded = success && !destructionRequested
    let callbacks = readyWaiters
    readyWaiters.removeAll()
    callbacks.forEach { $0(initializationSucceeded) }
    if !initializationSucceeded { finishRenderingInitialization() }
  }

  private func finishRenderingInitialization() {
    precondition(Thread.isMainThread)
    renderingFinished = true
    let callbacks = renderingWaiters
    renderingWaiters.removeAll()
    callbacks.forEach { $0(!destructionRequested && mpvRenderContext != nil) }
  }
  private let subtitlePresentation = SubtitlePresentationState()
  private var subtitlePresentationGeneration: UInt64 = 0

  var primarySubtitlePresentationSuppressed: Bool {
    subtitlePresentation.isSuppressed(MPVOption.Subtitles.subVisibility)
  }

  func setSubtitlePresentationSuppressed(primary: Bool, secondary: Bool,
                                         completion: @escaping (Bool) -> Void = { _ in }) {
    assert(Thread.isMainThread)
    subtitlePresentationGeneration &+= 1
    let generation = subtitlePresentationGeneration
    let states = [(MPVOption.Subtitles.subVisibility, primary, player.info.isSubVisible),
                  (MPVOption.Subtitles.secondarySubVisibility, secondary, player.info.isSecondSubVisible)]
    let writes = states.map { name, suppressed, desired -> (String, Bool) in
      _ = subtitlePresentation.update(name, suppressed: suppressed, desired: desired)
      return (name, suppressed ? false : desired)
    }
    var remaining = writes.count
    var succeeded = true
    for (name, rendered) in writes {
      asyncClient.set(name, .flag(rendered)) { [weak self] error in
        succeeded = succeeded && error >= 0
        remaining -= 1
        if remaining == 0 {
          completion(succeeded && self?.subtitlePresentationGeneration == generation)
        }
      }
    }
  }

#if !IINA_ENABLE_METAL_RENDERER
  private var openGLContext: CGLContextObj! = nil
#endif

  /// [DispatchQueue](https://developer.apple.com/documentation/dispatch/dispatchqueue) for reading `mpv`
  /// events.
  /// - Important: The mpv event system uses an event queue of limited size. If events are not read quickly enough with
  ///     `mpv_wait_event` the queue can overflow resulting in events being dropped. YINA can recover from the loss of some
  ///     types of mpv events, but certain mpv events are critical. If a critical event is discarded YINA will experience severe
  ///     malfunctions. For this reason this queue _must only_ be used for reading events. This also means processing of events
  ///     _must not be performed_ using this queue unless the work required can _always_ be accomplished _quickly_. Otherwise
  ///     processing _must be_ queued to another dispatch queue.
  /// - Important: To avoid using locking to prevent data races the convention is that processing involving data used by the UI is
  ///     never performed while running on this queue's thread and instead is queued for processing by the main thread .
  private lazy var queue = DispatchQueue(label: "tsmc.yina.controller",
                                         qos: .userInitiated)

  unowned let player: PlayerCore

  var needRecordSeekTime: Bool = false
  var recordedSeekStartTime: CFTimeInterval = 0
  var recordedSeekTimeListener: ((Double) -> Void)?

  @Atomic private var hooks: [UInt64: MPVHookValue] = [:]
  private var hookCounter: UInt64 = 1

  let observeProperties: [String: mpv_format] = [
    "sub-text": MPV_FORMAT_STRING,
    "secondary-sub-text": MPV_FORMAT_STRING,
    MPVProperty.timePos: MPV_FORMAT_DOUBLE,
    MPVProperty.pausedForCache: MPV_FORMAT_FLAG,
    MPVProperty.duration: MPV_FORMAT_DOUBLE,
    MPVProperty.eofReached: MPV_FORMAT_FLAG,
    MPVOption.WatchLater.savePositionOnQuit: MPV_FORMAT_FLAG,
    MPVProperty.timeRemainingFull: MPV_FORMAT_DOUBLE,
    MPVProperty.playtimeRemainingFull: MPV_FORMAT_DOUBLE,
    MPVProperty.osdDimensions: MPV_FORMAT_NODE,
    MPVProperty.trackList: MPV_FORMAT_NONE,
    MPVProperty.vf: MPV_FORMAT_NONE,
    MPVProperty.af: MPV_FORMAT_NONE,
    MPVProperty.audioDeviceList: MPV_FORMAT_NONE,
    MPVProperty.audioDevice: MPV_FORMAT_NONE,
    MPVOption.TrackSelection.vid: MPV_FORMAT_INT64,
    MPVOption.TrackSelection.aid: MPV_FORMAT_INT64,
    MPVOption.TrackSelection.sid: MPV_FORMAT_INT64,
    MPVOption.Subtitles.secondarySid: MPV_FORMAT_INT64,
    MPVOption.PlaybackControl.pause: MPV_FORMAT_FLAG,
    MPVOption.PlaybackControl.loopPlaylist: MPV_FORMAT_STRING,
    MPVOption.PlaybackControl.loopFile: MPV_FORMAT_STRING,
    MPVProperty.chapter: MPV_FORMAT_INT64,
    MPVProperty.playlist: MPV_FORMAT_NONE,
    MPVOption.PlaybackControl.abLoopA: MPV_FORMAT_STRING,
    MPVOption.PlaybackControl.abLoopB: MPV_FORMAT_STRING,
    MPVOption.PlaybackControl.abLoopCount: MPV_FORMAT_STRING,
    MPVOption.Video.deinterlace: MPV_FORMAT_FLAG,
    MPVOption.Video.hwdec: MPV_FORMAT_STRING,
    MPVOption.Video.videoRotate: MPV_FORMAT_INT64,
    MPVOption.Audio.mute: MPV_FORMAT_FLAG,
    MPVOption.Audio.volume: MPV_FORMAT_DOUBLE,
    MPVOption.Audio.audioDelay: MPV_FORMAT_DOUBLE,
    MPVOption.PlaybackControl.speed: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.secondarySubDelay: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.secondarySubPos: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.secondarySubScale: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.secondarySubVisibility: MPV_FORMAT_FLAG,
    MPVOption.Subtitles.subDelay: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.subPos: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.subScale: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.subVisibility: MPV_FORMAT_FLAG,
    MPVOption.Equalizer.contrast: MPV_FORMAT_INT64,
    MPVOption.Equalizer.brightness: MPV_FORMAT_INT64,
    MPVOption.Equalizer.gamma: MPV_FORMAT_INT64,
    MPVOption.Equalizer.hue: MPV_FORMAT_INT64,
    MPVOption.Equalizer.saturation: MPV_FORMAT_INT64,
    MPVOption.Window.fullscreen: MPV_FORMAT_FLAG,
    MPVOption.Window.ontop: MPV_FORMAT_FLAG,
    MPVOption.Window.windowScale: MPV_FORMAT_DOUBLE,
    MPVProperty.mediaTitle: MPV_FORMAT_STRING,
    MPVProperty.videoParamsRotate: MPV_FORMAT_INT64,
    MPVProperty.videoParamsPrimaries: MPV_FORMAT_STRING,
    MPVProperty.videoParamsGamma: MPV_FORMAT_STRING,
    MPVProperty.idleActive: MPV_FORMAT_FLAG,
    "current-tracks/audio/codec-profile": MPV_FORMAT_NONE,
    MPVProperty.currentAo: MPV_FORMAT_STRING
  ]

  /// Map from mpv codec name to core media video codec types.
  ///
  /// This map only contains the mpv codecs `adjustCodecWhiteList` can remove from the mpv `hwdec-codecs` option.
  /// If any codec types are added then `HardwareDecodeCapabilities` will need to be updated to support them.
  private let mpvCodecToCodecTypes: [String: [CMVideoCodecType]] = [
    "av1": [kCMVideoCodecType_AV1],
    "prores": [kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ,
               kCMVideoCodecType_AppleProRes422LT, kCMVideoCodecType_AppleProRes422Proxy,
               kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ,
               kCMVideoCodecType_AppleProResRAW, kCMVideoCodecType_AppleProResRAWHQ],
    "vp9": [kCMVideoCodecType_VP9]
  ]

  private let subsystem: Logger.Subsystem

  /// Creates a `MPVController` object.
  /// - Parameters:
  ///   - playerCore: The player this `MPVController` will be associated with.
  init(playerCore: PlayerCore) {
    self.player = playerCore
    subsystem = Logger.makeSubsystem("mpv\(player.playerNumber)", ["building.columns"])
    super.init()
  }

  deinit {
    removeOptionObservers()
  }

  /// Remove codecs from the hardware decoding white list that this Mac does not support.
  ///
  /// As explained in [HWAccelIntro](https://trac.ffmpeg.org/wiki/HWAccelIntro),  [FFmpeg](https://ffmpeg.org/)
  /// will automatically fall back to software decoding. _However_ when it does so `FFmpeg` emits an error level log message
  /// referring to "Failed setup". This has confused users debugging problems. To eliminate the overhead of setting up for hardware
  /// decoding only to have it fail, this method removes codecs from the mpv
  /// [hwdec-codecs](https://mpv.io/manual/stable/#options-hwdec-codecs) option that are known to not have
  /// hardware decoding support on this Mac. This is not comprehensive. This method only covers the recent codecs whose support
  /// for hardware decoding varies among Macs. This merely reduces the dependence upon the FFmpeg fallback to software decoding
  /// feature in some cases.
  private func adjustCodecWhiteList() {
    // Allow the user to override this behavior.
    guard !userOptionsContains(MPVOption.Video.hwdecCodecs) else {
      log("""
        Option \(MPVOption.Video.hwdecCodecs) has been set in advanced settings, \
        will not adjust white list
        """)
      return
    }
    guard let whitelist = getString(MPVOption.Video.hwdecCodecs) else {
      // Internal error. Make certain this method is called after mpv_initialize which sets the
      // default value.
      log("Failed to obtain the value of option \(MPVOption.Video.hwdecCodecs)", level: .error)
      return
    }
    log("Hardware decoding whitelist (\(MPVOption.Video.hwdecCodecs)) is set to \(whitelist)")
    var adjusted: [String] = []
    var needsAdjustment = false
    codecLoop: for codec in whitelist.components(separatedBy: ",") {
      guard let codecTypes = mpvCodecToCodecTypes[codec] else {
        // Not a codec this method supports removing. Retain it in the option value.
        adjusted.append(codec)
        continue
      }
      // The mpv codec name can map to multiple codec types. If hardware decoding is supported for
      // any of them retain the codec in the option value.
      for codecType in codecTypes {
        if HardwareDecodeCapabilities.shared.isSupported(codecType) {
          adjusted.append(codec)
          continue codecLoop
        }
      }
      needsAdjustment = true
      log("This Mac does not support \(codec) hardware decoding")
    }
    // Only set the option if a change is needed to avoid logging when nothing has changed.
    if needsAdjustment {
      chkErr(setOptionString(MPVOption.Video.hwdecCodecs, adjusted.joined(separator: ",")))
    }
  }

  /**
   Init the mpv context, set options
   */
  func mpvInit() {
    precondition(Thread.isMainThread)
    guard !initializationStarted else { return }
    initializationStarted = true
    // Create a new mpv instance and an associated client API handle to control the mpv instance.
    mpv = mpv_create()
    if AppEnvironment.isCleanStart {
      chkErr(setOptionString("config", "no", level: .verbose))
    }

    // User default settings

    let volume = Preference.double(for: Preference.bool(for: .enableInitialVolume) ? .initialVolume : .softVolume)
      .clamped(to: PlayerCore.minimumVolume...PlayerCore.maximumVolume)
    chkErr(setOptionInt(MPVOption.Audio.volume, Int(volume), level: .verbose))
    // Observe the lock using the same lifecycle as other live mpv preferences.
    setUserOption(.lockVolumeAt100, type: .other, forName: MPVOption.Audio.volume,
                  level: .verbose) { key in
      Preference.bool(for: key) ? "100" : nil
    }

    // - Advanced

    // disable internal OSD
    chkErr(setOptionString(MPVOption.OSD.osdLevel, "0", level: .verbose))
    player.displayOSD = false

    // log
    if Logger.enabled {
      let path = Logger.logDirectory.appendingPathComponent("mpv.log").path
      chkErr(setOptionString(MPVOption.ProgramBehavior.logFile, path, level: .verbose))
    }

    // - General

    let setScreenshotPath = { (key: Preference.Key) -> String in
      let screenshotPath = Preference.string(for: .screenshotFolder)!
      return Preference.bool(for: .screenshotSaveToFile) ?
        NSString(string: screenshotPath).expandingTildeInPath :
        Utility.screenshotCacheURL.path
    }

    setUserOption(PK.screenshotFolder, type: .other, forName: MPVOption.Screenshot.screenshotDir,
                  level: .verbose, transformer: setScreenshotPath)
    setUserOption(PK.screenshotSaveToFile, type: .other, forName: MPVOption.Screenshot.screenshotDir,
                  level: .verbose, transformer: setScreenshotPath)

    setUserOption(PK.screenshotFormat, type: .other, forName: MPVOption.Screenshot.screenshotFormat,
                  verboseIfDefault: true) { [weak self] _ in
      guard let self else { return nil }
      let capture = self.screenshotSettings()
      self.chkErr(self.setOptionFlag(MPVOption.Screenshot.screenshotSw, capture.software,
                                     verboseIfDefault: true))
      return capture.format
    }

    setUserOption(PK.screenshotTemplate, type: .string,
                  forName: MPVOption.Screenshot.screenshotTemplate)

    // Disable mpv's media key system as it now uses the MediaPlayer Framework.
    // Dropped media key support in 10.11 and 10.12.
    chkErr(setOptionString(MPVOption.Input.inputMediaKeys, no_str, level: .verbose))

    setUserOption(PK.keepOpenOnFileEnd, type: .other, forName: MPVOption.Window.keepOpen,
                  level: .verbose) { key in
      let keepOpen = Preference.bool(for: PK.keepOpenOnFileEnd)
      let keepOpenPl = !Preference.bool(for: PK.playlistAutoPlayNext)
      return keepOpenPl ? "always" : (keepOpen ? "yes" : "no")
    }

    setUserOption(PK.playlistAutoPlayNext, type: .other, forName: MPVOption.Window.keepOpen,
                  level: .verbose) { key in
      let keepOpen = Preference.bool(for: PK.keepOpenOnFileEnd)
      let keepOpenPl = !Preference.bool(for: PK.playlistAutoPlayNext)
      return keepOpenPl ? "always" : (keepOpen ? "yes" : "no")
    }

    chkErr(setOptionString("watch-later-directory", Utility.watchLaterURL.path, level: .verbose))
    setUserOption(PK.resumeLastPosition, type: .bool, forName: MPVOption.WatchLater.savePositionOnQuit,
                  verboseIfDefault: true)
    setUserOption(PK.resumeLastPosition, type: .bool, forName: MPVOption.WatchLater.resumePlayback,
                  verboseIfDefault: true)

    setUserOption(.initialWindowSizePosition, type: .string, forName: MPVOption.Window.geometry,
                  level: .verbose)

    // - Codec

    setUserOption(PK.videoThreads, type: .int, forName: MPVOption.Video.vdLavcThreads,
                  verboseIfDefault: true)
    setUserOption(PK.audioThreads, type: .int, forName: MPVOption.Audio.adLavcThreads,
                  verboseIfDefault: true)

    setUserOption(PK.hardwareDecoder, type: .other, forName: MPVOption.Video.hwdec,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.HardwareDecoderOption)
    }

    // VideoToolbox can reject one damaged HEVC frame and restart its decode session mid-GOP. The
    // replacement session then reports missing references until the next keyframe. mpv's default of
    // three consecutive failures abandons hardware decoding too early, leaving 4K HEVC playback on
    // the CPU for the rest of the file. 32 is mpv's packet-retention ceiling, so recovery gets a
    // longer window without sacrificing lossless software fallback during decoder startup.
    if !userOptionsContains(MPVOption.Video.hwdecSoftwareFallback) {
      chkErr(setOptionInt(MPVOption.Video.hwdecSoftwareFallback, 32, level: .verbose))
    }

    setUserOption(PK.audioLanguage, type: .string, forName: MPVOption.TrackSelection.alang,
                  level: .verbose)
    chkErr(setOptionInt(MPVOption.Audio.volumeMax, Int(PlayerCore.maximumVolume), level: .verbose))

    let spdifValue: OptionObserverInfo.Transformer = { [weak self] _ in self?.audioPassthroughCodecs() }
    setUserOption(PK.atmosSpatialization, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifAC3, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifDTS, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifDTSHD, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifEAC3, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifTRUEHD, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)

    setUserOption(PK.audioDevice, type: .string, forName: MPVOption.Audio.audioDevice,
                  verboseIfDefault: true)

    setUserOption(PK.replayGain, type: .other, forName: MPVOption.Audio.replaygain,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.ReplayGainOption)
    }
    setUserOption(PK.replayGainPreamp, type: .float, forName: MPVOption.Audio.replaygainPreamp,
                  verboseIfDefault: true)
    setUserOption(PK.replayGainClip, type: .bool, forName: MPVOption.Audio.replaygainClip,
                  verboseIfDefault: true)
    setUserOption(PK.replayGainFallback, type: .float, forName: MPVOption.Audio.replaygainFallback,
                  verboseIfDefault: true)

    setUserOption(PK.gaplessAudio, type: .other, forName: MPVOption.Audio.gaplessAudio,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.GaplessAudioOption)
    }

    // YINA builds FFmpeg with support for the SVT-AV1 encoder. This encoder is preferred over
    // libaom for its better performance. Must set the mpv screenshot-avif-encoder option as it
    // defaults to "libaom-av1".
    chkErr(setOptionString(MPVOption.Screenshot.screenshotAvifEncoder, "libsvtav1",
                           level: .verbose))

    // The mpv screenshot-avif-opts option default value uses keys recognized by the libaom encoder.
    // As YINA is using the SVT-AV1 encoder the default value is inappropriate. Since the encoder is
    // only being used for screenshots, enable still-picture coding optimizations for improved
    // coding efficiency and reduced memory usage.
    chkErr(setOptionString(MPVOption.Screenshot.screenshotAvifOpts, "svtav1-params=avif=1",
                           level: .verbose))

    // - Sub

    chkErr(setOptionString(MPVOption.Subtitles.subAuto, "no", level: .verbose))
    chkErr(setOptionalOptionString(MPVOption.Subtitles.subCodepage,
                                   Preference.string(for: .defaultEncoding), verboseIfDefault: true))
    player.info.subEncoding = Preference.string(for: .defaultEncoding)

    let subOverrideHandler: OptionObserverInfo.Transformer = { key in
      String(describing: Preference.enum(for: key) as Preference.SubOverrideLevel)
    }
    setUserOption(PK.subOverrideLevel, type: .other, forName: MPVOption.Subtitles.subAssOverride,
                  verboseIfDefault: true, transformer: subOverrideHandler)
    setUserOption(PK.secondarySubOverrideLevel, type: .other,
                  forName: MPVOption.Subtitles.secondarySubAssOverride, verboseIfDefault: true,
                  transformer: subOverrideHandler)

    for event: Notification.Name in [.yinaFileLoaded, .yinaTracklistChanged, .yinaSIDChanged, .yinaSubVisibilityChanged] {
      player.observe(event) { [weak self] _ in self?.prepareSubtitleFont() }
    }
    let subFontNameHandler: OptionObserverInfo.Transformer = { [weak self] key in
      let name = SubtitleStyles.fontName
      self?.needsSubtitleFont = name != SubtitleGaramond.name && Preference.string(for: key) == SubtitleGaramond.name
      self?.prepareSubtitleFont()
      return SubtitleStyles.mpvFontName(name)
    }
    setUserOption(PK.subTextFont, type: .other, forName: MPVOption.Subtitles.subFont,
                  verboseIfDefault: true, transformer: subFontNameHandler)
    setUserOption(PK.subTextSize, type: .float, forName: MPVOption.Subtitles.subFontSize,
                  verboseIfDefault: true)

    setUserOption(PK.subTextColorString, type: .color, forName: MPVOption.Subtitles.subColor,
                  verboseIfDefault: true)

    setUserOption(PK.subBold, type: .bool, forName: MPVOption.Subtitles.subBold,
                  verboseIfDefault: true)
    setUserOption(PK.subItalic, type: .bool, forName: MPVOption.Subtitles.subItalic,
                  verboseIfDefault: true)

    setUserOption(PK.subBlur, type: .float, forName: MPVOption.Subtitles.subBlur,
                  verboseIfDefault: true)
    setUserOption(PK.subSpacing, type: .float, forName: MPVOption.Subtitles.subSpacing,
                  verboseIfDefault: true)

    setUserOption(PK.subBorderSize, type: .other, forName: MPVOption.Subtitles.subOutlineSize,
                  verboseIfDefault: true) { _ in String(SubtitleStyles.outlineSize) }
    setUserOption(PK.subBorderColorString, type: .color, forName: MPVOption.Subtitles.subOutlineColor,
                  verboseIfDefault: true)

    setUserOption(PK.subShadowSize, type: .float, forName: MPVOption.Subtitles.subShadowOffset,
                  verboseIfDefault: true)
    setUserOption(PK.subShadowColorString, type: .color, forName: MPVOption.Subtitles.subBackColor,
                  verboseIfDefault: true)

    setUserOption(PK.subBorderStyle, type: .other, forName: MPVOption.Subtitles.subBorderStyle,
                  verboseIfDefault: true) { key in
      String(describing: Preference.enum(for: key) as Preference.SubBorderStyle)
    }

    setUserOption(PK.subAlignX, type: .other, forName: MPVOption.Subtitles.subAlignX,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.SubAlignX)
    }

    setUserOption(PK.subAlignY, type: .other, forName: MPVOption.Subtitles.subAlignY,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.SubAlignY)
    }

    setUserOption(PK.subMarginX, type: .int, forName: MPVOption.Subtitles.subMarginX,
                  verboseIfDefault: true)
    setUserOption(PK.subMarginY, type: .int, forName: MPVOption.Subtitles.subMarginY,
                  verboseIfDefault: true)

    if !userOptionsContains(MPVOption.Subtitles.subVisibility) {
      setUserOption(PK.subVisibility, type: .bool, forName: MPVOption.Subtitles.subVisibility,
                    verboseIfDefault: true)
    }
    if !userOptionsContains(MPVOption.Subtitles.secondarySubVisibility) {
      setUserOption(PK.secondarySubVisibility, type: .bool,
                    forName: MPVOption.Subtitles.secondarySubVisibility, verboseIfDefault: true)
    }

    if !userOptionsContains(MPVOption.Subtitles.subScale) {
      setUserOption(PK.subScale, type: .float, forName: MPVOption.Subtitles.subScale,
                    verboseIfDefault: true)
    }
    if !userOptionsContains(MPVOption.Subtitles.secondarySubScale) {
      setUserOption(PK.secondarySubScale, type: .float, forName: MPVOption.Subtitles.secondarySubScale,
                    verboseIfDefault: true)
    }
    if !userOptionsContains(MPVOption.Subtitles.subPos) {
      setUserOption(PK.subPos, type: .float, forName: MPVOption.Subtitles.subPos, verboseIfDefault: true)
    }
    if !userOptionsContains(MPVOption.Subtitles.secondarySubPos) {
      setUserOption(PK.secondarySubPos, type: .float, forName: MPVOption.Subtitles.secondarySubPos,
                    verboseIfDefault: true)
    }

    setUserOption(PK.subLang, type: .string, forName: MPVOption.TrackSelection.slang, level: .verbose)

    if !userOptionsContains(MPVOption.Subtitles.subUseMargins) {
      setUserOption(PK.displayInLetterBox, type: .bool, forName: MPVOption.Subtitles.subUseMargins,
                    verboseIfDefault: true)
    }
    if !userOptionsContains(MPVOption.Subtitles.subAssForceMargins) {
      setUserOption(PK.displayInLetterBox, type: .bool, forName: MPVOption.Subtitles.subAssForceMargins,
                    verboseIfDefault: true)
    }

    if !userOptionsContains(MPVOption.Subtitles.subScaleByWindow) {
      setUserOption(PK.subScaleWithWindow, type: .bool, forName: MPVOption.Subtitles.subScaleByWindow,
                    verboseIfDefault: true)
    }
    if !userOptionsContains(MPVOption.Subtitles.subScaleByWindow),
       !userOptionsContains(MPVOption.Subtitles.subScaleWithWindow) {
      // mpv's default scales plain-text subtitles by the whole viewport, so
      // letterbox height changes their font even when the video image does not.
      // Keep the user's toggle, but scale its enabled state by the video image.
      setUserOption(PK.subScaleWithWindow, type: .other, forName: MPVOption.Subtitles.subScaleWithWindow,
                    verboseIfDefault: true) { key in
        Preference.bool(for: key) ? "no" : "yes"
      }
    }

    // - Network / cache settings

    setUserOption(PK.enableCache, type: .other, forName: MPVOption.Cache.cache,
                  verboseIfDefault: true) { key in
      return Preference.bool(for: key) ? "yes" : "no"
    }

    setUserOption(PK.cachePauseInitial, type: .bool, forName: MPVOption.Cache.cachePauseInitial,
                  verboseIfDefault: true)
    setUserOption(PK.cachePauseWait, type: .float, forName: MPVOption.Cache.cachePauseWait,
                  verboseIfDefault: true)
    setUserOption(PK.defaultCacheSize, type: .other, forName: MPVOption.Demuxer.demuxerMaxBytes,
                  verboseIfDefault: true) { key in
      return "\(PlaybackCacheBudget.forwardKiB(Preference.integer(for: key)))KiB"
    }
    setUserOption(PK.secPrefech, type: .other, forName: MPVOption.Cache.cacheSecs,
                  verboseIfDefault: true) { [weak self] _ in
      self.map { String($0.readAheadSeconds) }
    }

    setUserOption(PK.userAgent, type: .other, forName: MPVOption.Network.userAgent,
                  verboseIfDefault: true) { key in
      let ua = Preference.string(for: key)!
      return ua.isEmpty ? nil : ua
    }

    setUserOption(PK.transportRTSPThrough, type: .other, forName: MPVOption.Network.rtspTransport,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: .transportRTSPThrough) as
                    Preference.RTSPTransportation)
    }

    setUserOption(PK.ytdlEnabled, type: .other, forName: MPVOption.ProgramBehavior.ytdl,
                  verboseIfDefault: true) { key in
      let v = Preference.bool(for: .ytdlEnabled)
      if JavascriptPlugin.hasYTDL {
        return "no"
      }
      return v ? "yes" : "no"
    }
    setUserOption(PK.ytdlRawOptions, type: .string, forName: MPVOption.ProgramBehavior.ytdlRawOptions,
                  verboseIfDefault: true)
    chkErr(setOptionString(MPVOption.ProgramBehavior.resetOnNextFile,
            "\(MPVOption.PlaybackControl.abLoopA),\(MPVOption.PlaybackControl.abLoopB)", level: .verbose))

    setUserOption(PK.audioDriverEnableAVFoundation, type: .other, forName: MPVOption.Audio.ao,
                  verboseIfDefault: true) { key in
      Preference.bool(for: key) ? "avfoundation" : "coreaudio"
    }

    // Set user defined conf dir.
    if Preference.bool(for: .enableAdvancedSettings),
       Preference.bool(for: .useUserDefinedConfDir),
       var userConfDir = Preference.string(for: .userDefinedConfDir) {
      userConfDir = NSString(string: userConfDir).standardizingPath
      setOptionString("config", "yes")
      let status = setOptionString(MPVOption.ProgramBehavior.configDir, userConfDir)
      if status < 0 {
        Utility.showAlert("extra_option.config_folder", arguments: [userConfDir], disableMenus: true)
      }
    }

    // Set user defined options.
    if Preference.bool(for: .enableAdvancedSettings) {
      if let userOptions = Preference.value(for: .userOptions) as? [[String]] {
        if !userOptions.isEmpty {
          log("Setting \(userOptions.count) user configured mpv option values")
          userOptions.forEach { op in
            let status = setOptionString(op[0], op[1])
            if status < 0 {
              Utility.showAlert("extra_option.error", arguments:
                                  [op[0], op[1], status], disableMenus: true)
            }
          }
          log("Set \(userOptions.count) user configured mpv option values")
        }
      } else {
        Utility.showAlert("extra_option.cannot_read", disableMenus: true)
      }
    }

    // Load external scripts

    // Load keybindings. This is still required for mpv to handle media keys or apple remote.
    let userConfigs = KeyBindingConfiguration.userConfigs
    var inputConfPath = KeyBindingConfiguration.defaultConfigs["IINA Default"]
    if let confFromUd = Preference.string(for: .currentInputConfigName) {
      if let currentConfigFilePath = Utility.getFilePath(Configs: userConfigs, forConfig: confFromUd, showAlert: false) {
        inputConfPath = currentConfigFilePath
      }
    }
    chkErr(setOptionalOptionString(MPVOption.Input.inputConf, inputConfPath, level: .verbose))

#if DEBUG
    // Receive log messages at warn level.
    chkErr(mpv_request_log_messages(mpv, MPVLogLevel))
#endif

    // Request tick event.
    // chkErr(mpv_request_event(mpv, MPV_EVENT_TICK, 1))

    // Observe properties.
    observeProperties.forEach { (k, v) in
      mpv_observe_property(mpv, 0, k, v)
    }

    initializationQueue.async { [self] in
      // Initialize an uninitialized mpv instance. If the mpv instance is already running, an error is returned.
      guard let handle = mpv else {
        DispatchQueue.main.async { self.finishInitialization(false) }
        return
      }
      let error = mpv_initialize(handle)
      guard error >= 0, !destructionRequested else {
        log("Engine initialization failed or was canceled (\(error))", level: .error)
        DispatchQueue.main.async { self.finishInitialization(false) }
        return
      }
      asyncClient.activate(handle)
#if IINA_ENABLE_METAL_RENDERER
      // Older prepared libraries lack both the Midtones hook and HDR readback.
      let hasMidtones = getString("option-info/midtones/name") == "midtones"
      let hasAutomaticMidtones = hasMidtones && getString("option-info/midtones-auto/name") == "midtones-auto"
      if hasMidtones {
        let options = hasAutomaticMidtones ? ["midtones", "midtones-auto", "midtones-limit"] : ["midtones"]
        for name in options {
          mpv_observe_property(handle, 0, name, MPV_FORMAT_INT64)
        }
        if hasAutomaticMidtones {
          mpv_observe_property(handle, 0, "midtones-current", MPV_FORMAT_INT64)
        }
        // Back up the baseline before mpv restores a file's watch-later value.
        // Both a restored lift and a fresh edit must end with that video.
        let reset = MPVOption.ProgramBehavior.resetOnNextFile
        if !userOptionsContains(reset), let list = getString(reset) {
          let names = list.split(separator: ",").map(String.init)
          let missing = options.filter { !names.contains($0) }
          if !names.contains("all") && !missing.isEmpty {
            chkErr(setOptionString(reset, (names + missing).joined(separator: ","), level: .verbose))
          }
        }
      }
#endif
      if Logger.isEmitting(.verbose), let configuration = getString(MPVProperty.mpvConfiguration) {
        log("Configuration when building mpv: \(configuration)", level: .verbose)
      }
      AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &outputAddress, queue, outputChanged)
      // Set a custom function that should be called when there are new events.
      mpv_set_wakeup_callback(self.mpv, { (ctx) in
        let mpvController = unsafeBitCast(ctx, to: MPVController.self)
        mpvController.readEvents()
        }, mutableRawPointerOf(obj: self))



      // The option watch-later-options is not available until after the mpv instance is initialized.
      // Keep global subtitle preferences out of per-file watch-later state unless the user explicitly
      // supplies a custom watch-later option list in advanced settings.
      if !userOptionsContains(MPVOption.WatchLater.watchLaterOptions),
         var watchLaterOptions = getString(MPVOption.WatchLater.watchLaterOptions) {
        let globalSubtitleOptions: Set = [
          MPVOption.Subtitles.subScale,
          MPVOption.Subtitles.secondarySubScale,
          MPVOption.Subtitles.subPos,
          MPVOption.Subtitles.secondarySubPos,
          MPVOption.Subtitles.subVisibility,
          MPVOption.Subtitles.secondarySubVisibility,
          MPVOption.Subtitles.subUseMargins,
          MPVOption.Subtitles.subAssForceMargins,
        ]
        let savedOptions = watchLaterOptions.components(separatedBy: ",")
        let filteredOptions = savedOptions.filter { !globalSubtitleOptions.contains($0) }
        if filteredOptions.count != savedOptions.count {
          log("Removing global subtitle options from \(MPVOption.WatchLater.watchLaterOptions)")
          watchLaterOptions = filteredOptions.joined(separator: ",")
          chkErr(setOptionString(MPVOption.WatchLater.watchLaterOptions, watchLaterOptions, level: .verbose))
        }
      }

      // Useful to log the value of this option as users often ask about what the Watch Later feature
      // remembers.
      if let watchLaterOptions = getString(MPVOption.WatchLater.watchLaterOptions) {
        let sorted = watchLaterOptions.components(separatedBy: ",").sorted().joined(separator: ",")
        log("Options mpv is configured to save in watch later files: \(sorted)")
      }

      // Must be called after mpv_initialize which sets the default value for hwdec-codecs.
      adjustCodecWhiteList()

      // Set options that can be override by user's config. mpv will log user config when initialize,
      // so we put them here.
      chkErr(setOptionString(MPVOption.Video.vo, "libmpv", level: .verbose))
      chkErr(setOptionString(MPVOption.Window.keepaspect, "yes", level: .verbose))
      chkErr(setOptionString(MPVOption.Video.gpuHwdecInterop, "auto", level: .verbose))
      let ignorePath = getFlag(MPVOption.WatchLater.ignorePathInWatchLaterConfig)
      let directory = getString("watch-later-directory")
      let savesStart = getString("watch-later-options")?.split(separator: ",").contains("start") == true
      // mpv owns custom directories and advanced option lists. Keep the synchronous
      // close write on YINA's local application-support volume.
      let closeDirectory = savesStart && directory == Utility.watchLaterURL.path &&
        !userOptionsContains(MPVOption.WatchLater.watchLaterOptions) ? Utility.watchLaterURL : nil
      DispatchQueue.main.async {
        self.closingProgressDirectory = closeDirectory
#if IINA_ENABLE_METAL_RENDERER
        self.supportsMidtones = hasMidtones
        self.supportsAutomaticMidtones = hasAutomaticMidtones
#endif
        self.initialIgnorePathInWatchLaterConfig = ignorePath
        self.finishInitialization(true)
      }
    }
  }

  // Native readback applies Dolby Vision reshaping before writing tagged RGB.
  // Earlier Metal builds only have a safe software path.
  private func screenshotSettings() -> (format: String, software: Bool) {
    let preferred: Preference.ScreenshotFormat = Preference.enum(for: .screenshotFormat)
    let hdr = player.info.sourceIsHDR
#if IINA_ENABLE_METAL_RENDERER
    let software = !hdr || !supportsMidtones
#else
    let software = hdr || preferred == .avif || preferred == .jxl
#endif
    return (preferred.forSource(hdr: hdr).description, software)
  }

  func refreshScreenshotFormat() {
    let option = MPVOption.Screenshot.screenshotFormat
    guard !userOptionsContains(option),
          !(Preference.bool(for: .enableAdvancedSettings) && Preference.bool(for: .useUserDefinedConfDir)) else { return }
    let capture = screenshotSettings()
    if !userOptionsContains(MPVOption.Screenshot.screenshotSw) {
      setAsync(MPVOption.Screenshot.screenshotSw, .flag(capture.software))
    }
    setAsync(option, .string(capture.format))
  }

  // libmpv owns the command result until its next event. Copy the filename
  // before dispatching to AppKit, even if another capture has already finished.
  static func screenshotURL(from event: mpv_event) -> URL? {
    guard event.error >= 0,
          let result = event.data?.assumingMemoryBound(to: mpv_event_command.self).pointee.result,
          let fields = (try? MPVNode.parse(result)) as? [String: Any],
          let path = fields["filename"] as? String, !path.isEmpty else { return nil }
    return URL(fileURLWithPath: path)
  }

  private var readAheadSeconds: Int {
    PlaybackCacheBudget.seconds(Preference.integer(for: .secPrefech), remote: player.info.isRemotePlayback)
  }

  /// Explicit mpv settings take precedence over YINA's source-dependent defaults.
  func readAheadAction() -> MPVAsyncClient.Action? {
    guard Preference.bool(for: .enableCache), !userOptionsContains(MPVOption.Cache.cacheSecs),
          !(Preference.bool(for: .enableAdvancedSettings) && Preference.bool(for: .useUserDefinedConfDir)) else { return nil }
    return .set(MPVOption.Cache.cacheSecs, .double(Double(readAheadSeconds)))
  }

  func refreshReadAhead() {
    if let action = readAheadAction() { performOrdered([action]) }
  }

  private var needsSubtitleFont = false
  private var requestingSubtitleFont = false

  /// A hidden or bitmap track needs no font. Quick Settings can still request one for its sample.
  func prepareSubtitleFont(forSample: Bool = false) {
    guard needsSubtitleFont, !requestingSubtitleFont, !quitEnqueuePending, !destructionRequested,
          !userOptionsContains(MPVOption.Subtitles.subFont) else { return }
    let info = player.info
    guard forSample || (info.isSubVisible && info.currentTrack(.sub)?.isImageSub == false) ||
      (info.isSecondSubVisible && info.currentTrack(.secondSub)?.isImageSub == false) else { return }
    requestingSubtitleFont = true
    Task { @MainActor [weak self] in
      let ready = await SubtitleGaramond.activate()
      guard let self else { return }
      requestingSubtitleFont = false
      guard ready, needsSubtitleFont, !quitEnqueuePending, !destructionRequested,
            Preference.string(for: .subTextFont) == SubtitleGaramond.name,
            !userOptionsContains(MPVOption.Subtitles.subFont) else { return }
      needsSubtitleFont = false
      setAsync(MPVOption.Subtitles.subFont, .string(SubtitleStyles.mpvFontName(SubtitleGaramond.name)))
      player.postNotification(SubtitleGaramond.didLoad)
    }
  }

  /// Reapplies global subtitle preferences after mpv restores a legacy watch-later file.
  /// Explicit advanced mpv options, including a custom watch-later option list, retain precedence.
  func restoreGlobalSubtitlePreferences(excluding fileOptions: [String: String],
                                        completion: @escaping (Int32) -> Void) {
    guard !userOptionsContains(MPVOption.WatchLater.watchLaterOptions) else { completion(0); return }
    let preferences: [(String, MPVAsyncClient.Value)] = [
      (MPVOption.Subtitles.subVisibility, .flag(Preference.bool(for: .subVisibility))),
      (MPVOption.Subtitles.secondarySubVisibility, .flag(Preference.bool(for: .secondarySubVisibility))),
      (MPVOption.Subtitles.subScale, .double(Double(Preference.float(for: .subScale)))),
      (MPVOption.Subtitles.secondarySubScale, .double(Double(Preference.float(for: .secondarySubScale)))),
      (MPVOption.Subtitles.subPos, .double(Double(Preference.float(for: .subPos)))),
      (MPVOption.Subtitles.secondarySubPos, .double(Double(Preference.float(for: .secondarySubPos)))),
      (MPVOption.Subtitles.subUseMargins, .flag(Preference.bool(for: .displayInLetterBox))),
      (MPVOption.Subtitles.subAssForceMargins, .flag(Preference.bool(for: .displayInLetterBox)))
    ]
    performOrdered(preferences.filter { fileOptions[$0.0] == nil && !userOptionsContains($0.0) }.map { .set($0.0, $0.1) },
                   completion: completion)
  }

  /// Initialize the `mpv` renderer.
  ///
  /// This method creates and initializes the `mpv` renderer and sets the callback that `mpv` calls when a new video frame is available.
  ///
  /// - Note: Advanced control must be enabled for the screenshot command to work when the window flag is used. See issue
  ///         [#4822](https://github.com/iina/iina/issues/4822) for details.
  func mpvInitRendering() {
    precondition(Thread.isMainThread)
    guard !renderingStarted else { return }
    renderingStarted = true
    whenReady { [weak self] ready in
      guard let self else { return }
      guard ready, !self.quitEnqueuePending, !self.destructionRequested else {
        self.finishRenderingInitialization()
        return
      }
      self.createRenderingContext()
    }
  }

  private func createRenderingContext() {
    guard let mpv else {
      fatalError("mpvInitRendering() should be called after mpv handle being initialized!")
    }
#if IINA_ENABLE_METAL_RENDERER
    let layer = player.mainWindow.videoView.videoLayer
    layer.performRenderOperation { [self, layer] in
      guard !destructionRequested else {
        DispatchQueue.main.async { self.finishRenderingInitialization() }
        return
      }
    let apiType = UnsafeMutableRawPointer(mutating: (MPV_RENDER_API_TYPE_METAL as NSString).utf8String)
    var metalInitParams = mpv_metal_init_params(
      layer: Unmanaged.passUnretained(layer).toOpaque(),
      metal_device: layer.device.map { Unmanaged.passUnretained($0 as AnyObject).toOpaque() }
    )
    withUnsafeMutablePointer(to: &metalInitParams) { metalInitParams in
      var advanced: CInt = 1
      withUnsafeMutablePointer(to: &advanced) { advanced in
        var params = [
          mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: apiType),
          mpv_render_param(type: MPV_RENDER_PARAM_METAL_INIT_PARAMS, data: metalInitParams),
          mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL, data: advanced),
          mpv_render_param()
        ]
        chkErr(mpv_render_context_create(&mpvRenderContext, mpv, &params))
      }
    }
    mpv_render_context_set_update_callback(mpvRenderContext!, mpvUpdateCallback,
                                           mutableRawPointerOf(obj: layer))
      DispatchQueue.main.async { self.finishRenderingInitialization() }
    }
#else
    let apiType = UnsafeMutableRawPointer(mutating: (MPV_RENDER_API_TYPE_OPENGL as NSString).utf8String)
    var openGLInitParams = mpv_opengl_init_params(get_proc_address: mpvGetOpenGLFunc,
                                                  get_proc_address_ctx: nil)
    withUnsafeMutablePointer(to: &openGLInitParams) { openGLInitParams in
      var advanced: CInt = 1
      withUnsafeMutablePointer(to: &advanced) { advanced in
        var params = [
          mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: apiType),
          mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: openGLInitParams),
          mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL, data: advanced),
          mpv_render_param()
        ]
        chkErr(mpv_render_context_create(&mpvRenderContext, mpv, &params))
      }
      openGLContext = CGLGetCurrentContext()
      mpv_render_context_set_update_callback(mpvRenderContext!, mpvUpdateCallback, mutableRawPointerOf(obj: player.mainWindow.videoView.videoLayer))
    }
    finishRenderingInitialization()
#endif
  }

#if !IINA_ENABLE_METAL_RENDERER
  /// Lock the OpenGL context associated with the mpv renderer and set it to be the current context for this thread.
  ///
  /// This method is needed to meet this requirement from `mpv/render.h`:
  ///
  /// If the OpenGL backend is used, for all functions the OpenGL context must be "current" in the calling thread, and it must be the
  /// same OpenGL context as the `mpv_render_context` was created with. Otherwise, undefined behavior will occur.
  ///
  /// - Reference: [mpv render.h](https://github.com/mpv-player/mpv/blob/master/libmpv/render.h)
  /// - Reference: [Concurrency and OpenGL](https://developer.apple.com/library/archive/documentation/GraphicsImaging/Conceptual/OpenGL-MacProgGuide/opengl_threading/opengl_threading.html)
  /// - Reference: [OpenGL Context](https://www.khronos.org/opengl/wiki/OpenGL_Context)
  /// - Attention: Do not forget to unlock the OpenGL context by calling `unlockOpenGLContext`
  func lockAndSetOpenGLContext() {
    CGLLockContext(openGLContext)
    CGLSetCurrentContext(openGLContext)
  }

  /// Unlock the OpenGL context associated with the mpv renderer.
  func unlockOpenGLContext() {
    CGLUnlockContext(openGLContext)
  }
#endif

  func mpvUninitRendering(completion: @escaping () -> Void = {}) {
    destructionRequested = true
    AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &outputAddress, queue, outputChanged)
    asyncClient.invalidate()
    if let context = mpvRenderContext {
      mpv_render_context_set_update_callback(context, nil, nil)
      mpv_render_context_free(context)
      mpvRenderContext = nil
    }
    // Initialization and event reading finish before the sole handle owner frees
    // it. New wakeups only see destructionRequested; UI never waits for teardown.
    initializationQueue.async { [self] in
      queue.async { [self] in
        if let handle = mpv {
          mpv_set_wakeup_callback(handle, nil, nil)
          mpv_destroy(handle)
          mpv = nil
        }
        DispatchQueue.main.async {
          self.finishInitialization(false)
          completion()
        }
      }
    }
  }

  func mpvReportSwap() {
    guard let mpvRenderContext else { return }
    mpv_render_context_report_swap(mpvRenderContext)
  }

  func shouldRenderUpdateFrame() -> Bool {
    guard let mpvRenderContext else { return false }
    let flags: UInt64 = mpv_render_context_update(mpvRenderContext)
    return flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) > 0
  }

  /// Remove observers for YINA preferences and mpv properties.
  /// - Important: Observers **must** be removed before sending a `quit` command to mpv. Accessing a mpv core after it
  ///     has shutdown is not permitted by mpv and can trigger a crash. During shutdown mpv will emit property change events,
  ///     thus it is critical that observers be removed, otherwise they may access the core and trigger a crash.
  func removeObservers() {
    // Remove observers for YINA preferences. Must not attempt to change a mpv setting in response
    // to a YINA preference change while mpv is shutting down.
    removeOptionObservers()
    // Remove observers for mpv properties. Because 0 was passed for reply_userdata when registering
    // mpv property observers all observers can be removed in one call.
    mpv_unobserve_property(mpv, 0)
  }

  /// Remove observers for YINA preferences.
  private func removeOptionObservers() {
    ObjcUtils.silenced {
      self.optionObservers.forEach { (k, _) in
        AppEnvironment.defaults.removeObserver(self, forKeyPath: k)
      }
    }
  }

  /// Shutdown this mpv controller.
  func mpvQuit() {
    guard !quitEnqueuePending, mpv != nil else { return }
    quitEnqueuePending = true
    removeOptionObservers()
    whenReady { [weak self] ready in
      guard let self, ready, !self.destructionRequested else { return }
      self.asyncClient.flushLatest { [weak self] error in
        guard let self, !self.destructionRequested else { return }
        if error < 0 { self.log("Pending writes failed before quit (\(error))", level: .error) }
        mpv_unobserve_property(self.mpv, 0)
        // stop already committed the last frame. An idle libmpv can overwrite
        // that bookmark with an empty file or start=0 on the subsequent quit.
        self.asyncClient.get([MPVProperty.idleActive]) { [weak self] values in
          guard let self, !self.destructionRequested else { return }
          guard values[MPVProperty.idleActive] as? Bool == true else {
            self.enqueueQuit()
            return
          }
          self.suppressIdleSaveAndQuit()
        }
      }
    }
  }

  private func suppressIdleSaveAndQuit() {
    guard !destructionRequested, mpv != nil else { return }
    asyncClient.set(MPVOption.WatchLater.savePositionOnQuit, .flag(false)) { [weak self] error in
      guard let self, !self.destructionRequested else { return }
      if error == MPV_ERROR_EVENT_QUEUE_FULL.rawValue {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.suppressIdleSaveAndQuit() }
        return
      }
      if error < 0 { self.log("Failed to suppress idle save before quit (\(error))", level: .error) }
      self.enqueueQuit()
    }
  }

  private func enqueueQuit() {
    guard mpv != nil else { return }
    let status = asyncClient.command(["quit"])
    if status >= 0 {
      // The quit command follows accepted writes on mpv's dispatch queue.
      // Invalidating replies does not cancel those queued commands.
      asyncClient.invalidate()
    } else if status == MPV_ERROR_EVENT_QUEUE_FULL.rawValue {
      // Only one retry is pending while earlier replies drain.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
        guard let self, self.quitEnqueuePending else { return }
        self.enqueueQuit()
      }
    } else {
      log("Unable to queue quit command (\(status))", level: .error)
    }
  }

  // MARK: - Command & property

  private func makeCArgs(_ command: MPVCommand, _ args: [String?]) -> [String?] {
    if args.count > 0 && args.last == nil {
      Logger.fatal("Command do not need a nil suffix")
    }
    var strArgs = args
    strArgs.insert(command.rawValue, at: 0)
    strArgs.append(nil)
    return strArgs
  }

  // Send arbitrary mpv command.
  func command(_ command: MPVCommand, args: [String?] = [], checkError: Bool = true,
               level: Logger.Level = .debug, returnValueCallback: ((Int32) -> Void)? = nil) {
    guard mpv != nil else { return }
    log("Run command: \(command.rawValue) \(args.compactMap{$0}.joined(separator: " "))", level: level)
    var cargs = makeCArgs(command, args).map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
    defer {
      for ptr in cargs {
        if (ptr != nil) {
          free(UnsafeMutablePointer(mutating: ptr!))
        }
      }
    }
    let returnValue = mpv_command(self.mpv, &cargs)
    if checkError {
      chkErr(returnValue)
    } else if let cb = returnValueCallback {
      cb(returnValue)
    }
  }

  func command(rawString: String, level: Logger.Level = .debug) -> Int32 {
    log("Run command: \(rawString)", level: level)
    return mpv_command_string(mpv, rawString)
  }

  func asyncCommand(_ command: MPVCommand, args: [String?] = [], checkError: Bool = true,
                    replyUserdata: UInt64, level: Logger.Level = .debug) {
    guard mpv != nil else { return }
    log("Asynchronously run command: \(command.rawValue) \(args.compactMap{$0}.joined(separator: " "))",
        level: level)
    var cargs = makeCArgs(command, args).map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
    defer {
      for ptr in cargs {
        if (ptr != nil) {
          free(UnsafeMutablePointer(mutating: ptr!))
        }
      }
    }
    let returnValue = mpv_command_async(self.mpv, replyUserdata, &cargs)
    if checkError {
      chkErr(returnValue)
    }
  }

  func observe(property: String, format: mpv_format = MPV_FORMAT_DOUBLE) {
    mpv_observe_property(mpv, 0, property, format)
  }

  func getStringsAsync(_ names: [String], completion: @escaping ([String: String]) -> Void) {
    whenReady { [weak self] ready in
      guard ready, let self, !self.quitEnqueuePending else { completion([:]); return }
      self.asyncClient.get(names, strings: true) { values in
        completion(values.compactMapValues { $0 as? String })
      }
    }
  }

  func getPropertiesAsync(_ names: [String], completion: @escaping ([String: Any]) -> Void) {
    whenReady { [weak self] ready in
      guard ready, let self, !self.quitEnqueuePending else { completion([:]); return }
      self.asyncClient.get(names, completion: completion)
    }
  }

  func getPropertiesAsync(_ names: [String], forMedia identity: PlaybackTransport.Media,
                          completion: @escaping ([String: Any]) -> Void) {
    getPropertiesAsync(names) { [weak self] values in
      guard self?.engineMedia == identity else { completion([:]); return }
      completion(values)
    }
  }

  func closingCardCapture(forMedia identity: PlaybackTransport.Media) -> WelcomeArtworkRequest.Capture {
    { [weak self] completion in
      guard let self, self.engineMedia == identity else { completion(nil); return }
      self.asyncClient.command(["screenshot-raw", "video", "rgba"], readResult: true) { [weak self] value, error in
        guard error >= 0, self?.engineMedia == identity else { completion(nil); return }
        completion(value as? [String: Any])
      }
    }
  }

  func performOrdered(_ actions: [MPVAsyncClient.Action], completion: @escaping (Int32) -> Void = { _ in }) {
    let rendered = actions.map { action -> MPVAsyncClient.Action in
      if case .set(let name, .flag(let flag)) = action {
        return .set(name, .flag(subtitlePresentation.renderedValue(flag, for: name)))
      }
      return action
    }
    whenReady { [weak self] ready in
      guard ready, let self, !self.quitEnqueuePending else {
        completion(MPV_ERROR_UNINITIALIZED.rawValue)
        return
      }
      self.asyncClient.performOrdered(rendered) { [weak self] error in
      for action in actions {
        if case .set(let name, _) = action { self?.previewSettingsChanged(name) }
      }
        completion(error)
      }
    }
  }

  func setAsync(_ name: String, _ value: MPVAsyncClient.Value, coalescing: Bool = false) {
    var value = value
    if case .flag(let desired) = value {
      value = .flag(subtitlePresentation.renderedValue(desired, for: name))
    }
    let renderedValue = value
    whenReady { [weak self] ready in
      guard ready, let self, !self.quitEnqueuePending else { return }
      if coalescing { self.asyncClient.setLatest(name, renderedValue) }
      else { self.asyncClient.set(name, renderedValue) { [weak self] error in
      if error < 0 { self?.log("Async property failed: \(name) (\(error))", level: .warning) }
    } }
      self.previewSettingsChanged(name)
    }
  }

  private func previewSettingsChanged(_ name: String) {
#if IINA_ENABLE_METAL_RENDERER
    guard MPVPreviewRenderer.optionNames.contains(name) else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.player.postNotification(.yinaPreviewSettingsChanged)
    }
#endif
  }

  // Set property
  func setFlag(_ name: String, _ flag: Bool, level: Logger.Level = .debug) {
    previewSettingsChanged(name)
    log("Set property: \(name)=\(flag)", level: level)
    var data: Int32 = subtitlePresentation.renderedValue(flag, for: name) ? 1 : 0
    mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &data)
  }

  func setInt(_ name: String, _ value: Int, level: Logger.Level = .debug) {
    previewSettingsChanged(name)
    log("Set property: \(name)=\(value)", level: level)
    var data = Int64(value)
    mpv_set_property(mpv, name, MPV_FORMAT_INT64, &data)
  }

  func setDouble(_ name: String, _ value: Double, level: Logger.Level = .debug) {
    previewSettingsChanged(name)
    log("Set property: \(name)=\(value)", level: level)
    var data = value
    mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &data)
  }

  @discardableResult
  func setString(_ name: String, _ value: String, level: Logger.Level = .debug) -> Int32 {
    previewSettingsChanged(name)
    log("Set property: \(name)=\(value)", level: level)
    return mpv_set_property_string(mpv, name, value)
  }

  @discardableResult
  func setStringToDefault(_ name: String, level: Logger.Level = .debug) -> Int32 {
    guard let value = MPVOptionDefaults.shared.getString(name) else {
      log("Failed to obtain default for option: \(name)", level: .error)
      return MPV_ERROR_OPTION_NOT_FOUND.rawValue
    }
    log("Set property to default: \(name)=\(value)", level: level)
    return mpv_set_property_string(mpv, name, value)
  }

  func getEnum<T: MPVOptionValue>(_ name: String) -> T {
    guard let value = getString(name) else {
      return T.defaultValue
    }
    return T.init(rawValue: value) ?? T.defaultValue
  }

  func getInt(_ name: String) -> Int {
    var data = Int64()
    mpv_get_property(mpv, name, MPV_FORMAT_INT64, &data)
    return Int(data)
  }

  func getDouble(_ name: String) -> Double {
    var data = Double()
    mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &data)
    return data
  }

  func getFlag(_ name: String) -> Bool {
    var data = Int32()
    mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &data)
    return data > 0
  }

  func getString(_ name: String) -> String? {
    let cstr = mpv_get_property_string(mpv, name)
    let str: String? = cstr == nil ? nil : String(cString: cstr!)
    mpv_free(cstr)
    return str
  }

  static func decodeFilter(_ value: Any?) -> MPVFilter? {
    guard let entry = value as? [String: Any], let name = entry["name"] as? String else { return nil }
    return MPVFilter(name: name, label: entry["label"] as? String, params: entry["params"] as? [String: String])
  }

  /// Keep mpv's encoded parameters intact when removing an unlabeled filter.
  /// The owner queue serializes the read/modify/write against other owner operations.
  func removeFilter(_ name: String, _ index: Int, expected: MPVFilter,
                    forMedia identity: PlaybackTransport.Media, completion: @escaping (Bool) -> Void) {
    guard (name == MPVProperty.vf || name == MPVProperty.af), index >= 0 else { completion(false); return }
    whenReady { [weak self] ready in
      guard let self, ready, !self.quitEnqueuePending else { completion(false); return }
      self.initializationQueue.async { [self] in
        let success = self.removeFilterOnOwner(name, index, expected: expected, forMedia: identity)
        DispatchQueue.main.async { completion(success) }
      }
    }
  }

  private func removeFilterOnOwner(_ name: String, _ index: Int, expected: MPVFilter,
                                   forMedia identity: PlaybackTransport.Media) -> Bool {
    dispatchPrecondition(condition: .onQueue(initializationQueue))
    guard !destructionRequested, engineMedia == identity, let mpv else { return false }
    var original = mpv_node()
    guard mpv_get_property(mpv, name, MPV_FORMAT_NODE, &original) >= 0 else { return false }
    defer { mpv_free_node_contents(&original) }
    guard original.format == MPV_FORMAT_NODE_ARRAY,
          let list = original.u.list?.pointee, let values = list.values, index < Int(list.num),
          let entry = try? MPVNode.parse(values[index]), Self.decodeFilter(entry) == expected else { return false }

    // Copy only the list. The nested nodes still borrow the original allocation.
    var remaining = Array(UnsafeBufferPointer(start: values, count: Int(list.num)))
    remaining.remove(at: index)
    return remaining.withUnsafeMutableBufferPointer { buffer in
      var replacement = mpv_node_list()
      replacement.num = Int32(buffer.count)
      replacement.values = buffer.baseAddress
      return withUnsafeMutablePointer(to: &replacement) { list in
        var node = mpv_node()
        node.format = MPV_FORMAT_NODE_ARRAY
        node.u.list = list
        return mpv_set_property(mpv, name, MPV_FORMAT_NODE, &node) >= 0
      }
    }
  }

  func getNode(_ name: String) -> Any? {
    var node = mpv_node()
    mpv_get_property(mpv, name, MPV_FORMAT_NODE, &node)
    let parsed = try? MPVNode.parse(node)
    mpv_free_node_contents(&node)
    return parsed
  }

  func setNode(_ name: String, _ value: Any) {
    guard var node = try? MPVNode.create(value) else {
      log("setNode: cannot encode value for \(name)", level: .error)
      return
    }
    log("Set property: \(name)=<a mpv node>")
    mpv_set_property(mpv, name, MPV_FORMAT_NODE, &node)
    MPVNode.free(node)
  }

  /// Returns the given node map value as an `Int`.
  ///
  /// This method is intended to be used when extracting values from a `MPV_FORMAT_NODE_MAP` `mpv_node` that contains
  /// mixed types.
  /// - Note: Zero is returned for `nil` values to match the behavior of `getInt`.
  /// - Parameter value:Value from a mpv node map.
  /// - Returns: The given value converted to an `Int`.
  static func nodeValueAsInt(_ value: Any?) -> Int {
    guard let asInt64 = value as? Int64 else { return 0 }
    return Int(asInt64)
  }

  // MARK: - Hooks

  func addHook(_ name: MPVHook, priority: Int32 = 0, hook: MPVHookValue) {
    $hooks.withLock {
      mpv_hook_add(mpv, hookCounter, name.rawValue, priority)
      $0[hookCounter] = hook
      hookCounter += 1
    }
  }

  func removeHooks(withIdentifier id: String) {
    $hooks.withLock { hooks in
      hooks.filter { (k, v) in v.isJavascript && v.id == id }.keys.forEach { hooks.removeValue(forKey: $0) }
    }
  }

  // MARK: - Events

  // Read event and handle it async
  /// Long-lived consumer for mpv's event queue.
  ///
  /// mpv's wakeup callback can fire many times a second while a file is playing. Dispatching a fresh
  /// block to the controller queue on every wakeup meant a steady stream of block/unblock cycles on
  /// a thread that then immediately parked again in `mpv_wait_event`. Instead a single block is
  /// started once and loops until the queue drains or the core shuts down.
  private var isReadingEvents = false
  private var engineMediaSerial: UInt64 = 0
  @Atomic private var engineMedia: PlaybackTransport.Media? = nil

  private func readEvents() {
    queue.async { [weak self] in
      guard let self, !self.isReadingEvents else { return }
      self.isReadingEvents = true
      defer { self.isReadingEvents = false }
      while self.mpv != nil && !self.destructionRequested {
        let event = mpv_wait_event(self.mpv, 0)!
        let eventId = event.pointee.event_id
        // Do not deal with mpv-event-none
        if eventId == MPV_EVENT_NONE {
          break
        }
        self.handleEvent(event)
        // Must stop reading events once the mpv core is shutdown.
        if eventId == MPV_EVENT_SHUTDOWN {
          break
        }
      }
    }
  }

  // Handle the event
  private func handleEvent(_ event: UnsafePointer<mpv_event>) {
    let eventId = event.pointee.event_id
    if asyncClient.consume(event.pointee) { return }

    switch eventId {
    case MPV_EVENT_SHUTDOWN:
      asyncClient.invalidate()
      DispatchQueue.main.async {
        self.player.mpvHasShutdown()
      }

#if DEBUG
    case MPV_EVENT_LOG_MESSAGE:
      let dataOpaquePtr = OpaquePointer(event.pointee.data)
      let msg = UnsafeMutablePointer<mpv_event_log_message>(dataOpaquePtr)
      let prefix = String(cString: (msg?.pointee.prefix)!)
      let level = String(cString: (msg?.pointee.level)!)
      let text = String(cString: (msg?.pointee.text)!).trimmingCharacters(in: .newlines)
      log("[\(prefix)] \(level): \(text)", level: logLevelMap[level] ?? .verbose)
      // Decoder/renderer failures must remain diagnosable when file logging is disabled.
      // Message text stays private because mpv can include media paths or URLs.
      os_log("mpv prefix=%{public}@ level=%{public}@ message=%{private}@",
             log: playbackFailureLog, type: .error, prefix, level, text)
#endif

    case MPV_EVENT_HOOK:
      let userData = event.pointee.reply_userdata
      let hookEvent = event.pointee.data.bindMemory(to: mpv_event_hook.self, capacity: 1).pointee
      let hookID = hookEvent.id
      guard let hook = $hooks.withLock({ $0[userData] }) else {
        // Hook not found, probably because it's from an unloaded plugin.
        // Still need to call hook_continue otherwise it will stuck.
        log("Hook \(hookID) not found", level: .warning)
        mpv_hook_continue(self.mpv, hookID)
        break
      }
      hook.call {
        mpv_hook_continue(self.mpv, hookID)
      }

    case MPV_EVENT_PROPERTY_CHANGE:
      let dataOpaquePtr = OpaquePointer(event.pointee.data)
      if let property = UnsafePointer<mpv_event_property>(dataOpaquePtr)?.pointee {
        let propertyName = String(cString: property.name)
        handlePropertyChange(propertyName, property)
      }

    case MPV_EVENT_AUDIO_RECONFIG: updateAtmosOutput()

    case MPV_EVENT_VIDEO_RECONFIG:
      let identity = engineMedia
      DispatchQueue.main.async { self.player.onVideoReconfig(identity) }

    case MPV_EVENT_START_FILE:
      resetPlaybackObservation()
      guard let data = event.pointee.data else { break }
      let start = data.load(as: mpv_event_start_file.self)
      engineMediaSerial &+= 1
      let identity = PlaybackTransport.Media(serial: engineMediaSerial, playlistEntry: start.playlist_entry_id)
      engineMedia = identity
      guard let path = getString(MPVProperty.path) else { break }
      DispatchQueue.main.async { [self] in
        _ = player.fileStarted(path: path, identity: identity)
      }

    case MPV_EVENT_FILE_LOADED:
      guard let identity = engineMedia else { break }
      DispatchQueue.main.async { self.player.fileLoaded(identity) }

    case MPV_EVENT_SEEK:
      let identity = engineMedia
      DispatchQueue.main.async { [self] in
        guard player.playbackSeeking(identity) else { return }
        player.finishSubtitleDissolve()
        // When playback is paused the display link may be shutdown in order to not waste energy.
        // It must be running when seeking to avoid slowdowns caused by mpv waiting for YINA to call
        // mpv_render_report_swap.
        player.mainWindow.videoView.displayActive()
        if needRecordSeekTime {
          recordedSeekStartTime = CACurrentMediaTime()
        }
        player.syncUI(.time)
      }

    case MPV_EVENT_PLAYBACK_RESTART:
      let identity = engineMedia
      DispatchQueue.main.async { [self] in
        guard player.playbackRestarted(identity) else { return }
        // When playback is paused the display link may be shutdown in order to not waste energy.
        // The display link will be restarted while seeking. If playback is paused shut it down
        // again.
        if player.info.state == .paused && !player.info.isSeeking {
          player.mainWindow.videoView.displayIdle()
        }
        if needRecordSeekTime {
          recordedSeekTimeListener?(CACurrentMediaTime() - recordedSeekStartTime)
          recordedSeekTimeListener = nil
          needRecordSeekTime = false
        }
        player.syncUI(.time)
      }

    case MPV_EVENT_END_FILE:
      let end = event.pointee.data.load(as: mpv_event_end_file.self)
      let reason = end.reason
      let dueToStopCommand = reason == MPV_END_FILE_REASON_STOP
      let completed = reason == MPV_END_FILE_REASON_EOF
      let failed = reason == MPV_END_FILE_REASON_ERROR &&
        (end.error == MPV_ERROR_LOADING_FAILED.rawValue || end.error == MPV_ERROR_GENERIC.rawValue)
      let identity = engineMedia
      DispatchQueue.main.async {
        self.player.fileEnded(dueToStopCommand, completed: completed,
                              failed: failed, playlistEntryID: end.playlist_entry_id, identity: identity)
      }

    case MPV_EVENT_COMMAND_REPLY:
      let reply = event.pointee.reply_userdata
      if reply == MPVController.UserData.screenshot {
        let code = event.pointee.error
        guard code >= 0 else {
          let error = String(cString: mpv_error_string(code))
          log("Cannot take a screenshot, mpv API error: \(error), Return value: \(code)", level: .error)
          // Unfortunately the mpv API does not provide any details on the failure. The error
          // code returned maps to "error running command", so all the alert can report is
          // that we cannot take a screenshot.
          DispatchQueue.main.async {
            Utility.showAlert("screenshot.error_taking")
          }
          break
        }
        guard let url = Self.screenshotURL(from: event.pointee) else {
          log("Screenshot reply did not include a filename", level: .warning)
          break
        }
        DispatchQueue.main.async { self.player.screenshotCallback(at: url) }
      }

    case MPV_EVENT_QUEUE_OVERFLOW:
      // The mpv event system uses an event queue of limited size. If events are not read quickly
      // enough the queue can overflow resulting in events being dropped. This event indicates the
      // ringbuffer overflowed and at least one event was dropped. YINA can recover from the loss of
      // some types of mpv events, but certain mpv events are critical. If a critical event is
      // discarded YINA will experience severe malfunctions. For this reason most of the work of
      // processing an event is dispatched to other queues so that MPVController can move on to
      // reading the next event. This event indicates something went wrong and YINA failed to read
      // events fast enough. As YINA has been ignoring this event we don't know if this has been
      // occurring. For now log this as an error. May want to switch to an alert in the future.
      log("Critical failure, mpv events lost, queue overflowed", level: .error)

    default: break
      // let eventName = String(cString: mpv_event_name(eventId))
      // Utility.log("mpv event (unhandled): \(eventName)")
    }

    // This code is running in the tsmc.yina.controller dispatch queue. We must not run
    // plugins from a task in this queue. Accessing EventController data from a thread in this queue
    // results in data races that can cause a crash. See issue 3986.
    DispatchQueue.main.async { [self] in
      let eventName = "mpv.\(String(cString: mpv_event_name(eventId)))"
      player.events.emit(.init(eventName))
    }
  }

  // MARK: - Property listeners

  private let playbackValuesLock = NSLock()
  private var pendingPlaybackValues: [String: Any] = [:]
  private var playbackDeliveryPending = false
  private var playbackDeliveryGeneration: UInt64 = 0

  func resetPlaybackObservation() {
    playbackValuesLock.lock()
    playbackDeliveryGeneration &+= 1
    pendingPlaybackValues.removeAll(keepingCapacity: true)
    playbackDeliveryPending = false
    playbackValuesLock.unlock()
  }

  private func receivePlaybackValue(_ name: String, _ property: mpv_event_property) -> Bool {
    let names = [MPVProperty.timePos, MPVProperty.pausedForCache, MPVProperty.duration, MPVProperty.eofReached, MPVOption.WatchLater.savePositionOnQuit,
                 MPVProperty.timeRemainingFull, MPVProperty.playtimeRemainingFull]
    guard names.contains(name) else { return false }
    guard let data = property.data else { return true }
    let value: Any
    if property.format == MPV_FORMAT_DOUBLE { value = data.load(as: Double.self) }
    else if property.format == MPV_FORMAT_FLAG { value = data.load(as: Int32.self) != 0 }
    else { return true }
    playbackValuesLock.lock()
    pendingPlaybackValues[name] = value
    if AppEnvironment.sharedShowEnabled && name == MPVProperty.timePos {
      pendingPlaybackValues["shared-show-observed-at"] = ProcessInfo.processInfo.systemUptime
    }
    let schedule = !playbackDeliveryPending
    let generation = playbackDeliveryGeneration
    let identity = engineMedia
    playbackDeliveryPending = true
    playbackValuesLock.unlock()
    if schedule {
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.playbackValuesLock.lock()
        guard self.playbackDeliveryGeneration == generation else {
          self.playbackValuesLock.unlock()
          return
        }
        let values = self.pendingPlaybackValues
        self.pendingPlaybackValues.removeAll(keepingCapacity: true)
        self.playbackDeliveryPending = false
        self.playbackValuesLock.unlock()
        self.player.updateObservedPlayback(values, identity: identity)
      }
    }
    return true
  }

  private func handlePropertyChange(_ name: String, _ property: mpv_event_property) {
    if receivePlaybackValue(name, property) { return }
    previewSettingsChanged(name)

    switch name {

    case "sub-text", "secondary-sub-text":
      let pointer = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee
      let text = pointer.map { String(cString: $0) } ?? ""
      DispatchQueue.main.async { self.player.updateSubtitleText(text, secondary: name == "secondary-sub-text") }

    case MPVProperty.audioDeviceList:
      DispatchQueue.main.async { self.player.audioDeviceListChanged() }

    case MPVProperty.audioDevice:
      updateAtmosOutput()
      DispatchQueue.main.async { self.player.audioDeviceChanged() }

    case MPVProperty.osdDimensions:
      let node = property.data?.assumingMemoryBound(to: mpv_node.self)
      let size = node.flatMap { try? MPVNode.parse($0.pointee) } as? [String: Any]
      let width = size?["w"] as? Int64 ?? 0, height = size?["h"] as? Int64 ?? 0
      let margin = size?["mt"] as? Int64 ?? 0
      DispatchQueue.main.async { [weak self] in
        guard let self, self.player.mainWindow.loaded else { return }
        self.player.mainWindow.notchPictureDidChange(width: width, height: height, top: margin)
      }
    case MPVProperty.videoParams:
      DispatchQueue.main.async { self.player.postNotification(.yinaVideoParamsChanged) }

    case MPVProperty.videoParamsRotate:
      guard let rotation = UnsafePointer<Int>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVProperty.videoParamsRotate, property.format)
        break
      }
      DispatchQueue.main.async { self.player.mainWindow.rotation = rotation }

    case MPVProperty.videoParamsPrimaries:
      fallthrough;

    case MPVProperty.videoParamsGamma:
      DispatchQueue.main.async { self.player.refreshEdrMode() }

    case MPVOption.TrackSelection.vid:
      let selectedID = property.data.map { Int($0.load(as: Int64.self)) } ?? 0
      DispatchQueue.main.async { self.player.vidChanged(selectedID) }

    case MPVOption.TrackSelection.aid:
      let selectedID = property.data.map { Int($0.load(as: Int64.self)) } ?? 0
      DispatchQueue.main.async { self.player.aidChanged(selectedID) }

    case MPVOption.TrackSelection.sid:
      let selectedID = property.data.map { Int($0.load(as: Int64.self)) } ?? 0
      DispatchQueue.main.async { self.player.sidChanged(selectedID) }

    case MPVOption.Subtitles.secondarySid:
      let selectedID = property.data.map { Int($0.load(as: Int64.self)) } ?? 0
      DispatchQueue.main.async { self.player.secondarySidChanged(selectedID) }

    case MPVOption.PlaybackControl.pause:
      guard property.format == MPV_FORMAT_FLAG, let data = property.data else {
        logPropertyValueError(MPVOption.PlaybackControl.pause, property.format)
        break
      }
      let paused = data.load(as: Int32.self) != 0
      let identity = engineMedia
#if DEBUG
      player.playbackTrace?.record("pause-observer-mpv", "paused=\(paused)")
#endif
      DispatchQueue.main.async { self.player.pauseChanged(paused, identity: identity) }

    case MPVProperty.chapter:
      guard let data = property.data else { break }
      let chapter = Int(data.load(as: Int64.self))
      let identity = engineMedia
      DispatchQueue.main.async {
        guard self.engineMedia == identity else { return }
        self.player.chapterChanged(chapter)
      }

    case MPVOption.PlaybackControl.speed:
      guard let speed = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.PlaybackControl.speed, property.format)
        break
      }
      DispatchQueue.main.async { self.player.speedChanged(speed) }

    case MPVOption.PlaybackControl.loopPlaylist, MPVOption.PlaybackControl.loopFile:
      let value = property.data?.load(as: UnsafePointer<CChar>?.self).map { String(cString: $0) }
      DispatchQueue.main.async { self.player.loopModesChanged(name, value: value) }

    case MPVOption.PlaybackControl.abLoopA, MPVOption.PlaybackControl.abLoopB, MPVOption.PlaybackControl.abLoopCount:
      let value = property.data?.load(as: UnsafePointer<CChar>?.self).map { String(cString: $0) }
      DispatchQueue.main.async { self.player.abLoopPropertyChanged(name, value: value) }

    case MPVOption.Video.deinterlace:
      guard let data = UnsafePointer<Bool>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Video.deinterlace, property.format)
        break
      }
      DispatchQueue.main.async { [self] in
        // this property will fire a change event at file start
        if player.info.deinterlace != data {
          player.info.deinterlace = data
        }
        player.postNotification(.yinaDeinterlaceChanged)
      }

    case MPVOption.Video.hwdec:
      let data = String(cString: property.data.assumingMemoryBound(to: UnsafePointer<UInt8>.self).pointee)
      DispatchQueue.main.async { [self] in
        if player.info.hwdec != data {
          player.info.hwdec = data
        }
        player.postNotification(.yinaHwdecChanged)
      }

    case MPVOption.Video.videoRotate:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Video.videoRotate, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { self.player.info.rotation = intData }

    case MPVOption.Audio.mute:
      guard let data = UnsafePointer<Bool>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Audio.mute, property.format)
        break
      }
      DispatchQueue.main.async { [self] in
        player.info.isMuted = data
        player.syncUI(.volume)
      }

    case MPVOption.Audio.volume:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Audio.volume, property.format)
        break
      }
      DispatchQueue.main.async { [self] in
        guard player.info.state != .shuttingDown, player.info.state != .shutDown else { return }
        if Preference.bool(for: .lockVolumeAt100), data != 100 {
          // Catch commands from plugins, IPC, and compound custom key bindings as well.
          if getDouble(MPVOption.Audio.volume) != 100 {
            setDouble(MPVOption.Audio.volume, 100, level: .verbose)
          }
          return
        }
        guard data >= PlayerCore.minimumVolume else {
          player.setVolume(PlayerCore.minimumVolume)
          return
        }
        player.info.volume = data
        player.syncUI(.volume)
      }

    case MPVOption.Audio.audioDelay:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Audio.audioDelay, property.format)
        break
      }
      DispatchQueue.main.async { [self] in
        player.info.audioDelay = data
        player.postNotification(.yinaAudioDelayChanged)
      }

    case MPVOption.Subtitles.subVisibility:
      if let visible = UnsafePointer<Bool>(OpaquePointer(property.data))?.pointee {
        DispatchQueue.main.async {
          guard self.subtitlePresentation.acceptsObservation(visible, for: name) else { return }
          self.player.subtitleVisibilityReportedByMPV(visible)
        }
      }

    case MPVOption.Subtitles.secondarySubVisibility:
      if let visible = UnsafePointer<Bool>(OpaquePointer(property.data))?.pointee {
        DispatchQueue.main.async {
          guard self.subtitlePresentation.acceptsObservation(visible, for: name) else { return }
          self.player.secondSubVisibilityChanged(visible)
        }
      }

    case MPVOption.Subtitles.secondarySubDelay:
      fallthrough
    case MPVOption.Subtitles.subDelay:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(name, property.format)
        break
      }
      guard name == MPVOption.Subtitles.subDelay else {
        DispatchQueue.main.async { self.player.secondarySubDelayChanged(data) }
        break
      }
      DispatchQueue.main.async { self.player.subDelayChanged(data) }

    case MPVOption.Subtitles.subScale, MPVOption.Subtitles.secondarySubScale:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(name, property.format)
        break
      }
      DispatchQueue.main.async { self.player.subScaleChanged(data, forPrimary: name == MPVOption.Subtitles.subScale) }

    case MPVOption.Subtitles.secondarySubPos:
      fallthrough
    case MPVOption.Subtitles.subPos:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(name, property.format)
        break
      }
      if name == MPVOption.Subtitles.subPos {
        DispatchQueue.main.async { self.player.subPosChanged(data) }
      } else {
        DispatchQueue.main.async { self.player.secondarySubPosChanged(data) }
      }

    case "midtones", "midtones-auto", "midtones-limit", "midtones-current":
      guard let data = property.data?.load(as: Int64.self) else { break }
      DispatchQueue.main.async { [self] in
        switch name {
        case "midtones-auto": player.info.automaticMidtones = Int(data)
        case "midtones-limit": player.info.midtonesLimit = Int(data)
        case "midtones-current":
          player.info.currentMidtones = Int(data)
          PlaybackSettingsWindowController.updateMidtones(Int(data), for: player)
          return
        default: player.info.midtones = Int(data)
        }
        player.postNotification(.yinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.contrast:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.contrast, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.contrast = intData
        player.postNotification(.yinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.hue:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.hue, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.hue = intData
        player.postNotification(.yinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.brightness:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.brightness, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.brightness = intData
        player.postNotification(.yinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.gamma:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.gamma, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.gamma = intData
        player.postNotification(.yinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.saturation:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.saturation, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.saturation = intData
        player.postNotification(.yinaVideoEqualizerChanged)
      }

    // following properties may change before file loaded

    case MPVProperty.playlistCount, MPVProperty.playlist:
      DispatchQueue.main.async { self.player.playlistChanged() }

    case MPVProperty.trackList:
      DispatchQueue.main.async { self.player.trackListChanged() }

    case MPVProperty.vf:
      DispatchQueue.main.async { [self] in
        player.vfChanged()
      }

    case MPVProperty.af:
      DispatchQueue.main.async { self.player.afChanged() }

    case MPVOption.Window.fullscreen:
      guard let data = property.data else { break }
      let flag = data.load(as: Int32.self) != 0
      DispatchQueue.main.async { self.player.fullscreenChanged(flag) }

    case MPVOption.Window.ontop:
      guard let data = property.data else { break }
      let flag = data.load(as: Int32.self) != 0
      DispatchQueue.main.async { self.player.ontopChanged(flag) }

    case MPVOption.Window.windowScale:
      guard let data = property.data else { break }
      let scale = data.load(as: Double.self)
      DispatchQueue.main.async { self.player.windowScaleChanged(scale) }

    case MPVProperty.mediaTitle:
      let value = property.data?.load(as: UnsafePointer<CChar>?.self).map { String(cString: $0) }
      let identity = engineMedia
      DispatchQueue.main.async {
        guard self.engineMedia == identity else { return }
        self.player.mediaTitleChanged(value)
      }

    case MPVProperty.idleActive:
      guard let idleActive = UnsafePointer<Bool>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVProperty.idleActive, property.format)
        break
      }
      guard idleActive else { break }
      let identity = engineMedia
      DispatchQueue.main.async { self.player.idleActiveChanged(identity) }

    case "current-tracks/audio/codec-profile":
      updateAtmosOutput()

    case MPVProperty.currentAo:
      updateAtmosOutput()
      DispatchQueue.main.async { self.player.currentAoChanged() }

    default:
      // Utility.log("MPV property changed (unhandled): \(name)")
      break
    }

    // mpv invalidates property.data on the next mpv_wait_event call.
    let data: Any
    if let value = property.data, property.format != MPV_FORMAT_NONE {
      switch property.format {
      case MPV_FORMAT_FLAG:
        data = value.load(as: Int32.self) != 0
      case MPV_FORMAT_INT64:
        data = value.load(as: Int64.self)
      case MPV_FORMAT_DOUBLE:
        data = value.load(as: Double.self)
      case MPV_FORMAT_STRING:
        if let string = value.load(as: UnsafePointer<CChar>?.self) {
          data = String(cString: string)
        } else {
          data = NSNull()
        }
      default:
        data = 0
      }
    } else {
      data = NSNull()
    }

    // Listener lookup and plugin delivery both belong on the main queue. See IINA #3986.
    DispatchQueue.main.async { [self] in
      let eventName = EventController.Name("mpv.\(name).changed")
      if player.events.hasListener(for: eventName) {
        player.events.emit(eventName, data: data)
      }
    }
  }

  // MARK: - User Options

  private enum UserOptionType {
    case bool, int, float, string, color, other
  }

  private struct OptionObserverInfo {
    typealias Transformer = (Preference.Key) -> String?

    var prefKey: Preference.Key
    var optionName: String
    var valueType: UserOptionType
    /** input a pref key and return the option value (as string) */
    var transformer: Transformer?

    init(_ prefKey: Preference.Key, _ optionName: String, _ valueType: UserOptionType, _ transformer: Transformer?) {
      self.prefKey = prefKey
      self.optionName = optionName
      self.valueType = valueType
      self.transformer = transformer
    }
  }

  @Atomic private(set) var atmosAvailable = false

  private func audioPassthroughCodecs() -> String {
    var codecs: [String] = []
    if Preference.bool(for: .spdifAC3) { codecs.append("ac3") }
    if Preference.bool(for: .spdifDTS) { codecs.append("dts") }
    if Preference.bool(for: .spdifDTSHD) { codecs.append("dts-hd") }
    let useEAC3 = atmosAvailable ? Preference.bool(for: .atmosSpatialization) : Preference.bool(for: .spdifEAC3)
    if useEAC3 { codecs.append("eac3") }
    if Preference.bool(for: .spdifTRUEHD) { codecs.append("truehd") }
    return codecs.joined(separator: ",")
  }

  func refreshAtmosAvailability() {
    queue.async { [weak self] in self?.updateAtmosOutput() }
  }

  // Runs on the engine event queue after track detection or an output change.
  private func updateAtmosOutput() {
    guard !destructionRequested, mpv != nil else { return }
    let eligible = getString("current-tracks/audio/codec") == "eac3"
      && getString("current-tracks/audio/codec-profile")?.localizedCaseInsensitiveContains("Atmos") == true
      && getString(MPVProperty.currentAo) == "avfoundation"
      && getFlag("options/ao-avfoundation-native-atmos")
      && !userOptionsContains(MPVOption.Audio.audioSpdif)
    let device = getString(MPVProperty.audioDevice) ?? "auto"
    let prefix = "avfoundation/"
    let uid = device.hasPrefix(prefix) ? String(device.dropFirst(prefix.count)) : nil
    let available = eligible && (device == "auto" || uid != nil)
      && YINAOutputSupportsSpatialMovies(uid as CFString?)
    guard available != atmosAvailable else { return }
    atmosAvailable = available
    DispatchQueue.main.async { self.player.postNotification(.yinaAtmosChanged) }
    let codecs = audioPassthroughCodecs()
    if getString(MPVOption.Audio.audioSpdif) != codecs {
      setString(MPVOption.Audio.audioSpdif, codecs)
    }
  }

  private var outputAddress = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultOutputDevice,
    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  private lazy var outputChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
    self?.updateAtmosOutput()
  }

  private var optionObservers: [String: [OptionObserverInfo]] = [:]

  private func setOptionFlag(_ name: String, _ flag: Bool, level: Logger.Level = .debug,
                             verboseIfDefault: Bool = false) -> Int32 {
    let value = flag ? yes_str : no_str
    return setOptionString(name, value, level: level, verboseIfDefault: verboseIfDefault)
  }

  private func setOptionFloat(_ name: String, _ value: Float, level: Logger.Level = .debug,
                              verboseIfDefault: Bool = false) -> Int32 {
    let levelToUse: Logger.Level = {
      guard verboseIfDefault, Logger.isEmitting(level),
            let defaultValue = MPVOptionDefaults.shared.getDouble(name),
            abs(Double(value).distance(to: defaultValue)) <= Double.leastNonzeroMagnitude else {
        return level
      }
      return .verbose
    }()
    log("Set option: \(name)=\(value)", level: levelToUse)
    var data = Double(value)
    return mpv_set_option(mpv, name, MPV_FORMAT_DOUBLE, &data)
  }

  private func setOptionInt(_ name: String, _ value: Int, level: Logger.Level = .debug,
                            verboseIfDefault: Bool = false) -> Int32 {
    let levelToUse: Logger.Level = verboseIfDefault && Logger.isEmitting(level) &&
      MPVOptionDefaults.shared.getInt(name) == value ? .verbose  : level
    log("Set option: \(name)=\(value)", level: levelToUse)
    var data = Int64(value)
    return mpv_set_option(mpv, name, MPV_FORMAT_INT64, &data)
  }

  @discardableResult
  private func setOptionString(_ name: String, _ value: String, level: Logger.Level = .debug,
                               verboseIfDefault: Bool = false) -> Int32 {
    let levelToUse: Logger.Level = verboseIfDefault && Logger.isEmitting(level) &&
      MPVOptionDefaults.shared.getString(name) == value ? .verbose  : level
    log("Set option: \(name)=\(value)", level: levelToUse)
    return mpv_set_option_string(mpv, name, value)
  }

  private func setOptionalOptionColor(_ name: String, _ value: String?,
                                       level: Logger.Level = .debug,
                                       verboseIfDefault: Bool = false) -> Int32 {
    guard let value else { return 0 }
    let levelToUse: Logger.Level = {
      // The default value for options of type color is currently returned by mpv in the alternative
      // string format that specifies component values in hex. Must convert to the form that uses
      // floating point to be able to compare the strings.
      guard verboseIfDefault, Logger.isEmitting(level),
            let defaultValue = MPVOptionDefaults.shared.getString(name),
            hexColorToFloat(defaultValue) == value else {
        return level
      }
      return .verbose
    }()
    return setOptionString(name, value, level: levelToUse)
  }

  private func setOptionalOptionString(_ name: String, _ value: String?, level: Logger.Level = .debug,
                                       verboseIfDefault: Bool = false) -> Int32 {
    guard let value else { return 0 }
    return setOptionString(name, value, level: level, verboseIfDefault: verboseIfDefault)
  }

  /// Set the given mpv option to the value of the given YINA setting.
  ///
  /// To reduce the amount of logging that occurs when `MPVController` initializes a mpv core this method provides a
  /// `verboseIfDefault` parameter. If this parameter is set to `true` then the value to set the mpv option to is compared to the
  /// default value for the mpv option and if the values match then the value of the `level` parameter will be ignored and the
  /// message will be logged using the `verbose` level.
  /// - Parameters:
  ///   - key: Key for the YINA setting.
  ///   - type: Type of the value of the mpv option.
  ///   - name: Name of the mpv option.
  ///   - sync: Whether to add an observer for the YINA setting that updates the mpv option when the YINA setting changes.
  ///   - level: Log level to use when logging the setting of the option.
  ///   - verboseIfDefault: Whether to use log level `verbose` if the value matches the default for the mpv option.
  ///   - transformer: Optional transformer that changes the YINA setting value to be usable as the mpv option value.
  private func setUserOption(_ key: Preference.Key, type: UserOptionType, forName name: String,
                             sync: Bool = true, level: Logger.Level = .debug,
                             verboseIfDefault: Bool = false,
                             transformer: OptionObserverInfo.Transformer? = nil) {
    var code: Int32 = 0

    let keyRawValue = key.rawValue

    switch type {
    case .int:
      code = setOptionInt(name, Preference.integer(for: key), level: level,
                          verboseIfDefault: verboseIfDefault)

    case .float:
      code = setOptionFloat(name, Preference.float(for: key), level: level,
                            verboseIfDefault: verboseIfDefault)

    case .bool:
      code = setOptionFlag(name, Preference.bool(for: key), level: level,
                           verboseIfDefault: verboseIfDefault)

    case .string:
      code = setOptionalOptionString(name, Preference.string(for: key), level: level,
                                     verboseIfDefault: verboseIfDefault)

    case .color:
      let value = Preference.string(for: key)
      code = setOptionalOptionColor(name, value, level: level, verboseIfDefault: verboseIfDefault)
      // Random error here (perhaps a Swift or mpv one), so set it twice
      // 「没有什么是 set 不了的；如果有，那就 set 两次」
      if code < 0 {
        code = setOptionalOptionColor(name, value, level: level, verboseIfDefault: verboseIfDefault)
      }

    case .other:
      guard let tr = transformer else {
        log("setUserOption: no transformer!", level: .error)
        return
      }
      if let value = tr(key) {
        code = setOptionString(name, value, level: level, verboseIfDefault: verboseIfDefault)
      } else {
        code = 0
      }
    }

    if code < 0 {
      Utility.showAlert("mpv_error", arguments: [String(cString: mpv_error_string(code)), "\(code)", name],
                        disableMenus: true)
    }

    if sync {
      if optionObservers[keyRawValue] == nil {
        AppEnvironment.defaults.addObserver(self, forKeyPath: keyRawValue, options: [.new, .old], context: nil)
        optionObservers[keyRawValue] = []
      }
      optionObservers[keyRawValue]!.append(OptionObserverInfo(key, name, type, transformer))
    }
  }

  override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
    guard !(change?[NSKeyValueChangeKey.oldKey] is NSNull) else { return }

    guard let keyPath else { return }
    if keyPath == PK.secPrefech.rawValue {
      DispatchQueue.main.async { [weak self] in self?.refreshReadAhead() }
      return
    }
    if keyPath == PK.defaultCacheSize.rawValue, userOptionsContains(MPVOption.Demuxer.demuxerMaxBytes) { return }
    if keyPath == Preference.Key.atmosSpatialization.rawValue {
      DispatchQueue.main.async { self.player.postNotification(.yinaAtmosChanged) }
    }
    guard let infos = optionObservers[keyPath] else { return }

    // Subtitle animation state belongs to the main run loop. KVO may arrive on the thread
    // which changed the preference; bridge only subtitle changes to that run loop.
    let affectsSubtitles = infos.contains { $0.optionName.hasPrefix("sub-") ||
      $0.optionName.hasPrefix("secondary-sub-") }
    if affectsSubtitles && !Thread.isMainThread {
      DispatchQueue.main.async { [self] in
        observeValue(forKeyPath: keyPath, of: nil, change: change, context: nil)
      }
      return
    }
    if keyPath == Preference.Key.subVisibility.rawValue {
      player.requestSubtitleVisibility(Preference.bool(for: .subVisibility))
      return
    }
    if affectsSubtitles { player.finishSubtitleDissolve() }

    for info in infos {
      switch info.valueType {
      case .int:
        let value = Preference.integer(for: info.prefKey)
        setAsync(info.optionName, .integer(Int64(value)))

      case .float:
        let value = Preference.float(for: info.prefKey)
        setAsync(info.optionName, .double(Double(value)))

      case .bool:
        let value = Preference.bool(for: info.prefKey)
        setAsync(info.optionName, .flag(value))

      case .string:
        if let value = Preference.string(for: info.prefKey) {
          setAsync(info.optionName, .string(value))
        }

      case .color:
        if let value = Preference.string(for: info.prefKey) {
          setAsync(info.optionName, .string(value))
        }

      case .other:
        guard let tr = info.transformer else {
          log("setUserOption: no transformer!", level: .error)
          return
        }
        if let value = tr(info.prefKey) {
          setAsync(info.optionName, .string(value))
        }
      }
    }
  }

  // MARK: - Utils

  /**
   Utility function for checking mpv api error
   */
  private func chkErr(_ status: Int32!) {
    guard status < 0 else { return }
    DispatchQueue.main.async {
      Logger.fatal("mpv API error: \"\(String(cString: mpv_error_string(status)))\", Return value: \(status!).")
    }
  }

  private func log(_ message: @autoclosure () -> String, level: Logger.Level = .debug) {
    Logger.log(message, level: level, subsystem: subsystem)
  }

  /// Log an error when a `mpv` property change event can't be processed because a property value could not be converted to the
  /// expected type.
  ///
  /// A [MPV_EVENT_PROPERTY_CHANGE](https://mpv.io/manual/stable/#command-interface-mpv-event-property-change)
  /// event contains the new value of the property. If that value could not be converted to the expected type then this method is called
  /// to log the problem.
  ///
  /// _However_ the situation is not that simple. The documentation for [mpv_observe_property](https://github.com/mpv-player/mpv/blob/023d02c9504e308ba5a295cd1846f2508b3dd9c2/libmpv/client.h#L1192-L1195)
  /// contains the following warning:
  ///
  /// "if a property is unavailable or retrieving it caused an error, `MPV_FORMAT_NONE` will be set in `mpv_event_property`, even
  /// if the format parameter was set to a different value. In this case, the `mpv_event_property.data` field is invalid"
  ///
  /// With mpv 0.35.0 we are receiving some property change events for the video-params/rotate property that do not contain the
  /// property value. This happens when the core starts before a file is loaded and when the core is stopping. At some point this needs
  /// to be investigated. For now we suppress logging an error for this known case.
  /// - Parameter property: Name of the property whose value changed.
  /// - Parameter format: Format of the value contained in the property change event.
  private func logPropertyValueError(_ property: String, _ format: mpv_format) {
    guard property != MPVProperty.videoParamsRotate || format != MPV_FORMAT_NONE else { return }
    log("""
      Value of property \(property) in the property change event could not be converted from
      \(format) to the expected type
      """, level: .error)
  }

  /// Convert the given mpv color string containing color components specified in hex to floating point.
  ///
  /// Normally color is specified in the form r/g/b, where each color component is specified as number in the range 0.0 to 1.0. It's also
  /// possible to specify the transparency by using r/g/b/a, where the alpha value 0 means fully transparent, and 1.0 means opaque.
  /// If the alpha component is not given, the color is 100% opaque. Alternatively, the color can be specified as a RGB hex triplet in the
  /// form #RRGGBB, where each 2-digit group expresses a color value in the range 0 (00) to 255 (FF). Alpha is given with #AARRGGBB.
  /// This method converts from the hex based alternative form to the floating point form.
  /// - Parameter color: Color with components specified in hex.
  /// - Returns: Color with components specified in floating point.
  private func hexColorToFloat(_ color: String) -> String {
    guard color.starts(with: "#"), color.count == 7 || color.count == 9 else {
      log("Invalid mpv hex color string: \(color)", level: .error)
      return color
    }
    var components: [String] = []
    for offset in stride(from: 1, to: color.count, by: 2) {
      let range = color.index(color.startIndex, offsetBy: offset)...color.index(color.startIndex, offsetBy: offset + 1)
      let value = Double(Int(color[range], radix: 16)!)
      components.append(String(value / 255))
    }
    guard components.count == 4 else {
      return components.joined(separator: "/")
    }
    // The alpha component comes first in the hex based form, last in the floating point form.
    let alpha = components[0]
    components.remove(at: 0)
    return "\(components.joined(separator: "/"))/\(alpha)"
  }

  /// Searches the list of user configured `mpv` options and returns `true` if the given option is present.
  /// - Parameter option: Option to look for.
  /// - Returns: `true` if the `mpv` option is found, `false` otherwise.
  private func userOptionsContains(_ option: String) -> Bool {
    guard Preference.bool(for: .enableAdvancedSettings),
          let userOptions = Preference.value(for: .userOptions) as? [[String]] else { return false }
    return userOptions.contains { $0[0] == option }
  }
}

#if !IINA_ENABLE_METAL_RENDERER
fileprivate func mpvGetOpenGLFunc(_ ctx: UnsafeMutableRawPointer?, _ name: UnsafePointer<Int8>?) -> UnsafeMutableRawPointer? {
  let symbolName: CFString = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingASCII);
  guard let addr = CFBundleGetFunctionPointerForName(CFBundleGetBundleWithIdentifier(CFStringCreateCopy(kCFAllocatorDefault, "com.apple.opengl" as CFString)), symbolName) else {
    Logger.fatal("Cannot get OpenGL function pointer!")
  }
  return addr
}
#endif

fileprivate func mpvUpdateCallback(_ ctx: UnsafeMutableRawPointer?) {
  let layer = bridge(ptr: ctx!) as ViewLayer
  layer.update()
}
