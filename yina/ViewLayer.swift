//
//  ViewLayer.swift
//  yina
//
//  Created by lhc on 27/1/2017.
//  Copyright © 2017 lhc. All rights reserved.
//

import Cocoa
#if IINA_ENABLE_METAL_RENDERER
import CoreImage
import Metal
import os.log

/// Metal-backed video layer for libmpv's gpu-next renderer.
///
/// libplacebo owns drawable acquisition, presentation, and the layer's HDR
/// pixel format/color-space configuration. YINA owns view sizing, render
/// scheduling, display detection, tone-mapping policy, and paused-frame capture.
class ViewLayer: CAMetalLayer, @unchecked Sendable {

  /// The Metal backend asks once when it creates the swapchain. A read-only
  /// cache or an older renderer simply leaves shader translation uncached.
  @objc var plMetalShaderCacheDirectory: URL? { Self.shaderDirectory }

  private static let shaderDirectory: URL? = {
    let directory = Utility.cacheURL.appendingPathComponent("MetalShaders", isDirectory: true)
    let files = FileManager.default
    do {
      try files.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      return nil
    }
    // Trim translations and compiled pipelines off the render queue.
    DispatchQueue.global(qos: .utility).async {
      let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
      guard let urls = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
      let shaders = urls.compactMap { url -> (URL, Date, Int)? in
        let name = url.pathExtension == "metallib" ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
        guard name.count == 16, name.allSatisfy(\.isHexDigit),
              let entry = try? url.resourceValues(forKeys: keys), entry.isRegularFile == true else { return nil }
        return (url, entry.contentModificationDate ?? .distantPast, entry.fileSize ?? 0)
      }
      var remaining = 8 * 1024 * 1024
      for (index, shader) in shaders.sorted(by: { $0.1 > $1.1 }).enumerated() {
        if index < 128, shader.2 <= remaining {
          remaining -= shader.2
        } else {
          try? files.removeItem(at: shader.0)
        }
      }
    }
    return directory
  }()

  private final class SnapshotRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<NSImage?, Never>?
    private var finished = false

    var isFinished: Bool {
      lock.lock(); defer { lock.unlock() }
      return finished
    }

    func install(_ continuation: CheckedContinuation<NSImage?, Never>) {
      lock.lock()
      if finished {
        lock.unlock()
        continuation.resume(returning: nil)
      } else {
        self.continuation = continuation
        lock.unlock()
      }
    }

    func finish(_ image: NSImage? = nil) {
      lock.lock()
      guard !finished else { lock.unlock(); return }
      finished = true
      let continuation = self.continuation
      self.continuation = nil
      lock.unlock()
      continuation?.resume(returning: image)
    }
  }

#if DEBUG
  @Atomic var pipTrace: PiPTransitionTrace? = nil
  @Atomic var resumeTrace: PiPTransitionTrace? = nil

  private static let openingLog = OSLog(subsystem: "tsmc.yina", category: "MediaOpening")
  @Atomic private var pendingOpeningFramePlayer: Int? = nil
  private struct OpeningProbe {
    let playerNumber: Int
    let started: CFTimeInterval
  }
  @Atomic private var openingProbe: OpeningProbe? = nil

  /// Record one actual Metal presentation and eligibility changes after each open.
  func traceNextOpeningFrame(playerNumber: Int) {
    pendingOpeningFramePlayer = playerNumber
    openingProbe = OpeningProbe(playerNumber: playerNumber, started: CACurrentMediaTime())
  }
#endif

  private struct PresentationEligibility {
    var hasTarget = false
    var visible = false
  }
  @Atomic private var presentationEligibility = PresentationEligibility()
  private var occlusionObserver: NSObjectProtocol?

  private weak var videoView: VideoView!
  private let renderQueue = DispatchQueue(label: "tsmc.yina.mpvmetal", qos: .userInteractive)
  private let snapshotQueue = DispatchQueue(label: "tsmc.yina.mpvmetal.snapshot", qos: .userInitiated)
  private let snapshotLock = Lock()
  private var pendingSnapshot: SnapshotRequest?
  // Only the first decoded picture can replace the cover. A redraw
  // qualifies once mpv has consumed a frame, including while occluded.
  private final class WelcomeFrame {
    let available: () -> Void
    // These flags belong to the serial render queue.
    var decoded = false
    var submitted = false
    init(_ available: @escaping () -> Void) { self.available = available }
  }
  @Atomic private var welcomeFrame: WelcomeFrame? = nil

  func observeWelcomeFrame(_ callback: (() -> Void)?) {
    welcomeFrame = callback.map(WelcomeFrame.init)
  }

  // Render the movie at its destination size from the first frame. Switching
  // from downscaling to upscaling during the zoom can compile a second set of
  // video shaders and leave the original picture frozen for the whole move.
  private var welcomeDrawableSize: CGSize?

  func setWelcomeViewport(on screen: NSScreen?) {
    welcomeDrawableSize = screen.map {
      CGSize(width: $0.frame.width * $0.backingScaleFactor,
             height: ($0.frame.height - $0.safeAreaInsets.top) * $0.backingScaleFactor)
    }
    contentsGravity = screen == nil ? .resizeAspect : .resizeAspectFill
    setNeedsLayout()
  }

  private lazy var imageContext = CIContext(mtlDevice: metalDevice)

  private var metalDevice: MTLDevice {
    guard let device else {
      Logger.fatal("Metal video layer has no device")
    }
    return device
  }

  @Atomic var inLiveResize = false {
    didSet { update(force: true) }
  }

  init(_ videoView: VideoView) {
    self.videoView = videoView
    super.init()
    guard let device = MTLCreateSystemDefaultDevice() else {
      Logger.fatal("Cannot create the system Metal device")
    }
    self.device = device
    framebufferOnly = false
    pixelFormat = .bgra8Unorm
    maximumDrawableCount = 3
    allowsNextDrawableTimeout = true
    autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    backgroundColor = NSColor.black.cgColor
    // Keep the last drawable fitted until mpv presents one at the new size.
    contentsGravity = .resizeAspect
    isOpaque = true
    occlusionObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
    ) { [weak self] notification in
      guard let self, let window = notification.object as? NSWindow,
            window === self.videoView?.window else { return }
      self.refreshPresentationEligibility()
    }
  }

  deinit {
    if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
  }

  /// Cache AppKit state on main using the actual video host, including system PiP.
  /// The render queue still services mpv updates while presentation is suppressed.
  func refreshPresentationEligibility() {
    precondition(Thread.isMainThread)
    let window = videoView?.window
    let hasTarget = window != nil && bounds.width > 0 && bounds.height > 0
    let hostCanPresent = videoView?.isPresentedInSystemPiP == true ||
      (window?.isVisible == true && window?.occlusionState.contains(.visible) == true)
    let visible = hasTarget && !isHidden && videoView?.isHiddenOrHasHiddenAncestor == false && hostCanPresent
    let previous = presentationEligibility
    presentationEligibility = PresentationEligibility(hasTarget: hasTarget, visible: visible)
#if DEBUG
    if let probe = openingProbe, CACurrentMediaTime() - probe.started < 15,
       previous.hasTarget != hasTarget || previous.visible != visible {
      os_log("player=%{public}d stage=presentation eligibility target=%{public}d visible=%{public}d windowVisible=%{public}d windowOccluded=%{public}d layerHidden=%{public}d viewHidden=%{public}d",
             log: Self.openingLog, type: .default, probe.playerNumber,
             hasTarget ? 1 : 0, visible ? 1 : 0, window?.isVisible == true ? 1 : 0,
             window?.occlusionState.contains(.visible) == true ? 0 : 1, isHidden ? 1 : 0,
             videoView?.isHiddenOrHasHiddenAncestor == true ? 1 : 0)
    }
#endif
    if visible && !previous.visible { update(force: true) }
  }

  override init(layer: Any) {
    let previousLayer = layer as! ViewLayer
    videoView = previousLayer.videoView
    super.init(layer: layer)
    framebufferOnly = false
    Logger.log("Created Metal view layer shadow copy")
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layoutSublayers() {
    super.layoutSublayers()
    if Thread.isMainThread { refreshPresentationEligibility() }
    let scale = contentsScale
    let size = welcomeDrawableSize ?? CGSize(width: max(bounds.width * scale, 1),
                                             height: max(bounds.height * scale, 1))
    guard drawableSize != size else { return }
#if DEBUG
    pipTrace?.record("drawable-resize", "old=\(drawableSize) new=\(size)")
#endif
    drawableSize = size
    // A view-frame notification can request a redraw before layer layout.
    // Paused playback needs another draw after the final drawable size is set.
    update(force: true)
  }

  override func nextDrawable() -> CAMetalDrawable? {
#if DEBUG
    let pip = pipTrace
    let resume = resumeTrace
    let began = pip != nil || resume != nil ? CACurrentMediaTime() : 0
#endif
    let drawable = super.nextDrawable()
#if DEBUG
    func recordDrawable(_ trace: PiPTransitionTrace?) {
      guard let trace, trace.isActive else { return }
      trace.record("drawable-acquired", "wait=\(CACurrentMediaTime() - began) available=\(drawable != nil)")
      drawable?.addPresentedHandler { drawable in
        trace.record("drawable-presented", "id=\(drawable.drawableID) presented=\(drawable.presentedTime)")
      }
    }
    recordDrawable(pip)
    recordDrawable(resume)
    let openingPlayer = $pendingOpeningFramePlayer.withLock { pending -> Int? in
      guard drawable != nil else { return nil }
      let player = pending
      pending = nil
      return player
    }
    if let openingPlayer, let drawable {
      os_log("player=%{public}d stage=first drawable acquired", log: Self.openingLog, type: .default, openingPlayer)
      drawable.addPresentedHandler { _ in
        os_log("player=%{public}d stage=first drawable presented", log: Self.openingLog, type: .default, openingPlayer)
      }
    }
#endif
    let pending = snapshotLock.withLock { () -> SnapshotRequest? in
      guard drawable != nil else { return nil }
      let pending = pendingSnapshot
      pendingSnapshot = nil
      return pending
    }

    guard let drawable else {
      failPendingSnapshot()
      return nil
    }
    if let pending, !pending.isFinished {
      drawable.addPresentedHandler { [weak self] _ in
        guard let self else {
          pending.finish()
          return
        }
        snapshotQueue.async {
          guard !pending.isFinished else { return }
          pending.finish(self.snapshot(texture: drawable.texture))
        }
      }
    }
    return drawable
  }

  func performRenderOperation(_ operation: @escaping () -> Void) {
    renderQueue.async(execute: operation)
  }

  func update(force: Bool = false) {
    enqueueRender(force: force, snapshotRequest: nil)
  }

  private func enqueueRender(force: Bool, snapshotRequest: SnapshotRequest?) {
#if DEBUG
    let entryTrace = pipTrace
    let enqueued = entryTrace == nil ? 0 : CACurrentMediaTime()
#endif
    renderQueue.async { [weak self] in
      guard let self else { return }
      guard snapshotRequest?.isFinished != true else { return }
#if DEBUG
      let dequeued = entryTrace == nil ? 0 : CACurrentMediaTime()
      entryTrace?.record("render-dequeued", "wait=\(dequeued - enqueued) force=\(force)")
#endif
      self.videoView.$isUninited.withReadLock { isUninited in
        guard !isUninited, let context = self.videoView.player.mpv.mpvRenderContext else {
          self.failPendingSnapshot()
          return
        }

#if DEBUG
        let updateBegan = entryTrace == nil ? 0 : CACurrentMediaTime()
#endif
        let needsFrame = self.videoView.player.mpv.shouldRenderUpdateFrame()
#if DEBUG
        if let entryTrace, entryTrace.isActive {
          var frame = mpv_render_frame_info()
          withUnsafeMutablePointer(to: &frame) { pointer in
            _ = mpv_render_context_get_info(context,
              mpv_render_param(type: MPV_RENDER_PARAM_NEXT_FRAME_INFO, data: pointer))
          }
          entryTrace.record("render-update", "lockWait=\(updateBegan - dequeued) updateTime=\(CACurrentMediaTime() - updateBegan) needsFrame=\(needsFrame) flags=\(frame.flags) targetTime=\(frame.target_time)")
        }
#endif
        guard force || needsFrame else { return }

        let eligibility = self.presentationEligibility
        let canPresent = eligibility.visible || (snapshotRequest != nil && eligibility.hasTarget)
        // force-window and forced redraws can both present black before
        // mpv has submitted a decoded frame. Only arm the swap for video.
        let opening = self.welcomeFrame
        if let frame = opening, !frame.decoded {
          var info = mpv_render_frame_info()
          withUnsafeMutablePointer(to: &info) { ptr in
            _ = mpv_render_context_get_info(context, mpv_render_param(type: MPV_RENDER_PARAM_NEXT_FRAME_INFO,
                                                                     data: ptr))
          }
          let present = UInt64(MPV_RENDER_FRAME_INFO_PRESENT.rawValue)
          let reused = UInt64(MPV_RENDER_FRAME_INFO_REDRAW.rawValue | MPV_RENDER_FRAME_INFO_REPEAT.rawValue)
          // mpv can consume a decoded frame while the window is hidden, or
          // Metal can drop it. For paused video the redraw may be the only
          // drawable that makes it to the screen.
          if info.flags & (present | reused) == present { frame.decoded = true }
        }
        var value: CInt = canPresent ? 0 : 1
        // Only frames going to a presentation target need to wait for their display time.
        var blockForTargetTime: CInt = canPresent ? 1 : 0
        let type = canPresent ? MPV_RENDER_PARAM_FLIP_Y : MPV_RENDER_PARAM_SKIP_RENDERING
#if DEBUG
        let pip = self.pipTrace
        let resume = self.resumeTrace
        let began = pip != nil || resume != nil ? CACurrentMediaTime() : 0
        entryTrace?.record("render-begin", "present=\(canPresent) force=\(force)")
#endif
        let result = withUnsafeMutablePointer(to: &value) { value in
          withUnsafeMutablePointer(to: &blockForTargetTime) { blockForTargetTime in
            var params = [
              mpv_render_param(type: type, data: .init(value)),
              mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: .init(blockForTargetTime)),
              mpv_render_param()
            ]
            return mpv_render_context_render(context, &params)
          }
        }
#if DEBUG
        if pip != nil || resume != nil {
          let detail = "present=\(canPresent) force=\(force) result=\(result) elapsed=\(CACurrentMediaTime() - began)"
          pip?.record("render", detail)
          resume?.record("render", detail)
        }
#endif
        // Behind an opaque picture Core Animation may never present the
        // first drawable. A successful render of a decoded frame is the
        // handoff point. Keep the picture over it during the short dissolve.
        if let frame = opening, frame.decoded, !frame.submitted, canPresent, result >= 0 {
          frame.submitted = true
          DispatchQueue.main.async(execute: frame.available)
        }
        if !eligibility.hasTarget { self.failPendingSnapshot() }
      }
    }
  }

  func captureSnapshot() async -> NSImage? {
    guard !Task.isCancelled else { return nil }
    let request = SnapshotRequest()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        request.install(continuation)
        guard !request.isFinished else { return }
        let previous = snapshotLock.withLock { () -> SnapshotRequest? in
          let previous = pendingSnapshot
          pendingSnapshot = request
          return previous
        }
        previous?.finish()
        guard !request.isFinished else {
          removePendingSnapshot(request)
          return
        }
        enqueueRender(force: true, snapshotRequest: request)

        snapshotQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
          self?.removePendingSnapshot(request)
          request.finish()
        }
      }
    } onCancel: { [weak self] in
      self?.removePendingSnapshot(request)
      request.finish()
    }
  }

  private func removePendingSnapshot(_ request: SnapshotRequest) {
    snapshotLock.withLock {
      if pendingSnapshot === request { pendingSnapshot = nil }
    }
  }

  func setRenderICCProfile(_ profile: NSColorSpace) {
    renderQueue.async { [weak self] in
      guard let self else { return }
      self.videoView.$isUninited.withReadLock { isUninited in
        guard !isUninited,
              let context = self.videoView.player.mpv.mpvRenderContext,
              var iccData = profile.iccProfileData else { return }
        iccData.withUnsafeMutableBytes { bytes in
          guard let baseAddress = bytes.baseAddress, bytes.count > 0 else { return }
          var icc = mpv_byte_array(data: baseAddress.assumingMemoryBound(to: UInt8.self), size: bytes.count)
          withUnsafeMutableBytes(of: &icc) { value in
            _ = mpv_render_context_set_parameter(context,
              mpv_render_param(type: MPV_RENDER_PARAM_ICC_PROFILE, data: value.baseAddress))
          }
        }
      }
    }
  }

  func uninitRendering(completion: @escaping () -> Void = {}) {
    // The NSView may be deinitializing: retain its engine, not its weak view link.
    let engine = videoView.player.mpv!
    renderQueue.async { [self, engine] in
      failPendingSnapshot()
      engine.mpvUninitRendering(completion: completion)
    }
  }

  private func failPendingSnapshot() {
    let pending = snapshotLock.withLock { () -> SnapshotRequest? in
      let pending = pendingSnapshot
      pendingSnapshot = nil
      return pending
    }
    pending?.finish()
  }

  private func snapshot(texture: MTLTexture) -> NSImage? {
    let options: [CIImageOption: Any] = colorspace.map { [.colorSpace: $0] } ?? [:]
    guard let image = CIImage(mtlTexture: texture, options: options),
          let cgImage = imageContext.createCGImage(image, from: image.extent) else { return nil }
    return NSImage(cgImage: cgImage,
                   size: NSSize(width: texture.width, height: texture.height))
  }
}

#else
import OpenGL.GL
import OpenGL.GL3

let glVersions: [CGLOpenGLProfile] = [
    kCGLOGLPVersion_3_2_Core,
    kCGLOGLPVersion_Legacy
]

let glFormatBase: [CGLPixelFormatAttribute] = [
    kCGLPFAOpenGLProfile,
    kCGLPFAAccelerated,
    kCGLPFADoubleBuffer
]

let glFormatSoftwareBase: [CGLPixelFormatAttribute] = [
    kCGLPFAOpenGLProfile,
    kCGLPFARendererID,
    CGLPixelFormatAttribute(UInt32(kCGLRendererGenericFloatID)),
    kCGLPFADoubleBuffer
]

let glFormatOptional: [[CGLPixelFormatAttribute]] = [
    [kCGLPFABackingStore],
    [kCGLPFAAllowOfflineRenderers]
]

let glFormat10Bit: [CGLPixelFormatAttribute] = [
    kCGLPFAColorSize,
    _CGLPixelFormatAttribute(rawValue: 64),
    kCGLPFAColorFloat
]

let glFormatAutoGPU: [CGLPixelFormatAttribute] = [
    kCGLPFASupportsAutomaticGraphicsSwitching
]

let attributeLookUp: [UInt32: String] = [
    kCGLOGLPVersion_3_2_Core.rawValue: "kCGLOGLPVersion_3_2_Core",
    kCGLOGLPVersion_Legacy.rawValue: "kCGLOGLPVersion_Legacy",
    kCGLPFAOpenGLProfile.rawValue: "kCGLPFAOpenGLProfile",
    UInt32(kCGLRendererGenericFloatID): "kCGLRendererGenericFloatID",
    kCGLPFARendererID.rawValue: "kCGLPFARendererID",
    kCGLPFAAccelerated.rawValue: "kCGLPFAAccelerated",
    kCGLPFADoubleBuffer.rawValue: "kCGLPFADoubleBuffer",
    kCGLPFABackingStore.rawValue: "kCGLPFABackingStore",
    kCGLPFAColorSize.rawValue: "kCGLPFAColorSize",
    kCGLPFAColorFloat.rawValue: "kCGLPFAColorFloat",
    kCGLPFAAllowOfflineRenderers.rawValue: "kCGLPFAAllowOfflineRenderers",
    kCGLPFASupportsAutomaticGraphicsSwitching.rawValue: "kCGLPFASupportsAutomaticGraphicsSwitching"
]

/// OpenGL layer for `VideoView`.
///
/// This class is structured to make it easier to compare it to the reference implementation in the mpv player. Methods and statements
/// are in the same order as found in the mpv source. However there are differences that cause the implementation to not match up. For
/// example YINA draws using a background thread whereas mpv uses the main thread. When YINA tested drawing on the main thread
/// the sliding animation to show and hide the side panels was _very_ slugish and moving the floating OSC was jerky.
class ViewLayer: CAOpenGLLayer {

  private weak var videoView: VideoView!

  private let mpvGLQueue = DispatchQueue(label: "tsmc.yina.mpvgl", qos: .userInteractive)

  private var bufferDepth: GLint = 8

  private let cglContext: CGLContextObj
  private let cglPixelFormat: CGLPixelFormatObj

  /// Lock to single thread calls to `display`.
  private let displayLock: NSLocking

  private var fbo: GLint = 1

  /// Lock used to allow the main thread priority access to `displayLock`.
  private var mainThreadPriorityLock = MainThreadPriorityLock()

  /// When `true` the frame needs to be rendered.
  @Atomic private var needsFlip = false

  /// When `true` drawing will proceed even if mpv indicates nothing needs to be done.
  @Atomic private var forceDraw = false

  /// Indicates whether the view is being rendered as part of a live resizing operation.
  ///
  /// This flag is used to manage setting of the
  /// [isAsynchronous](https://developer.apple.com/documentation/quartzcore/caopengllayer/isasynchronous)
  /// property. When `isAsynchronous` is `true` [canDraw](https://developer.apple.com/documentation/quartzcore/caopengllayer/candraw(incglcontext:pixelformat:forlayertime:displaytime:))
  /// is called periodically to determine if the OpenGL content should be updated. This is used when the window is being resized. When [windowDidEndLiveResize](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidendliveresize(_:))
  /// is called it is important to not set `isAsynchronous` to `false` until a draw has occurred. Setting this flag to `false`
  /// will cause `canDraw` to set `isAsynchronous` to `false` only once another drawing is in process. This reduces the
  /// likelihood of seeing a very short momentary black screen when exiting full screen mode.
  @Atomic var inLiveResize: Bool = false {
    didSet {
      if inLiveResize {
        isAsynchronous = true
      }
      update(force: true)
    }
  }

  /// Returns an initialized `ViewLayer` object.
  ///
  /// For the display lock a recursive lock is needed because the call to `CATransaction.flush()` in `display` calls
  /// `display_if_needed` which will then call `display` if layout is needed. See the discussion in PR
  /// [#5029](https://github.com/iina/iina/pull/5029).
  /// - Parameter videoView: The view this layer will be associated with.
  init(_ videoView: VideoView) {
    self.videoView = videoView
    (cglPixelFormat, bufferDepth) = ViewLayer.createPixelFormat(videoView.player)
    cglContext = ViewLayer.createContext(cglPixelFormat)
    displayLock = NSRecursiveLock()
    super.init()
    autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    backgroundColor = NSColor.black.cgColor
    if bufferDepth > 8 {
      contentsFormat = .RGBA16Float
    }
    isAsynchronous = false
    // when resized but mpv hasn't rendered a new frame,
    // the old content's aspect ratio should be preserved.
    contentsGravity = .resizeAspectFill
  }

  /// Returns an initialized shadow copy of the given layer with custom instance variables copied from `layer`.
  ///
  /// This initializer will be used when `MainWindowController.windowDidChangeBackingProperties` changes
  /// [contentsScale](https://developer.apple.com/documentation/quartzcore/calayer/1410746-contentsscale).
  /// To trigger this start YINA playing on an external monitor with a different scale factor with a MacBook in closed clamshell mode then
  /// unplug the external monitor.
  /// - Parameter layer: The layer from which custom fields should be copied.
  override init(layer: Any) {
    let previousLayer = layer as! ViewLayer
    videoView = previousLayer.videoView
    cglPixelFormat = previousLayer.cglPixelFormat
    cglContext = previousLayer.cglContext
    displayLock = previousLayer.displayLock
    super.init(layer: layer)
    autoresizingMask = previousLayer.autoresizingMask
    backgroundColor = previousLayer.backgroundColor
    wantsExtendedDynamicRangeContent = previousLayer.wantsExtendedDynamicRangeContent
    contentsFormat = previousLayer.contentsFormat
    inLiveResize = previousLayer.inLiveResize
    isAsynchronous = previousLayer.isAsynchronous
    Logger.log("Created view layer shadow copy")
  }

  required init?(coder aDecoder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  // MARK: - Draw

  override func canDraw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                        forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) -> Bool {
    // When in live resize, skip all drawing calls on the main thread.
    // Setting isAsynchronous = true is enough to prevent jittering.
    guard !(inLiveResize && Thread.isMainThread) else { return false }
    return videoView.$isUninited.withReadLock() { isUninited in
      guard !isUninited else { return false }
      if !inLiveResize {
        isAsynchronous = false
      }
      return forceDraw || videoView.player.mpv.shouldRenderUpdateFrame()
    }
  }

  override func draw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                     forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) {
    videoView.$isUninited.withReadLock() { isUninited in
      guard !isUninited else { return }

      needsFlip = false
      forceDraw = false

      let mpv = videoView.player.mpv!

      glClear(GLbitfield(GL_COLOR_BUFFER_BIT))

      var i: GLint = 0
      glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &i)
      var dims: [GLint] = [0, 0, 0, 0]
      glGetIntegerv(GLenum(GL_VIEWPORT), &dims);

      var flip: CInt = 1

      withUnsafeMutablePointer(to: &flip) { flip in
        if let context = mpv.mpvRenderContext {
          fbo = i != 0 ? i : fbo

          var data = mpv_opengl_fbo(fbo: Int32(fbo),
                                    w: Int32(dims[2]),
                                    h: Int32(dims[3]),
                                    internal_format: 0)
          withUnsafeMutablePointer(to: &data) { data in
            withUnsafeMutablePointer(to: &bufferDepth) { bufferDepth in
              var params: [mpv_render_param] = [
                mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: .init(data)),
                mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: .init(flip)),
                mpv_render_param(type: MPV_RENDER_PARAM_DEPTH, data:.init(bufferDepth)),
                mpv_render_param()
              ]
              mpv_render_context_render(context, &params)
              ignoreGLError()
            }
          }
        } else {
          glClearColor(0, 0, 0, 1)
          glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        }
      }
      glFlush()

      let handler = snapshotLock.withLock { () -> ((NSImage?) -> Void)? in
        let handler = pendingSnapshotHandler
        pendingSnapshotHandler = nil
        return handler
      }
      if let handler {
        let image = framebufferSnapshot(width: Int(dims[2]), height: Int(dims[3]))
        handler(image)
      }
    }
  }

  // MARK: - Snapshot

  private let snapshotLock = Lock()
  private var pendingSnapshotHandler: ((NSImage?) -> Void)?

  /// Capture the next rendered frame as an `NSImage`. Forces a redraw so this works while paused.
  func captureSnapshot() async -> NSImage? {
    await withCheckedContinuation { continuation in
      // Drop any previous in-flight request — only the latest caller wins.
      let previous = snapshotLock.withLock { () -> ((NSImage?) -> Void)? in
        let previous = pendingSnapshotHandler
        pendingSnapshotHandler = { image in
          continuation.resume(returning: image)
        }
        return previous
      }
      previous?(nil)
      update(force: true)
    }
  }

  override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj { cglPixelFormat }

  override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj { cglContext }

  /// Reload the content of this layer.
  /// - Important: Because this method is called by tasks on the `mpvGLQueue` an explicit
  ///     [CATransaction](https://developer.apple.com/documentation/quartzcore/catransaction) **must**
  ///     be used. Otherwise if `CA_ASSERT_MAIN_THREAD_TRANSACTIONS` is set to check for unintended UI operations on
  ///     something other than the main thread, YINA will crash with a SIGABRT reporting "an implicit transaction wasn't created on a
  ///     main thread". See issue [#5038](https://github.com/iina/iina/issues/5038).
  override func display() {

    // May need to block other threads to allow the main thread to lock displayLock.
    mainThreadPriorityLock.beforeLocking()
    displayLock.lock()
    defer { displayLock.unlock() }
    mainThreadPriorityLock.afterLocked()

    let isUpdate = needsFlip

    if Thread.isMainThread {
      super.display()
    } else {
      // When not on the main thread use an explicit transaction.
      CATransaction.begin()
      super.display()
      CATransaction.commit()
    }

    // The call to commit will not render the explicit transaction if it is nested in an implicit
    // transaction. This can happen when drawing is being forced after a change to the view such as
    // resizing. Must call flush to ensure any implicit transaction is flushed.
    CATransaction.flush()

    guard isUpdate && needsFlip else { return }

    // Must lock the OpenGL context before calling mpv render methods. The OpenGL context must
    // always be locked before locking the isUninited lock to avoid deadlocks.
    videoView.player.mpv.lockAndSetOpenGLContext()
    defer { videoView.player.mpv.unlockOpenGLContext() }
    videoView.$isUninited.withReadLock() { isUninited in
      guard !isUninited else { return }

      // Neither canDraw nor draw(inCGLContext:) were called by AppKit, needs a skip render.
      // This can happen when YINA is playing in another space, as might occur when just playing
      // audio. See issue #5025.
      if let renderContext = videoView.player.mpv.mpvRenderContext,
         videoView.player.mpv.shouldRenderUpdateFrame() {
        var skip: CInt = 1
        var blockForTargetTime: CInt = 0
        withUnsafeMutablePointer(to: &skip) { skip in
          withUnsafeMutablePointer(to: &blockForTargetTime) { blockForTargetTime in
            var params = [
              mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING, data: .init(skip)),
              mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: .init(blockForTargetTime)),
              mpv_render_param()
            ]
            mpv_render_context_render(renderContext, &params)
          }
        }
      }
    }
  }

  func update(force: Bool = false) {
    mpvGLQueue.async { [self] in
      if force { forceDraw = true }
      needsFlip = true
      display()
    }
  }

  private func framebufferSnapshot(width: Int, height: Int) -> NSImage? {
    let bytesPerRow = width * 4
    var pixels = Data(count: height * bytesPerRow)

    // Save and restore the read framebuffer binding so we don't disturb AppKit/mpv state.
    var prevReadFBO: GLint = 0
    glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &prevReadFBO)
    defer { glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(prevReadFBO)) }

    // The layer renders into an FBO (captured as `fbo`), not the default framebuffer,
    // so we must bind that FBO as the read target and use GL_COLOR_ATTACHMENT0 — not GL_BACK.
    glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(fbo))
    glReadBuffer(GLenum(GL_COLOR_ATTACHMENT0))
    glPixelStorei(GLenum(GL_PACK_ALIGNMENT), 1)

    pixels.withUnsafeMutableBytes { buf in
      guard let base = buf.baseAddress else { return }
      glReadPixels(0, 0, GLsizei(width), GLsizei(height),
                   GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), base)

      // OpenGL origin is bottom-left; CGImage expects top-left. Flip rows in place.
      var temp = [UInt8](repeating: 0, count: bytesPerRow)
      temp.withUnsafeMutableBufferPointer { tempBuf in
        let tmp = UnsafeMutableRawPointer(tempBuf.baseAddress!)
        for i in 0..<(height / 2) {
          let top = base.advanced(by: i * bytesPerRow)
          let bot = base.advanced(by: (height - 1 - i) * bytesPerRow)
          memcpy(tmp, top, bytesPerRow)
          memcpy(top, bot, bytesPerRow)
          memcpy(bot, tmp, bytesPerRow)
        }
      }
    }

    guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
    guard let cgImage = CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: bytesPerRow,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: false,
      intent: .defaultIntent
    ) else { return nil }

    return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
  }

  // MARK: - Core OpenGL Context and Pixel Format

  private static func createPixelFormat(_ player: PlayerCore) -> (CGLPixelFormatObj, GLint) {
    var pix: CGLPixelFormatObj?
    var depth: GLint = 8
    var err: CGLError = CGLError(rawValue: 0)
    let swRender: CocoaCbSwRenderer = player.mpv.getEnum(MPVOption.GPURendererOptions.cocoaCbSwRenderer)

    if swRender != .yes {
      (pix, depth, err) = ViewLayer.findPixelFormat(player)
    }

    if (err != kCGLNoError || pix == nil) && swRender != .no {
      (pix, depth, err) = ViewLayer.findPixelFormat(player, software: true)
    }

    guard let pixelFormat = pix, err == kCGLNoError else {
      Logger.fatal("Cannot create OpenGL pixel format!")
    }

    return (pixelFormat, depth)
  }

  private static func findPixelFormat(_ player: PlayerCore, software: Bool = false) -> (CGLPixelFormatObj?, GLint, CGLError) {
    let subsystem = Logger.makeSubsystem("layer\(player.playerNumber)", ["square.2.layers.3d.bottom.filled"])
    var pix: CGLPixelFormatObj?
    var err: CGLError = CGLError(rawValue: 0)
    var npix: GLint = 0

    for ver in glVersions {
      var glBase = software ? glFormatSoftwareBase : glFormatBase
      glBase.insert(CGLPixelFormatAttribute(ver.rawValue), at: 1)

      var glFormat = [glBase]
      if player.mpv.getFlag(MPVOption.GPURendererOptions.cocoaCb10bitContext) {
        glFormat += [glFormat10Bit]
      }
      glFormat += glFormatOptional

      if !Preference.bool(for: .forceDedicatedGPU) {
        glFormat += [glFormatAutoGPU]
      }

      for index in stride(from: glFormat.count-1, through: 0, by: -1) {
        let format = glFormat.flatMap { $0 } + [_CGLPixelFormatAttribute(rawValue: 0)]
        err = CGLChoosePixelFormat(format, &pix, &npix)

        if err == kCGLBadAttribute || err == kCGLBadPixelFormat || pix == nil {
          glFormat.remove(at: index)
        } else {
          let attArray = format.map({ (value: _CGLPixelFormatAttribute) -> String in
            return attributeLookUp[value.rawValue] ?? String(value.rawValue)
          })

          Logger.log("Created CGL pixel format with attributes: " +
                     "\(attArray.joined(separator: ", "))", subsystem: subsystem)
          return (pix, glFormat.contains(glFormat10Bit) ? 16 : 8, err)
        }
      }
    }

    let errS = String(cString: CGLErrorString(err))
    Logger.log("Couldn't create a " + "\(software ? "software" : "hardware accelerated") " +
               "CGL pixel format: \(errS) (\(err.rawValue))", subsystem: subsystem)
    let swRenderer: CocoaCbSwRenderer = player.mpv.getEnum(MPVOption.GPURendererOptions.cocoaCbSwRenderer)
    if software == false && swRenderer == .auto {
      Logger.log("Falling back to software renderer", subsystem: subsystem)
    }

    return (pix, 8, err)
  }

  private static func createContext(_ pixelFormat: CGLPixelFormatObj) -> CGLContextObj {
    var ctx: CGLContextObj?
    CGLCreateContext(pixelFormat, nil, &ctx)

    guard let ctx else {
      Logger.fatal("Cannot create OpenGL context!")
    }

    // Sync to vertical retrace.
    var i: GLint = 1
    CGLSetParameter(ctx, kCGLCPSwapInterval, &i)

    // Enable multi-threaded GL engine.
    CGLEnable(ctx, kCGLCEMPEngine)

    CGLSetCurrentContext(ctx)
    return ctx
  }

  // MARK: - ICC Profile

  /// Set an ICC profile for use with the mpv [icc-profile-auto](https://mpv.io/manual/stable/#options-icc-profile-auto)
  /// option.
  ///
  /// This method fulfills the mpv requirement that applications using libmpv with the render API provide the ICC profile via
  /// `MPV_RENDER_PARAM_ICC_PROFILE` in order for the `--icc-profile-auto` option to work. The ICC profile data will not
  /// be used by mpv unless the option is enabled.
  ///
  /// The YINA `Load ICC profile` setting is tied to the `--icc-profile-auto` option. This allows users to override YINA using
  /// the [--icc-profile](https://mpv.io/manual/stable/#options-icc-profile) option.
  func setRenderICCProfile(_ profile: NSColorSpace) {
    // The OpenGL context must always be locked before locking the isUninited lock to avoid
    // deadlocks.
    videoView.player.mpv.lockAndSetOpenGLContext()
    defer { videoView.player.mpv.unlockOpenGLContext() }
    videoView.$isUninited.withReadLock() { isUninited in
      guard !isUninited else { return }

      guard let renderContext = videoView.player.mpv.mpvRenderContext else { return }
      guard var iccData = profile.iccProfileData else {
        let name = profile.localizedName ?? "unnamed"
        Logger.log("Color space \(name) does not contain ICC profile data", level: .warning)
        return
      }
      iccData.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) in
        guard let baseAddress = ptr.baseAddress, ptr.count > 0 else { return }

        let u8Ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        var icc = mpv_byte_array(data: u8Ptr, size: ptr.count)
        withUnsafeMutableBytes(of: &icc) { (ptr: UnsafeMutableRawBufferPointer) in
          let params = mpv_render_param(type: MPV_RENDER_PARAM_ICC_PROFILE, data: ptr.baseAddress)
          mpv_render_context_set_parameter(renderContext, params)
        }
      }
    }
  }

  // MARK: - Utils

  /** Check OpenGL error (for debug only). */
  func gle() {
    let e = glGetError()
    print(arc4random())
    switch e {
    case GLenum(GL_NO_ERROR):
      break
    case GLenum(GL_OUT_OF_MEMORY):
      print("GL_OUT_OF_MEMORY")
      break
    case GLenum(GL_INVALID_ENUM):
      print("GL_INVALID_ENUM")
      break
    case GLenum(GL_INVALID_VALUE):
      print("GL_INVALID_VALUE")
      break
    case GLenum(GL_INVALID_OPERATION):
      print("GL_INVALID_OPERATION")
      break
    case GLenum(GL_INVALID_FRAMEBUFFER_OPERATION):
      print("GL_INVALID_FRAMEBUFFER_OPERATION")
      break
    case GLenum(GL_STACK_UNDERFLOW):
      print("GL_STACK_UNDERFLOW")
      break
    case GLenum(GL_STACK_OVERFLOW):
      print("GL_STACK_OVERFLOW")
      break
    default:
      break
    }
  }

  func ignoreGLError() {
    glGetError()
  }
}

// MARK: - Main Thread Priority

/// Lock used to give the main thread priority access to another lock.
///
/// Testing revealed that the main thread encounters lock starvation while trying to acquire `displayLock` when the `mpvGLQueue`
/// thread is constantly locking and unlocking the lock during playback. This sometimes results in a severe hang causing the spinning
/// beach ball of death to be displayed. This lock uses a
/// [NSCondition](https://developer.apple.com/documentation/foundation/nscondition) to block other threads
/// when the main thread needs to lock a lock, giving the main thread a chance to acquire the lock.
private class MainThreadPriorityLock {

  private let lock = NSCondition()

  /// `True` when the main thread is waiting to lock a lock; `false` otherwise.
  private var needsLock = false

  /// All threads call this before attempting to lock a lock the main thread has trouble acquiring.
  ///
  /// When called by the main thread this function will record that the main thread is waiting for a lock. When called by other threads
  /// this function will block the thread if the main thread is waiting, allowing it to proceed once the main thread has locked the lock.
  func beforeLocking() {
    lock.lock()
    defer { lock.unlock() }
    guard Thread.isMainThread else {
      while needsLock { lock.wait() }
      return
    }
    needsLock = true
  }

  /// All threads call this after locking a lock the main thread has trouble acquiring.
  ///
  /// When called by the main thread this function will record that the main thread has the lock and will allow any blocked threads to
  /// proceed. When called by other threads this function does nothing. This avoids the caller only calling this when running on the
  /// main thread.
  func afterLocked() {
    guard Thread.isMainThread else { return }
    lock.lock()
    defer { lock.unlock() }
    needsLock = false
    lock.broadcast()
  }
}
#endif
