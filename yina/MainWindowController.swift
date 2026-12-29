//
//  MainWindowController.swift
//  yina
//
//  Created by lhc on 8/7/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa
import YINAPiPBridge
import SwiftUI
import Mustache
import WebKit

fileprivate let InteractiveModeBottomViewHeight: CGFloat = 60

fileprivate let CropAnimationDuration = 0.2

fileprivate extension NSStackView.VisibilityPriority {
  static let detachEarly = NSStackView.VisibilityPriority(rawValue: 850)
  static let detachEarlier = NSStackView.VisibilityPriority(rawValue: 800)
  static let detachEarliest = NSStackView.VisibilityPriority(rawValue: 750)
}

// The minimum distance that the user must drag before their click or tap gesture is interpreted as a drag gesture:
fileprivate let minimumInitialDragDistance: CGFloat = 3.0

fileprivate let layoutSides: [NSLayoutConstraint.Attribute] = [.top, .bottom, .leading, .trailing]

/// Keep the original full screen Space intact while PiP owns the video view.
/// Windowed PiP follows the user's hide/minimize preference.
struct PiPEntryPlan {
  let windowAction: Preference.WindowBehaviorWhenPip
  let pausePlayback: Bool

  static func make(isFullscreen: Bool, isMiniaturized: Bool,
                   preferredAction: Preference.WindowBehaviorWhenPip,
                   pausePreference: Bool) -> PiPEntryPlan {
    PiPEntryPlan(windowAction: isFullscreen || isMiniaturized ? .doNothing : preferredAction,
                 pausePlayback: pausePreference)
  }
}

class MainWindowController: PlayerWindowController {
  private enum DockedOSCLayout {
    static let playSliderInset: CGFloat = 6
  }

  /// Build the native window and install its SwiftUI player root.
  override func loadWindow() {
    NotchFullscreen.installForPlayer()
    let window = MainWindow(
      contentRect: NSRect(x: 196, y: 240, width: 640, height: 400),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false,
      usesUnifiedToolbar: false
    )
    window.title = "Window"
    window.allowsToolTipsWhenApplicationIsInactive = false
    window.autorecalculatesKeyViewLoop = false
    window.isRestorable = false
    window.isReleasedWhenClosed = false
    window.tabbingMode = .disallowed
    window.setFrameAutosaveName("")
    self.window = window
    let playerRoot = NSHostingView(rootView: PlayerRootView(videoBackdrop: videoBackdropView,
                                                            pipPlaceholder: pipPlaceholderState,
                                                            overlay: playerOverlayView))
    playerRoot.sizingOptions = []
    playerRoot.safeAreaRegions = []
    window.contentView = playerRoot
    window.delegate = self
  }

  /** For Force Touch. */
  let minimumPressDuration: TimeInterval = 0.5

  // MARK: - Objects, Views

  override var videoView: VideoView {
    return _videoView
  }

  lazy private var _videoView: VideoView = VideoView(frame: window!.contentView!.bounds, player: player)

  /// Owns the sidebar panels, view controllers, and show/hide/resize logic.
  lazy var sidebars = SidebarController(mainWindow: self)

  private lazy var magnificationGestureRecognizer: NSMagnificationGestureRecognizer = {
    return NSMagnificationGestureRecognizer(target: self, action: #selector(MainWindowController.handleMagnifyGesture(recognizer:)))
  }()

  /** For auto hiding UI after a timeout. */
  var hideControlTimer: Timer?
  private var scrollCursorTimer: Timer?

  /** For blacking out other screens. */
  var screens: [NSScreen] = []
  var blackWindows: [NSWindow] = []
  var cachedScreens: [NSScreen] = []

  // The mpv video-params/rotate observer updates this cache.
  var rotation: Int = 0


  var videoViewContainer: NSView!
  /// Cached from the same rotation-aware size used for the window and PiP.
  /// Floating controls can lay out without querying mpv during live resize.
  private(set) var displayedVideoSize: NSSize?
  private let videoBackdropView = VideoBackdropView()
  private let playerOverlayView = MainWindowContentView(frame: .zero)
  private(set) var welcomePlayback: WelcomeCardPlayback?
  var titleBarView: Titlebar!
  var titleBarHeightConstraint: NSLayoutConstraint!
  var oscBottomView: OSCBottomView!
  var oscFloatingView: OSCFloatingView!

  var currentControlBar: NSView?

  var oscPlayControlView: NSStackView!
  var oscPlayControlMiddleView: NSStackView!
  private var oscTransportView: NSStackView!
  private var floatingOSCTransport: NSHostingView<FloatingOSCTransport>?
  private var dockedOSCTransport: NSHostingView<DockedOSCTransport>?
  private let dockedOSCState = OSCDockedState(volumeRange: PlayerCore.minimumVolume...PlayerCore.maximumVolume)
  var leftArrowButton: NSButton!
  var rightArrowButton: NSButton!
  var oscSpeedLabelLeftContainer: NSView!
  var oscSpeedLabelRightContainer: NSView!
  var oscSpeedLabelLeft: NSTextField!
  var oscSpeedLabelRight: NSTextField!

  var oscVolumeView: NSView!
  var oscToolbarView: NSStackView!
  var oscSliderView: NSView!
  private var oscPlaySliderTopConstraint: NSLayoutConstraint!
  private var oscPlaySliderBottomConstraint: NSLayoutConstraint!
  private var oscEDREnabled = false
  private var oscEDRHeadroom: CGFloat = 1

  var additionalInfoView: AdditionalInfoView!
  var timePreviewView: TimePreviewView!
  var titlebarOnTopButton: NSButton!
  var thumbnailPeekView: ThumbnailPeekView!

  // MARK: - Status

  override var isOntop: Bool {
    didSet {
      titleBarView.updateOnTopIcon()
    }
  }

  /** For mpv's `geometry` option. We cache the parsed structure
   so never need to parse it every time. */
  var cachedGeometry: GeometryDef?

  var mousePosRelatedToWindow: CGPoint?
  var isDragging: Bool = false

  lazy var liveText = LiveTextController(mainWindow: self)
  lazy var interactiveMode = InteractiveModeController(mainWindow: self)
  private var pipTransition = PiPTransitionState()
  private var pipOpenedBySpaceChange = false
  private var wasFullscreenOnActiveSpace = false
  var pipStatus: PIPStatus {
    switch pipTransition.phase {
    case .windowed, .waitingForVideo: return .notInPIP
    case .entering, .active: return .inPIP
    case .exiting: return .intermediate
    }
  }
  var hasPendingPiPEntry: Bool { pipTransition.hasPendingEntry }
  private struct PiPSubtitleSuppression: Equatable {
    var primary = false
    var secondary = false
    var any: Bool { primary || secondary }
  }
  private var pipSubtitlePanel: PiPSubtitlePanel?
  private weak var pipSubtitleHostWindow: NSWindow?
  private var pipSubtitleObservers: [NSObjectProtocol] = []
  private var pipSubtitlePreferences: Preference.Observer?
  private var pipSubtitleDesired = PiPSubtitleSuppression()
  private var pipSubtitleApplied = PiPSubtitleSuppression()
  private var pipSubtitleAppliedKnown = true
  private var pipSubtitleRequestInFlight = false
  private var pipSubtitleGeneration: UInt64 = 0
  private var pipSubtitleSessionActive = false
  private var pipSubtitleRestoreAttempts = 0
  private var pipSubtitleRestoreRetry: DispatchWorkItem?
  private var pipSubtitleRestoreRetryID: UInt64 = 0
  private var pipSubtitleRestoreRetryReady = false
  var isVideoLoaded: Bool = false

  var shouldApplyInitialWindowSize = true
  var isWindowHidden: Bool = false
  var isWindowMiniaturizedDueToPip = false
  private var isMiniaturizingOrMiniaturized = false

  var isMouseInWindow: Bool = false
  var isMouseInSlider: Bool = false
  /** flag to ignore abrupt momentum scrolls */
  private var isMomentumScrollingAllowed = false

  var isFastforwarding: Bool = false

  var isPausedDueToInactive: Bool = false
  var isPausedDueToMiniaturization: Bool = false
  var isPausedPriorToInteractiveMode: Bool = false

  var lastMagnification: CGFloat = 0.0
  var frameWhenStartedPinching = NSRect()

  /** Views that will show/hide when cursor moving in/out the window. */
  let fadeableViews = FadeableViewController()
  private let fullscreenTitlebar = FullscreenTitlebar()

  // Left and right arrow buttons

  /** The maximum pressure recorded when clicking on the arrow buttons. */
  var maxPressure: Int32 = 0

  /** The value of speedValueIndex before Force Touch. */
  var oldIndex: Int = AppData.availableSpeedValues.count / 2

  /** When the arrow buttons were last clicked. */
  var lastClick = Date()

  /** The index of current speed in speed value array. */
  var speedValueIndex: Int = AppData.availableSpeedValues.count / 2 {
    didSet {
      if speedValueIndex < 0 || speedValueIndex >= AppData.availableSpeedValues.count {
        speedValueIndex = AppData.availableSpeedValues.count / 2
      }
    }
  }

  /** For force touch action */
  var isCurrentPressInSecondStage = false


  /** Activated during interactive mode to prevent video view from being compressed */
  var aspectRatioConstraintForInteractiveMode: NSLayoutConstraint?

  // MARK: - Enums

  // Window state

  enum FullScreenState: Equatable {
    case windowed
    case animating(toFullscreen: Bool, priorWindowedFrame: NSRect)
    case fullscreen(priorWindowedFrame: NSRect)

    var isFullscreen: Bool {
      switch self {
      case .fullscreen: return true
      case let .animating(toFullscreen: toFullScreen, priorWindowedFrame: _): return toFullScreen
      default: return false
      }
    }

    var priorWindowedFrame: NSRect? {
      get {
        switch self {
        case .windowed: return nil
        case .animating(_, let p): return p
        case .fullscreen(let p): return p
        }
      }
      set {
        guard let newRect = newValue else { return }
        switch self {
        case .windowed: return
        case let .animating(toFullscreen, _):
          self = .animating(toFullscreen: toFullscreen, priorWindowedFrame: newRect)
        case .fullscreen:
          self = .fullscreen(priorWindowedFrame: newRect)
        }
      }
    }

    mutating func startAnimatingToFullScreen(priorWindowedFrame: NSRect) {
      self = .animating(toFullscreen: true, priorWindowedFrame: priorWindowedFrame)
    }

    mutating func startAnimatingToWindow() {
      guard case .fullscreen(let priorWindowedFrame) = self else { return }
      self = .animating(toFullscreen: false, priorWindowedFrame: priorWindowedFrame)
    }

    mutating func finishAnimating() {
      switch self {
      case .windowed, .fullscreen: assertionFailure("something went wrong with the state of the world. One must be .animating to finishAnimating. Not \(self)")
      case .animating(let toFullScreen, let frame):
        if toFullScreen {
          self = .fullscreen(priorWindowedFrame: frame)
        } else {
          self = .windowed
        }
      }
    }
  }

  var fsState: FullScreenState = .windowed {
    didSet {
      if oldValue.isFullscreen != fsState.isFullscreen {
        fullscreenTitlebar.follow(fsState.isFullscreen ? window : nil)
      }
      // Must not access mpv while it is asynchronously processing stop and quit commands.
      guard player.info.state.active else { return }
      switch fsState {
      case .fullscreen: player.mpv.setAsync(MPVOption.Window.fullscreen, .flag(true))
      case .animating:  break
      case .windowed:   player.mpv.setAsync(MPVOption.Window.fullscreen, .flag(false))
      }
    }
  }

  // Animation state

  /// Animation state of he hide/show part
  typealias UIAnimationState = FadeableViewController.Phase
  var animationState: UIAnimationState { fadeableViews.phase }


  enum PIPStatus {
    case notInPIP
    case inPIP
    case intermediate
  }

  // MARK: - Observed user defaults

  // Cached user default values
  private lazy var oscPosition: Preference.OSCPosition = Preference.enum(for: .oscPosition)
  private lazy var arrowBtnFunction: Preference.ArrowButtonAction = Preference.enum(for: .arrowButtonAction)
  private lazy var pinchAction: Preference.PinchAction = Preference.enum(for: .pinchAction)
  lazy var displayTimeAndBatteryInFullScreen: Bool = Preference.bool(for: .displayTimeAndBatteryInFullScreen)

  private let localObservedPrefKeys: [Preference.Key] = [
    .oscPosition,
    .showChapterPos,
    .arrowButtonAction,
    .pinchAction,
    .useFullDisplayHeight,
    .blackOutMonitor,
    .displayTimeAndBatteryInFullScreen,
    .controlBarToolbarButtons,
    .showOSCVolumeControls,
    .alwaysShowOnTopIcon,
    .unlockWindowAspectRatio,
    .edgeToEdgeVideo,
    .compactUI,
    .dockedControlBarAndTitlebar,
    .useLiquidGlassOSC,
    .useLiquidGlassOSD,
    .useLiquidGlassSidebar,
    .enableLiveText
  ]

  override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
    guard !isRetired, let keyPath, let change else { return }
    super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)

    switch keyPath {
    case PK.oscPosition.rawValue:
      if let newValue = change[.newKey] as? Int {
        setupOnScreenController(withPosition: Preference.OSCPosition(rawValue: newValue) ?? .floating)
        liveText.updateOverlayInsets()
      }
    case PK.showChapterPos.rawValue:
      if let newValue = change[.newKey] as? Bool {
        playSlider.drawChapters = newValue
        updatePlayTime(withDuration: true, andProgressBar: false)
      }
    case PK.verticalScrollAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        verticalScrollAction = Preference.ScrollAction(rawValue: newValue)!
      }
    case PK.horizontalScrollAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        horizontalScrollAction = Preference.ScrollAction(rawValue: newValue)!
      }
    case PK.arrowButtonAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        arrowBtnFunction = Preference.ArrowButtonAction(rawValue: newValue)!
        updateArrowButtons()
      }
    case PK.pinchAction.rawValue:
      if let newValue = change[.newKey] as? Int {
        pinchAction = Preference.PinchAction(rawValue: newValue)!
      }
    case PK.useFullDisplayHeight.rawValue:
      refreshNotchFullscreen()
    case PK.blackOutMonitor.rawValue:
      if let newValue = change[.newKey] as? Bool {
        if fsState.isFullscreen {
          newValue ? blackOutOtherMonitors() : removeBlackWindow()
        }
      }
    case PK.displayTimeAndBatteryInFullScreen.rawValue:
      if let newValue = change[.newKey] as? Bool {
        displayTimeAndBatteryInFullScreen = newValue
        if !newValue {
          additionalInfoView.isHidden = true
        }
        fadeableViews.update()
      }
    case PK.controlBarToolbarButtons.rawValue:
      if let newValue = change[.newKey] as? [Int] {
        setupOSCToolbarButtons(newValue.compactMap(Preference.ToolBarButton.init(rawValue:)))
      }
    case PK.showOSCVolumeControls.rawValue:
      if let newValue = change[.newKey] as? Bool {
        oscVolumeView.isHidden = !newValue
        dockedOSCState.showsVolume = newValue
      }
    case PK.alwaysShowOnTopIcon.rawValue:
      titleBarView.updateOnTopIcon()
    case PK.dockedControlBarAndTitlebar.rawValue:
      setupVideoContainerConstraints()
      fadeableViews.update()
    case PK.edgeToEdgeVideo.rawValue:
      setupVideoContainerConstraints()
      fallthrough
    case PK.unlockWindowAspectRatio.rawValue:
      fadeableViews.update()
      handleVideoSizeChange(keepWindowSize: true)
    case PK.compactUI.rawValue:
      setWindowToolbar()
      fadeableViews.update()
    case PK.useLiquidGlassOSD.rawValue:
      [timePreviewView, additionalInfoView].forEach {
        $0?.setStyle(Preference.liquidGlass(.osd) ? .liquidGlass : .visualEffect)
      }
    case PK.enableLiveText.rawValue:
      if let newValue = change[.newKey] as? Bool {
        let buttons = oscToolbarView.subviews as! [NSButton]
        if let btn = buttons.first(where: { $0.tag == Preference.ToolBarButton.liveText.rawValue }) {
          btn.image = newValue ? Preference.ToolBarButton.liveText.alternateImage() : Preference.ToolBarButton.liveText.image()
        }
        syncDockedToolbar()
        if newValue {
          liveText.requestAnalysis()
        } else {
          liveText.clearAnalysis()
        }
      }
    default:
      return
    }
  }

  // MARK: - Outlets

  var standardWindowButtons: [NSButton] {
    get {
      return ([.closeButton, .miniaturizeButton, .zoomButton, .documentIconButton] as [NSWindow.ButtonType]).compactMap {
        window?.standardWindowButton($0)
      }
    }
  }

  /// The PiP transition owns when the source-window placeholder is visible.
  let pipPlaceholderState = PiPPlaceholderState()

  private func setPiPPlaceholderVisible(_ visible: Bool) {
    guard pipPlaceholderState.isVisible != visible else { return }
    pipPlaceholderState.isVisible = visible
    window?.contentView?.layoutSubtreeIfNeeded()
  }

  lazy var pluginOverlayViewContainer: NSView! = {
    guard window != nil else { return nil }
    let cv = playerOverlayView
    let view = NSView(frame: .zero)
    view.translatesAutoresizingMaskIntoConstraints = false
    cv.addSubview(view, positioned: .below, relativeTo: additionalInfoView)
    Utility.quickConstraints(["H:|[v]|", "V:|[v]|"], ["v": view])
    return view
  }()

  private var oscSliderLabelConstraints: [NSLayoutConstraint] = []
  private var dockedTimeWidths: [NSLayoutConstraint] = []
  private var timeLabelHugging: [NSLayoutConstraint.Priority] = []

  private var videoViewConstraints: [NSLayoutConstraint.Attribute: NSLayoutConstraint] = [:]
  private var videoContainerConstraints: [NSLayoutConstraint.Attribute: NSLayoutConstraint] = [:]

  override var mouseActionDisabledViews: [NSView?] {
    sidebars.mouseActionDisabledViews + [currentControlBar, titleBarView]
  }

  // MARK: - PIP

#if DEBUG
  var pipTransitionTrace: PiPTransitionTrace?
#endif

  private var pipController: VideoPIPViewController?

  var pip: PIPViewController {
    if let pipController { return pipController }
    return makePiPController(session: pipTransition.generation)
  }

  private func makePiPController(session: UInt64) -> VideoPIPViewController {
    pipController?.delegate = nil
    let controller = VideoPIPViewController()
    controller.delegate = self
    controller.sessionID = session
    controller.aspectRatio = displayedVideoSize ?? videoView.bounds.size
    pipController = controller
    return controller
  }

  private func isCurrentPiPController(_ controller: PIPViewController) -> Bool {
    guard !isRetired, controller === pipController,
          let controller = controller as? VideoPIPViewController else { return false }
    return pipTransition.accepts(controller.sessionID)
  }

  func cancelPendingPiPEntry() { pipTransition.cancelPendingEntry() }

  func requestPiPForMediaOpen() {
    pipTransition.requestEntryForMedia()
    presentPendingPiPIfReady()
  }

  /// Called by playback readiness before showing a pending source window.
  @discardableResult
  func presentPendingPiPIfReady() -> Bool {
    if pipTransition.hasPendingEntry {
      if pipStatus == .inPIP && !player.isPreparingMedia && player.info.state.loaded {
        pipTransition.cancelPendingEntry() // The existing host already owns this media.
      } else { enterPIP() }
    }
    return pipTransition.ownsPresentation
  }

  var pipVideo: NSViewController!

  // MARK: - Initialization

  override func windowDidLoad() {
    super.windowDidLoad()
    NotificationCenter.default.addObserver(self, selector: #selector(showExtensionsDidChange),
                                           name: Preference.showExtensionsDidChange, object: nil)
    MemoryUsage.shared.logUsage("after window loaded")

    guard let window else { return }
    let cv = playerOverlayView

    window.styleMask.insert(.fullSizeContentView)

    // need to deal with control bar, so we handle it manually
    // w.isMovableByWindowBackground  = true

    // set background color to black
    window.backgroundColor = .black

    // size
    window.minSize = AppData.mainWindowMinSize
    window.aspectRatio = AppData.sizeWhenNoVideo
    setWindowToolbar()
    cv.autoresizesSubviews = false
    window.contentView?.addGestureRecognizer(magnificationGestureRecognizer)

    // Work around a bug in macOS Ventura where HDR content becomes dimmed when playing in full
    // screen mode once overlaying views are fully hidden (issue #3844). After applying this
    // workaround another bug in Ventura where an external monitor goes black could not be
    // reproduced (issue #4015). The workaround adds a tiny subview with such a low alpha level it
    // is invisible to the human eye. This workaround may not be effective in all cases.
    if Preference.bool(for: .enableHdrWorkaround) {
      let view = NSView(frame: NSRect(origin: .zero, size: NSSize(width: 0.1, height: 0.1)))
      view.wantsLayer = true
      view.layer?.backgroundColor = NSColor.black.cgColor
      view.layer?.opacity = 0.01
      cv.addSubview(view)
    }

    videoViewContainer = NSView()
    videoViewContainer.translatesAutoresizingMaskIntoConstraints = false
    videoViewContainer.wantsLayer = true
    videoViewContainer.layer?.backgroundColor = NSColor.black.cgColor

    // create translucent views
    oscBottomView = OSCBottomView(mainWindow: self)
    cv.addSubview(oscBottomView)
    oscFloatingView = OSCFloatingView(mainWindow: self)
    cv.addSubview(oscFloatingView)
    additionalInfoView = AdditionalInfoView(mainWindow: self)
    cv.addSubview(additionalInfoView)
    titleBarView = Titlebar(mainWindow: self)
    cv.addSubview(titleBarView)
    // Video does not change with the system theme. Keep semantic OSC colors
    // light, including native glass controls and HDR-promoted labels/icons.
    // Scope the override to the OSC; native titlebar chrome follows the theme.
    let oscHosts: [NSView?] = [oscFloatingView, oscBottomView, titleBarView.oscView]
    oscHosts.forEach {
      $0?.appearance = NSAppearance(named: .darkAqua)
    }
    sidebars.installSubviews(in: cv)

    // thumbnail peek view
    thumbnailPeekView = ThumbnailPeekView()
    cv.addSubview(thumbnailPeekView)
    self.timePreviewView = TimePreviewView(mainWindow: self)
    cv.addSubview(timePreviewView)
    thumbnailPeekView.isHidden = true
    timePreviewView.isHidden = true
    timePreviewView.textField.font = .monospacedDigitFont(for: .small)

    // osc

    oscBottomView.padding(.horizontal)

    self.oscVolumeView = NSView()
    oscVolumeView.translatesAutoresizingMaskIntoConstraints = false

    volumeSlider.size(width: 70)

    oscVolumeView.addSubview(muteButton)
    oscVolumeView.addSubview(volumeSlider)
    muteButton.size(width: 24, height: 24)
      .padding(.vertical, .leading(4)).spacing(.trailing(4), to: volumeSlider)
    volumeSlider.size(width: 70).center(.y)
      .padding(.trailing(6))

    self.oscPlayControlView = NSStackView()
    oscPlayControlView.translatesAutoresizingMaskIntoConstraints = false
    oscPlayControlView.orientation = .horizontal
    oscPlayControlView.alignment = .centerY
    oscPlayControlView.spacing = 0
    oscPlayControlView.detachesHiddenViews = false

    self.leftArrowButton = OSCButton(image: .speedl, target: self, action: #selector(leftButtonAction))
    leftArrowButton.maxAcceleratorLevel = 5

    self.rightArrowButton = OSCButton(image: .speed, target: self, action: #selector(rightButtonAction))
    rightArrowButton.maxAcceleratorLevel = 5

    [leftArrowButton, rightArrowButton].forEach { button in
      button!.translatesAutoresizingMaskIntoConstraints = false
      button!.bezelStyle = .smallSquare
      button!.isBordered = false
      button!.size(width: PlaybackControlStyle.oscButtonSide, height: PlaybackControlStyle.oscButtonSide)
    }

    self.oscSpeedLabelLeftContainer = NSView()
    self.oscSpeedLabelRightContainer = NSView()
    [oscSpeedLabelLeftContainer, oscSpeedLabelRightContainer].forEach { view in
      view!.translatesAutoresizingMaskIntoConstraints = false
      view!.size(width: 30)  // label: 26 + padding: 8
    }

    self.oscSpeedLabelLeft = NSTextField(labelWithString: "")
    self.oscSpeedLabelRight = NSTextField(labelWithString: "")
    [oscSpeedLabelLeft, oscSpeedLabelRight].forEach { label in
      label!.translatesAutoresizingMaskIntoConstraints = false
      label!.font = .systemFont(ofSize: 10)
      label!.textColor = .secondaryLabelColor
    }
    oscSpeedLabelLeftContainer.addSubview(oscSpeedLabelLeft)
    oscSpeedLabelLeft.padding(.vertical, .trailing(8))
    oscSpeedLabelRightContainer.addSubview(oscSpeedLabelRight)
    oscSpeedLabelRight.padding(.vertical, .leading(8))

    self.oscPlayControlMiddleView = NSStackView(views: [leftArrowButton, playButton, rightArrowButton])
    oscPlayControlMiddleView.translatesAutoresizingMaskIntoConstraints = false
    oscPlayControlMiddleView.orientation = .horizontal
    oscPlayControlMiddleView.alignment = .centerY
    oscPlayControlMiddleView.spacing = 24
    oscPlayControlMiddleView.detachesHiddenViews = false

    self.oscToolbarView = NSStackView()
    oscToolbarView.translatesAutoresizingMaskIntoConstraints = false
    oscToolbarView.orientation = .horizontal
    oscToolbarView.alignment = .centerY
    oscToolbarView.spacing = 0
    oscToolbarView.size(height: 24)

    playSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
    playSlider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    playSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
    self.oscSliderView = TimeLabelOverflowedView()
    [leftLabel, rightLabel].forEach { label in
      label!.textColor = .secondaryLabelColor
      label!.alignment = .center
      label!.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      label!.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    oscSliderView.translatesAutoresizingMaskIntoConstraints = false
    oscSliderView.addSubview(leftLabel)
    oscSliderView.addSubview(rightLabel)
    oscSliderView.addSubview(playSlider)
    dockedTimeWidths = [leftLabel.widthAnchor.constraint(equalTo: rightLabel.widthAnchor),
                        leftLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 46),
                        rightLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 46)]
    NSLayoutConstraint.activate(dockedTimeWidths)
    timeLabelHugging = [leftLabel, rightLabel].map { $0!.contentHuggingPriority(for: .horizontal) }
    leftLabel.center(.y, with: playSlider)
    rightLabel.center(.y, with: playSlider)
    oscSliderLabelConstraints = [
      leftLabel.leadingAnchor.constraint(equalTo: oscSliderView.leadingAnchor, constant: 2),
      playSlider.leadingAnchor.constraint(equalTo: leftLabel.trailingAnchor, constant: 2),
      rightLabel.trailingAnchor.constraint(equalTo: oscSliderView.trailingAnchor, constant: -2),
      rightLabel.leadingAnchor.constraint(equalTo: playSlider.trailingAnchor, constant: 2)
    ]
    NSLayoutConstraint.activate(oscSliderLabelConstraints)
    oscPlaySliderTopConstraint = playSlider.topAnchor.constraint(equalTo: oscSliderView.topAnchor,
                                                                 constant: DockedOSCLayout.playSliderInset)
    oscPlaySliderBottomConstraint = oscSliderView.bottomAnchor.constraint(equalTo: playSlider.bottomAnchor,
                                                                          constant: DockedOSCLayout.playSliderInset)
    NSLayoutConstraint.activate([oscPlaySliderTopConstraint, oscPlaySliderBottomConstraint])

    self.oscTransportView = NSStackView()
    oscTransportView.translatesAutoresizingMaskIntoConstraints = false
    oscTransportView.orientation = .horizontal
    oscTransportView.alignment = .centerY
    oscTransportView.spacing = 0
    oscTransportView.detachesHiddenViews = false

    // additional info view

    additionalInfoView.padding(.leading(greaterThan: 8), .bottom(greaterThan: 8))
      .spacing(.top(8), to: titleBarView)
      .spacing(.trailing(8), to: sidebars.trailingSidebar.view)
    additionalInfoView.isHidden = true

    [timePreviewView, additionalInfoView].forEach {
      $0?.setStyle(Preference.liquidGlass(.osd) ? .liquidGlass : .visualEffect)
    }

    // titlebar

    titleBarView.padding(.horizontal)

    // video view

    videoBackdropView.documentView = videoViewContainer
    setupVideoContainerConstraints()

    addVideoViewToWindow()
    // Materialize the SwiftUI surfaces before mpv initializes its video layer.
    window.contentView?.layoutSubtreeIfNeeded()
    player.initVideo()
#if DEBUG
    player.recordMediaOpeningStage("renderer initialization requested")
#endif
    videoView.postsFrameChangedNotifications = true

    // osc views

    oscFloatingView.setupConstraints()
    oscPlayControlView.addView(oscSpeedLabelLeftContainer, in: .center)
    oscPlayControlView.addView(oscPlayControlMiddleView, in: .center)
    oscPlayControlView.addView(oscSpeedLabelRightContainer, in: .center)
    // Video controllers and timeline indicators should not flip in a right-to-left language.
    oscPlayControlView.userInterfaceLayoutDirection = .leftToRight
    setupOnScreenController(withPosition: oscPosition, forced: true)
    oscVolumeView.isHidden = !Preference.bool(for: .showOSCVolumeControls)
    dockedOSCState.showsVolume = Preference.bool(for: .showOSCVolumeControls)
    let buttons = (Preference.array(for: .controlBarToolbarButtons) as? [Int] ?? []).compactMap(Preference.ToolBarButton.init(rawValue:))
    updateArrowButtons()
    setupOSCToolbarButtons(buttons)

    // fade-able views

    fadeableViews.add(resolving: { [weak self] in self?.window?.playbackTitlebarContainer }) { [weak self] in
      guard let self, self.welcomePlayback == nil else { return .alwaysHidden }
      return fsState == .windowed && !Preference.isDocked && sidebars.leadingSidebar.status == .hidden
        ? .auto : .alwaysShown
    }

    fadeableViews.add(titleBarView) { [weak self] () -> FadeableViewController.State in
      guard let self else { return .alwaysHidden }
      if fsState == .windowed {
        return Preference.isDocked ? .alwaysShown : .auto
      } else { // full screen
        return oscPosition == .top ? .auto : .alwaysHidden
      }
    }

    fadeableViews.add(additionalInfoView) { [weak self] () -> FadeableViewController.State in
      guard let self else { return .alwaysHidden }
      if fsState == .windowed {
        return .alwaysHidden
      } else {
        return Preference.bool(for: .displayTimeAndBatteryInFullScreen) ? .auto : .alwaysHidden
      }
    }

    fadeableViews.add(oscBottomView) { [weak self] () -> FadeableViewController.State in
      guard let self else { return .alwaysHidden }
      if oscPosition == .bottom {
        return Preference.isDocked ? .alwaysShown : .auto
      } else {
        return .alwaysHidden
      }
    }

    fadeableViews.add(oscFloatingView) { [weak self] () -> FadeableViewController.State in
      guard let self else { return .alwaysHidden }
      return oscPosition == .floating ? .auto : .alwaysHidden
    }

    fadeableViews.update()

    // other initialization
    cachedScreens = NSScreen.screens

    // hide other views
    oscSpeedLabelLeft.isHidden = true
    oscSpeedLabelRight.isHidden = true
    setPiPPlaceholderVisible(false)

    if player.disableUI { hideUI() }

    if let wf = windowFrameFromGeometry() {
      window.setFrame(wf, display: false)
    }

    // add user default observers
    observedPrefKeys.append(contentsOf: localObservedPrefKeys)
    localObservedPrefKeys.forEach { key in
      AppEnvironment.defaults.addObserver(self, forKeyPath: key.rawValue, options: .new, context: nil)
    }

    // add notification observers

    addObserver(to: NSWorkspace.shared.notificationCenter, forName: NSWorkspace.activeSpaceDidChangeNotification) { [weak self] _ in
      self?.activeSpaceDidChange()
    }

    addObserver(to: .default, forName: NSView.frameDidChangeNotification, object: videoView) { [weak self] _ in
      guard let self else { return }
      if case .animating = self.fsState {
        self.forceDraw("window resized during animated enter or exit full screen")
      } else if !self.videoView.videoLayer.inLiveResize {
        self.forceDraw("window resized")
      } else if Preference.unlockWindowAspectRatio && self.videoView.isIdle {
        self.forceDraw("window resized with aspect ratio unlocked and paused")
      }
    }

    addObserver(to: .default, forName: .NSProcessInfoPowerStateDidChange) { [weak self] _ in
      self?.player.refreshEdrMode()
      self?.updateOSCExtendedDynamicRange()
    }

    addObserver(to: .default, forName: NSApplication.didChangeScreenParametersNotification) { [weak self] _ in
      guard let self else { return }
      self.updateOSCExtendedDynamicRange()
      // This observer handles a situation that the user connected a new screen or removed a screen
      let screens = NSScreen.screens
      // HDR can be disabled on an existing display without changing its ID or frame.
      // VideoView caches capability so brightness ramp notifications remain inexpensive.
      self.videoView.updateDisplayLink()

      // Activating extended dynamic range will cause notifications to be posted at a high rate
      // because the screen's maximumExtendedDynamicRangeColorComponentValue property keeps changing
      // as the display's brightness ramps up. This can continue to change if the display is
      // configured to automatically adjust brightness if ambient lighting is changing. Instruments
      // identified processing these notifications as a performance problem when they occur at a
      // high rate. Compare the current list of screens to the cached list and only process this
      // notification if changes require processing this notification.
      let screensChanged: Bool = {
        guard screens.count == self.cachedScreens.count else { return true }
        return zip(screens, self.cachedScreens).contains {
          $0.frame != $1.frame || $0.displayId != $1.displayId
        }
      }()
      guard screensChanged else { return }
      // Update the cached screens
      self.cachedScreens = screens

      log("Screen parameters have changed")
      DisplayController.shared.addNewDisplays()
      NSScreen.logAll(subsystem: subsystem)
      NSScreen.log("Window is on screen", window.screen, details: false, subsystem: subsystem)

      if self.fsState.isFullscreen && Preference.bool(for: .blackOutMonitor) {
        self.removeBlackWindow()
        self.blackOutOtherMonitors()
      }
      self.videoView.updateDisplayLink()
    }

    // Observe the loop knobs on the progress bar and update mpv when the knobs move.
    addObserver(to: .default, forName: .yinaPlaySliderLoopKnobChanged, object: playSlider.abLoopA) { [weak self] _ in
      guard let self else { return }
      let seconds = self.percentToSeconds(self.playSlider.abLoopA.doubleValue)
      self.player.abLoopA = seconds
    }
    addObserver(to: .default, forName: .yinaPlaySliderLoopKnobChanged, object: playSlider.abLoopB) { [weak self] _ in
      guard let self else { return }
      let seconds = self.percentToSeconds(self.playSlider.abLoopB.doubleValue)
      self.player.abLoopB = seconds
    }

    // Observers for toolbar buttons
    let notifications: [Notification.Name] = [.yinaPIPStatusChanged, .yinaFullscreenChanged, .yinaSidebarStatusChanged]
    notifications.forEach {
      addObserver(to: .default, forName: $0, object: nil) { [weak self] n in
        self?.updateOSCToolbarButtons(n)
      }
    }

    player.events.emit(.windowLoaded)

    // Must workaround an AppKit defect in some versions of macOS. This defect is known to exist in
    // Catalina and Big Sur. The problem was not reproducible in early versions of Monterey. It
    // reappeared in Ventura. The status of other versions of macOS is unknown, however the
    // workaround should be safe to apply in any version of macOS. The problem was reported in
    // issues #4229, #3159, #3097 and #3253. The titles of open windows shown in the "Window" menu
    // are automatically managed by the AppKit framework. To improve performance PlayerCore caches
    // and reuses player instances along with their windows. This technique is valid and recommended
    // by Apple. But in some versions of macOS, if a window is reused the framework will display the
    // title first used for the window in the "Window" menu even after YINA has updated the title of
    // the window. This problem can also be seen when right-clicking or control-clicking the YINA
    // icon in the dock. As a workaround reset the window's title to "Window" before it is reused.
    // This is the default title AppKit assigns to a window when it is first created. Surprising and
    // rather disturbing this works as a workaround, but it does.
    window.title = "Window"

    // As there have been issues in this area, log details about the screen selection process.
    NSScreen.logAll(subsystem: subsystem)
    NSScreen.log("Window is on screen", window.screen, details: false, subsystem: subsystem)

    // If a video is not actively playing then the initial drawing of the view needs to be forced.
    // The forceDraw method will check to see if drawing is actually needed.
    forceDraw("window loaded")
  }

  func setWindowToolbar() {
    guard let window else { return }

    let compactUI = Preference.bool(for: .compactUI)
    let hasLeadingSidebar = sidebars.leadingSidebar.status != .hidden
    // Keep the full native title and traffic light spacing in fullscreen.
    if !fsState.isFullscreen && compactUI && !hasLeadingSidebar {
      window.toolbar = nil
    } else if window.toolbar == nil {
      window.toolbar = NSToolbar()
      window.toolbarStyle = .unified
      window.toolbar?.displayMode = .iconOnly
    }
    window.titlebarAppearsTransparent = true
    window.titlebarSeparatorStyle = .none
  }

  /// Returns the position in seconds for the given percent of the total duration of the video the percentage represents.
  ///
  /// The number of seconds returned must be considered an estimate that could change. The duration of the video is obtained from
  /// the [mpv](https://mpv.io/manual/stable/) `duration` property. The documentation for this property cautions that
  /// mpv is not always able to determine the duration and when it does return a duration it may be an estimate. If the duration is
  /// unknown this method will fallback to using the current playback position, if that is known. Otherwise this method will return zero.
  /// - Parameter percent: Position in the video as a percentage of the duration.
  /// - Returns: The position in the video the given percentage represents.
  private func percentToSeconds(_ percent: Double) -> Double {
    if let duration = player.info.videoDuration?.second {
      return duration * percent / 100
    } else if let position = player.info.videoPosition?.second {
      return position * percent / 100
    } else {
      return 0
    }
  }

  func addVideoViewToWindow() {
    if videoView.superview !== videoViewContainer {
      videoView.superview?.removeFromSuperview()
      videoViewContainer.addSubview(videoView, positioned: .below, relativeTo: nil)
    }
    videoView.translatesAutoresizingMaskIntoConstraints = false
    if videoViewConstraints.isEmpty {
      videoViewConstraints = [
        .leading: videoView.leadingAnchor.constraint(equalTo: videoViewContainer.leadingAnchor),
        .trailing: videoViewContainer.trailingAnchor.constraint(equalTo: videoView.trailingAnchor),
        .top: videoView.topAnchor.constraint(equalTo: videoViewContainer.topAnchor),
        .bottom: videoViewContainer.bottomAnchor.constraint(equalTo: videoView.bottomAnchor)
      ]
    }
    layoutSides.forEach { videoViewConstraints[$0]?.isActive = true }
  }

  func updateVideoViewConstraints(_ constraints: [NSLayoutConstraint.Attribute: CGFloat]) {
    for (attr, value) in constraints {
      let extensionWidth = (attr == .leading || attr == .trailing) ? lastNotchExtension : 0
      videoViewConstraints[attr]?.constant = value - extensionWidth
    }
  }

  private func setupVideoContainerConstraints() {
    let cv = videoBackdropView.contentView

    layoutSides.forEach { videoContainerConstraints[$0].flatMap(cv.removeConstraint) }
    // Chrome and sidebars overlay the video; the frame always follows its aspect.
    layoutSides.forEach { attr in
      videoContainerConstraints[attr] = NSLayoutConstraint(item: videoViewContainer!, attribute: attr,
        relatedBy: .equal, toItem: cv, attribute: attr, multiplier: 1, constant: 0)
    }
    layoutSides.forEach { videoContainerConstraints[$0]?.isActive = true }
  }

  private func updateVideoContainerConstraints(_ constraints: [NSLayoutConstraint.Attribute: CGFloat]) {
    for (attr, value) in constraints {
      videoContainerConstraints[attr]?.constant = value
    }
  }

  private func setupOSCToolbarButtons(_ buttons: [Preference.ToolBarButton]) {
    let effectiveButtons = buttons.filter {
      ($0 != .liveText || Preference.isLiveTextEnabled) && ($0 != .plugins || IINA_ENABLE_PLUGIN_SYSTEM)
    }
    oscToolbarView.views.forEach { oscToolbarView.removeView($0) }
    let liveTextEnabled = Preference.bool(for: .enableLiveText)
    for buttonType in effectiveButtons {
      let button = OSCButton()
      OSCToolbarButton.setStyle(of: button, buttonType: buttonType, reducedWidth: false)
      if buttonType == .liveText && liveTextEnabled {
        button.image = Preference.ToolBarButton.liveText.alternateImage()
      }
      button.action = #selector(self.toolBarButtonAction(_:))
      oscToolbarView.addView(button, in: .trailing)
    }
    syncDockedToolbar()
    updateOSCExtendedDynamicRange(force: true)

//    let menuButton = NSButton()
//    menuButton.bezelStyle = .regularSquare
//    menuButton.image = .sf("chevron.forward.2")
//    menuButton.isBordered = false
//    menuButton.refusesFirstResponder = true
//    menuButton.size(width: Preference.ToolBarButton.frameSize, height: Preference.ToolBarButton.frameSize)
//    oscToolbarView.addView(menuButton, in: .trailing)
  }

  private func syncDockedToolbar() {
    dockedOSCState.toolbar = oscToolbarView.arrangedSubviews.compactMap { view in
      guard let button = view as? NSButton, let image = button.image else { return nil }
      return OSCToolbarItem(id: button.tag, image: image, label: button.toolTip ?? "")
    }
  }

  func updateOSCExtendedDynamicRange(force: Bool = false) {
    let enabled = player.info.hdrEnabled && !ProcessInfo.processInfo.isLowPowerModeEnabled
    let screen = window?.screen
    let headroom = OSCExtendedDynamicRange.headroom(
      hdrEnabled: enabled,
      currentDisplayHeadroom: screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1,
      potentialDisplayHeadroom: screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1,
      renderedContentHeadroom: videoView.videoLayer.contentsHeadroom)
    guard force || enabled != oscEDREnabled || abs(headroom - oscEDRHeadroom) >= 0.05 else { return }
    oscEDREnabled = enabled
    oscEDRHeadroom = headroom
    thumbnailPeekView.setHDRPlaybackEnabled(enabled)
    oscFloatingView.setPrefersUnfilteredVisibleAppearance(enabled)
    oscFloatingView.setContentExtendedDynamicRange(enabled, headroom: headroom)

    [oscBottomView, titleBarView, oscPlayControlView,
     oscToolbarView, oscVolumeView, oscSliderView].forEach {
      $0?.setExtendedDynamicRange(enabled, headroom: headroom)
    }

    // Every playback overlay shares the same HDR/display decision, including
    // the pause OSD and panels that are revealed after playback has paused.
    [timePreviewView, additionalInfoView].forEach {
      $0?.setContentExtendedDynamicRange(enabled, headroom: headroom)
    }
    sidebars.sideBars.forEach {
      $0.view.setContentExtendedDynamicRange(enabled, headroom: headroom)
    }
    playButton.rootView.headroom = headroom
    floatingOSCTransport?.rootView.playback.headroom = headroom
    dockedOSCTransport?.rootView.playback.headroom = headroom
    oscTimeline.headroom = enabled ? headroom : 1
    let primaryColor = PlaybackControlStyle.foreground(headroom: headroom)
    let secondaryColor = OSCExtendedDynamicRange.color(.secondaryLabelColor, headroom: headroom)
    [leftArrowButton, rightArrowButton].forEach {
      $0?.contentTintColor = primaryColor
    }
    oscToolbarView.arrangedSubviews.compactMap { $0 as? NSButton }.forEach {
      $0.contentTintColor = primaryColor
    }
    ([leftArrowButton, rightArrowButton] +
      oscToolbarView.arrangedSubviews.compactMap { $0 as? NSButton }).forEach {
      ($0 as? OSCButton)?.extendedDynamicRangeHeadroom = enabled ? headroom : 1
    }
    muteButton.extendedDynamicRangeHeadroom = enabled ? headroom : 1
    muteButton.imageView.contentTintColor = primaryColor
    [leftLabel, rightLabel].forEach {
      $0?.textColor = oscPosition == .floating
        ? OSCExtendedDynamicRange.color(.labelColor, headroom: headroom) : secondaryColor
    }
    [oscSpeedLabelLeft, oscSpeedLabelRight].forEach {
      $0?.textColor = secondaryColor
    }
    playSlider.extendedDynamicRangeHeadroom = enabled ? headroom : 1
    (volumeSlider as? VolumeSlider)?.extendedDynamicRangeHeadroom = enabled ? headroom : 1
  }

  @objc
  private func updateOSCToolbarButtons(_ notification: Notification) {
    func highlight(_ button: Preference.ToolBarButton, _ isHighlighted: Bool) {
      let buttons = oscToolbarView.subviews as! [NSButton]
      let currentButton = buttons.first(where: { $0.tag == button.rawValue })
      currentButton?.image = isHighlighted ? button.alternateImage() : button.image()
    }

    let enable = (notification.userInfo?["enable"] as? Bool ?? false)
    defer { syncDockedToolbar() }
    switch notification.name {
    case .yinaPIPStatusChanged:
      highlight(.pip, enable)
    case .yinaFullscreenChanged:
      highlight(.fullScreen, enable)
    case .yinaSidebarStatusChanged:
      // no userInfo is provided in this notification
      highlight(.settings, PlaybackSettingsWindowController.isShown(for: player))
      highlight(.plugins, sidebars.isShowing(.plugins))
      fadeableViews.update()
    default:
      break
    }
  }

  private let settingsExpansion = OSCSettingsExpansion()
  var mountedQuickSettingsHost: OSCSettingsHost? { settingsExpansion.mounted }
  var quickSettingsHost: OSCSettingsHost? { settingsExpansion.host }

  private func applyQuickSettingsMinimum() {
    guard let window, let screen = window.screen else { return }
    let frame = window.frame
    let aspect = window.aspectRatio.width > 0 ? window.aspectRatio : frame.size
    let minimum = OSCSettingsExpansion.minimumFrame(for: aspect, available: screen.visibleFrame.size)
    guard minimum.width > 0 else { return }
    window.minSize = minimum
    if !fsState.isFullscreen && (frame.width < minimum.width || frame.height < minimum.height) {
      window.setFrame(frame.centeredResize(to: minimum).constrain(in: screen.visibleFrame), display: true)
    }
  }

  func setQuickSettingsHost(_ host: OSCSettingsHost?, animated: Bool = true) {
    if host != nil {
      applyQuickSettingsMinimum()
    } else {
      window?.minSize = AppData.mainWindowMinSize
    }
    oscFloatingView.setSettingsPosition(host != nil && oscPosition == .floating,
                                        animated: animated && !AccessibilityPreferences.motionReductionEnabled)
    settingsExpansion.setHost(host, in: videoViewContainer,
                              animated: animated && !AccessibilityPreferences.motionReductionEnabled) { [weak self] in
      self?.window?.contentView?.layoutSubtreeIfNeeded()
    }
    host?.view.appearance = NSAppearance(named: .darkAqua)
    host?.view.setExtendedDynamicRange(oscEDREnabled, headroom: oscEDRHeadroom)
    if host != nil { destroyTimer(); showUI() } else { updateTimer() }
  }

  private func setupOnScreenController(withPosition newPosition: Preference.OSCPosition, forced: Bool = false) {
    guard forced || oscPosition != newPosition else { return }

    let isSwitchingToTop = newPosition == .top
    let isSwitchingFromTop = oscPosition == .top
    let isFloating = newPosition == .floating

    // reset
    [oscFloatingView, oscBottomView].forEach { $0.isHidden = true }

    oscFloatingView.isDragging = false

    // detach all fragment views
    [titleBarView.oscView, oscBottomView.oscView].forEach { stackView in
      stackView!.views.forEach {
        stackView!.removeView($0)
      }
    }
    resetTransportHierarchyForLayoutChange()
    [oscToolbarView, oscVolumeView].forEach {
        $0!.removeFromSuperview()
    }

    let isInFullScreen = fsState.isFullscreen
    titleBarView.update(hasOSC: isSwitchingToTop, inFullScreen: isInFullScreen)

    if isSwitchingFromTop && isInFullScreen {
      titleBarView.isHidden = true
    }

    oscBottomView.updateVerticalConstraint(isDisplaying: newPosition == .bottom)

    oscPosition = newPosition
    oscPlayControlMiddleView.spacing = isFloating ? 4 : OSCDesignMetrics.dockedTransportSpacing
    configureTransportHierarchy(isFloating)

    // add fragment views
    switch oscPosition {
    case .floating:
      currentControlBar = oscFloatingView
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelLeftContainer)
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelRightContainer)
      oscPlayControlView.setVisibilityPriority(.mustHold, for: oscPlayControlMiddleView)
      let floating = oscFloatingView.oscBottomView!
      attachTransportToFloatingView(floating)
      oscFloatingView.initPosition()
    case .top:
      let oscTopMainView = titleBarView.oscView!
      currentControlBar = nil
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelLeftContainer)
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelRightContainer)
      attachDockedOSC(to: oscTopMainView)
    case .bottom:
      oscBottomView.isHidden = false
      let oscBottomMainView = oscBottomView.oscView!
      currentControlBar = oscBottomView
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelLeftContainer)
      oscPlayControlView.setVisibilityPriority(.notVisible, for: oscSpeedLabelRightContainer)
      attachDockedOSC(to: oscBottomMainView)
    }

    configureQuickTimeOSC(isFloating)
    if let quickSettingsHost { setQuickSettingsHost(quickSettingsHost, animated: false) }

    fadeableViews.update()
    showUI()
  }

  private func makeOSCTimelineActions() -> OSCTimelineActions {
    return OSCTimelineActions(
        seek: { [weak self] value in
          guard let self, self.player.info.state.active, self.player.info.state != .loading else { return }
          self.player.seek(percent: value, forceExact: !self.followGlobalSeekTypeWhenAdjustSlider)
          if self.swiftUITimelineFrameInWindow != nil { self.updateTimePreview(value / 100) }
        },
        editingChanged: { [weak self] editing in
          guard let self else { return }
          self.oscTimeline.editing = editing
          if editing { self.liveText.clearAnalysis(); self.thumbnailPeekView.isHidden = true }
          self.player.setScrubbing(.slider, active: editing)
        },
        toggleTime: DurationDisplayTextField.DisplayMode.advance,
        moveLoop: { [weak self] isA, percent in
          guard let self else { return }
          let seconds = self.percentToSeconds(percent)
          if isA { self.oscTimeline.loopA = percent; self.player.abLoopA = seconds }
          else { self.oscTimeline.loopB = percent; self.player.abLoopB = seconds }
        },
        hover: { [weak self] point, frame in self?.swiftUITimelineHover(point, frame: frame) },
        setPrecision: { DurationDisplayTextField.setDisplayPrecision($0) })
  }

  /// Both transport layouts route their background gestures to the existing settings owner.
  private func installQuickSettingsGestures(on view: NSView) {
    let press = NSPressGestureRecognizer(target: self, action: #selector(openQuickSettingsOnPress(_:)))
    press.minimumPressDuration = 1
    press.delaysPrimaryMouseButtonEvents = false
    view.addGestureRecognizer(press)
    let secondaryClick = NSClickGestureRecognizer(target: self, action: #selector(openQuickSettingsOnSecondaryClick(_:)))
    secondaryClick.buttonMask = 0x2
    view.addGestureRecognizer(secondaryClick)
  }

  @objc private func openQuickSettingsOnPress(_ gesture: NSPressGestureRecognizer) {
    guard gesture.state == .began else { return }
    PlaybackSettingsWindowController.shared.show(for: player)
  }

  @objc private func openQuickSettingsOnSecondaryClick(_ gesture: NSClickGestureRecognizer) {
    guard gesture.state == .ended else { return }
    PlaybackSettingsWindowController.shared.show(for: player)
  }

  private func makeFloatingOSCTransport() -> NSHostingView<FloatingOSCTransport> {
    let host = NSHostingView(rootView: FloatingOSCTransport(playback: playButton.rootView,
                                                            timeline: oscTimeline, actions: makeOSCTimelineActions()))
    installQuickSettingsGestures(on: host)
    return host
  }

  private func makeDockedOSCTransport() -> NSHostingView<DockedOSCTransport> {
    let host = NSHostingView(rootView: DockedOSCTransport(
      playback: playButton.rootView, timeline: oscTimeline, timelineActions: makeOSCTimelineActions(),
      state: dockedOSCState, leftPressureButton: leftArrowButton, rightPressureButton: rightArrowButton,
      arrow: { [weak self] in self?.arrowButtonAction(left: $0) },
      toolbarAction: { [weak self] raw in
        guard let self, let type = Preference.ToolBarButton(rawValue: raw), let anchor = self.dockedOSCTransport else { return }
        self.performToolbarButtonAction(type, anchor: anchor)
      },
      toggleMute: { [weak self] in
        guard let self else { return }
        self.player.toggleMute()
      },
      setVolume: { [weak self] value in
        guard let self else { return }
        self.volumeSlider.doubleValue = value
        self.volumeSliderChanges(self.volumeSlider)
        self.dockedOSCState.volume = self.volumeSlider.doubleValue
      },
      volumeHover: { [weak self] in self?.dockedVolumeHover($0) }))
    installQuickSettingsGestures(on: host)
    return host
  }

  private func configureTransportHierarchy(_ isFloating: Bool) {
    if isFloating {
      oscPlayControlMiddleView.removeArrangedSubview(playButton)
      playButton.removeFromSuperview()
      oscSliderView.removeFromSuperview()
      let host = makeFloatingOSCTransport()
      host.translatesAutoresizingMaskIntoConstraints = false
      host.sizingOptions = [.intrinsicContentSize]
      floatingOSCTransport = host
      oscTransportView.addArrangedSubview(host)
      host.widthAnchor.constraint(equalTo: oscTransportView.widthAnchor).isActive = true
      oscTransportView.setVisibilityPriority(.mustHold, for: host)
    } else {
      if let host = floatingOSCTransport {
        oscTransportView.removeArrangedSubview(host)
        host.removeFromSuperview()
        oscSliderView.removeFromSuperview()
        floatingOSCTransport = nil
        swiftUITimelineFrameInWindow = nil
        if oscTimeline.editing { oscTimeline.editing = false; player.setScrubbing(.slider, active: false) }
      }
      if playButton.superview !== oscPlayControlMiddleView {
        playButton.removeFromSuperview()
        oscPlayControlMiddleView.insertArrangedSubview(playButton, at: 1)
      }
    }
  }

  private func attachDockedOSC(to stack: NSStackView) {
    let controls: [NSView] = [leftArrowButton, playButton, rightArrowButton]
    controls.forEach {
      oscPlayControlMiddleView.removeArrangedSubview($0)
      $0.removeFromSuperview()
    }
    let host = makeDockedOSCTransport()
    host.translatesAutoresizingMaskIntoConstraints = false
    host.sizingOptions = [.intrinsicContentSize]
    dockedOSCTransport = host
    stack.addView(host, in: .leading)
    stack.setVisibilityPriority(.mustHold, for: host)
  }

  private func resetTransportHierarchyForLayoutChange() {
    if let host = dockedOSCTransport {
      if let stack = host.superview as? NSStackView { stack.removeArrangedSubview(host) }
      host.removeFromSuperview()
      dockedOSCTransport = nil
      dockedVolumeFrameInWindow = nil
      swiftUITimelineFrameInWindow = nil
      let controls: [NSView] = [leftArrowButton, playButton, rightArrowButton]
      controls.forEach { $0.removeFromSuperview() }
      controls.enumerated().forEach { index, view in
        if !oscPlayControlMiddleView.arrangedSubviews.contains(view) { oscPlayControlMiddleView.insertArrangedSubview(view, at: index) }
      }
      if oscTimeline.editing { oscTimeline.editing = false; player.setScrubbing(.slider, active: false) }
    }
    configureTransportHierarchy(false)
    [oscSliderView, oscTransportView, oscPlayControlView].forEach {
      if let stackView = $0!.superview as? NSStackView {
        stackView.removeArrangedSubview($0!)
      }
      $0!.removeFromSuperview()
    }
  }

  private func attachTransportToFloatingView(_ floating: TimeLabelOverflowedStackView) {
    floating.orientation = .horizontal
    floating.alignment = .centerY
    floating.spacing = OSCDesignMetrics.floatingHorizontalInset
    floating.addView(oscTransportView, in: .leading)
    floating.heightAnchor.constraint(greaterThanOrEqualToConstant: PlaybackControlStyle.oscButtonSide).isActive = true
    oscTransportView.heightAnchor.constraint(equalTo: floating.heightAnchor).isActive = true
    oscTransportView.widthAnchor.constraint(equalTo: floating.widthAnchor).isActive = true
    floating.setVisibilityPriority(.mustHold, for: oscTransportView)
  }

  private func configureQuickTimeOSC(_ enabled: Bool) {
    (leftArrowButton as? OSCButton)?.setQuickTimeStyle(enabled)
    (rightArrowButton as? OSCButton)?.setQuickTimeStyle(enabled)
    playSlider.setQuickTimeStyle(enabled)
    oscTimeline.knobSize = playSlider.sliderCell.knobRect(flipped: playSlider.isFlipped).size
    if enabled { NSLayoutConstraint.deactivate(oscSliderLabelConstraints) }
    NSLayoutConstraint.deactivate(dockedTimeWidths)
    if !enabled { NSLayoutConstraint.activate(oscSliderLabelConstraints) }
    if !enabled { NSLayoutConstraint.activate(dockedTimeWidths) }
    for (index, label) in [leftLabel, rightLabel].enumerated() {
      label!.setContentHuggingPriority(enabled ? .required : timeLabelHugging[index], for: .horizontal)
    }
    leftLabel.alignment = enabled ? .right : .center
    rightLabel.alignment = enabled ? .left : .center
    // Keep both time labels in every OSC layout; only the timeline compresses.
    leftLabel.isHidden = false
    rightLabel.isHidden = false
    oscPlaySliderTopConstraint.constant = DockedOSCLayout.playSliderInset
    oscPlaySliderBottomConstraint.constant = DockedOSCLayout.playSliderInset

    let labelColor: NSColor = enabled ? .labelColor : .secondaryLabelColor
    leftLabel.textColor = labelColor
    rightLabel.textColor = labelColor

    updateArrowButtons()
    updateOSCExtendedDynamicRange(force: true)
  }

  // MARK: - Mouse / Trackpad events

  override func keyDown(with event: NSEvent) {
    if welcomePlayback != nil, event.keyCode == 53, case .windowed = fsState {
      finishWelcomePlayback()
      return
    }
    if quickSettingsHost != nil, event.keyCode == 53 {
      PlaybackSettingsWindowController.dismiss(for: player)
      return
    }
    super.keyDown(with: event)
  }

  override func pressureChange(with event: NSEvent) {
    if isCurrentPressInSecondStage == false && event.stage == 2 {
      performMouseAction(Preference.enum(for: .forceTouchAction))
      isCurrentPressInSecondStage = true
    } else if event.stage == 1 {
      isCurrentPressInSecondStage = false
    }
  }

  /// Workaround for issue #4183, Cursor remains visible after resuming playback with the touchpad using secondary click
  ///
  /// When YINA hides the OSC it also calls the macOS AppKit method `NSCursor.setHiddenUntilMouseMoves` to hide the
  /// cursor. In macOS Catalina that method works as documented and keeps the cursor hidden until the mouse moves. Starting with
  /// macOS Big Sur the cursor becomes visible if mouse buttons are clicked without moving the mouse. To workaround this defect
  /// call this method again to keep the cursor hidden when the OSC is not visible.
  ///
  /// This erroneous behavior has been reported to Apple as: "Regression in NSCursor.setHiddenUntilMouseMoves"
  /// Feedback number FB11963121
  private func workaroundCursorDefect() {
    guard animationState == .hidden else { return }
    NSCursor.setHiddenUntilMouseMoves(true)
  }

  // AppKit reveals the cursor on every wheel event. Hide it once after the last
  // event, including momentum after Command is released, to avoid flickering.
  private func hideCursorAfterScroll() {
    guard animationState == .hidden || animationState == .willHide else { return }
    let delay: TimeInterval = 0.2
    if let scrollCursorTimer {
      scrollCursorTimer.fireDate = Date(timeIntervalSinceNow: delay)
      return
    }
    scrollCursorTimer = Timer.scheduledTimerInCommonMode(withTimeInterval: delay, repeats: false) { [weak self] _ in
      guard let self else { return }
      self.scrollCursorTimer = nil
      guard !self.isRetired, self.window?.isKeyWindow == true, self.isMouseInWindow,
            self.animationState == .hidden || self.animationState == .willHide,
            self.pipStatus == .notInPIP, !self.interactiveMode.isActive, !self.liveText.isActive,
            self.sidebars.resizingSidebarSide == nil else { return }
      NSCursor.setHiddenUntilMouseMoves(true)
    }
  }

  override func mouseDown(with event: NSEvent) {
    if Logger.isEmitting(.verbose) {
      log("MainWindow mouseDown @ \(event.locationInWindow)", level: .verbose)
    }
    workaroundCursorDefect()
    if oscPosition == .floating,
       !oscFloatingView.isHiddenOrHasHiddenAncestor,
       event.inAnyOf([oscFloatingView]),
       oscFloatingView.routeMouseDown(event) {
      mousePosRelatedToWindow = nil
      return
    }
    if let settings = quickSettingsHost, event.inAnyOf([settings.view]) {
      mousePosRelatedToWindow = nil
      return
    }
    // do nothing if it's related to floating OSC
    guard !oscFloatingView.isDragging else { return }
    mousePosRelatedToWindow = event.locationInWindow
    let consumedBySidebar = sidebars.handleMouseDown(event, at: event.locationInWindow)
    // currently, it only passes the event to plugins in super
    if !consumedBySidebar {
      super.mouseDown(with: event)
    }
  }

  override func mouseDragged(with event: NSEvent) {
    if sidebars.handleMouseDragged(event) {
      return
    }
    if !fsState.isFullscreen {
      guard !oscFloatingView.isDragging else { return }

      if let mousePosRelatedToWindow {
        if !isDragging {
          /// Require that the user must drag the cursor at least a small distance for it to start a "drag" (`isDragging==true`)
          /// The user's action will only be counted as a click if `isDragging==false` when `mouseUp` is called.
          /// (Apple's trackpad in particular is very sensitive and tends to call `mouseDragged()` if there is even the slightest
          /// roll of the finger during a click, and the distance of the "drag" may be less than `minimumInitialDragDistance`)
          if mousePosRelatedToWindow.distance(to: event.locationInWindow) <= minimumInitialDragDistance {
            return
          }
          if Logger.isEmitting(.verbose) {
            log("MainWindow mouseDrag: minimum dragging distance was met", level: .verbose)
          }
          isDragging = true
        }
        window?.performDrag(with: event)
        super.informPluginMouseDragged(with: event)
      }
    }
  }

  override func mouseUp(with event: NSEvent) {
    if Logger.isEmitting(.verbose) {
      log("MainWindow mouseUp @ \(event.locationInWindow), isDragging: \(isDragging), resizingSidebar: \(String(describing: sidebars.resizingSidebarSide)), clickCount: \(event.clickCount)", level: .verbose)
    }
    workaroundCursorDefect()
    mousePosRelatedToWindow = nil
    if let settings = quickSettingsHost, !isDragging, event.inAnyOf([settings.view]) { return }
    if isDragging {
      // if it's a mouseup after dragging window
      isDragging = false
    } else if sidebars.handleMouseUp(event) {
      // sidebar handled it (resize finish or click-outside-to-dismiss)
    } else {
      if event.clickCount == 2 && event.inAnyOf([titleBarView]) {
        let userDefault = AppEnvironment.defaults.string(forKey: "AppleActionOnDoubleClick")
        if userDefault == "Minimize" {
          window?.performMiniaturize(nil)
        } else if userDefault == "Maximize" {
          window?.performZoom(nil)
        }
        return
      }

      if event.clickCount == 1, event.inAnyOf([videoViewContainer]), !event.inAnyOf(mouseActionDisabledViews) {
        let dismissedSettings = quickSettingsHost != nil
        hideUI(force: true)
        if dismissedSettings { return }
      }
      super.mouseUp(with: event)
    }
  }

  override func otherMouseDown(with event: NSEvent) {
    workaroundCursorDefect()
    super.otherMouseDown(with: event)
  }

  override func otherMouseUp(with event: NSEvent) {
    workaroundCursorDefect()
    super.otherMouseUp(with: event)
  }

  /// Workaround for issue #4183, Cursor remains visible after resuming playback with the touchpad using secondary click
  ///
  /// AppKit contains special handling for [rightMouseDown](https://developer.apple.com/documentation/appkit/nsview/event_handling/1806802-rightmousedown) having to do with contextual menus.
  /// Even though the documentation indicates the event will be passed up the responder chain, the event is not being received by the
  /// window controller. We are having to catch the event in the view. Because of that we do not call the super method and instead
  /// return to the view.`
  override func rightMouseDown(with event: NSEvent) {
    workaroundCursorDefect()
    super.rightMouseDown(with: event)
  }

  override func rightMouseUp(with event: NSEvent) {
    workaroundCursorDefect()
    super.rightMouseUp(with: event)
  }

  override internal func performMouseAction(_ action: Preference.MouseClickAction) {
    super.performMouseAction(action)
    switch action {
    case .fullscreen:
      toggleWindowFullScreen()
    case .hideOSC:
      hideUIAndCursor()
    case .togglePIP:
      menuTogglePIP(.dummy)
    case .abLoop:
      player.abLoop()
    case .resetSpeed:
      player.setSpeed(1.0)
    default:
      break
    }
  }

  override func scrollWheel(with event: NSEvent) {
    if !event.modifierFlags.contains(.command) {
      if scrollCursorTimer != nil && !event.momentumPhase.isEmpty { hideCursorAfterScroll() }
      super.scrollWheel(with: event) // Reset scroll direction when Command is released.
      return
    }
    guard !interactiveMode.isActive else { return }
    if !isMomentumScrollingAllowed && !event.momentumPhase.isEmpty {
      // ignore delta caused by abrupt momentum phases
      return
    }
    /**
     reference: https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/EventOverview/HandlingTouchEvents/HandlingTouchEvents.html#//apple_ref/doc/uid/10000060i-CH13

     normal momentum scrolling will be like this:
        phase=Began momentumPhase=None
        phase=Changed momentumPhase=None
        ...
        **phase=Ended** momentumPhase=None
        **phase=None** momentumPhase=None
        phase=None **momentumPhase=Began**

     abnormal momentum scrolling, e.g. after dismissing notification banner quickly like:
        phase=None **momentumPhase=Began/Changed**
     */
    isMomentumScrollingAllowed = event.phase.contains(.ended) || isMouseInWindow // previous
    let overTimeline = swiftUITimelineFrameInWindow?.contains(event.locationInWindow) ?? false
    guard !overTimeline else { return }
    if (dockedVolumeFrameInWindow?.contains(event.locationInWindow) ?? false) && volumeSlider.isEnabled {
      volumeOverride = true
    } else {
      guard !event.inAnyOf([currentControlBar]) else { return }
    }

    guard !event.inAnyOf(sidebars.mouseActionDisabledViews + [titleBarView])
               || volumeOverride else { return }

    hideCursorAfterScroll()
    super.scrollWheel(with: event)

    volumeOverride = false
  }

  override func mouseEntered(with event: NSEvent) {
    guard !interactiveMode.isActive else { return }
    guard let obj = event.trackingArea?.userInfo?["obj"] as? Int else {
      log("No data for tracking area", level: .warning)
      return
    }
    mouseExitEnterCount += 1
    if obj == 0 {
      // main window
      isMouseInWindow = true
      showUI()
      updateTimer()
    } else if obj == 1 {
      // slider
      if oscFloatingView.isDragging { return }
      isMouseInSlider = true
      refreshSeekTimeAndThumbnail(from: event)
    }
  }

  override func mouseExited(with event: NSEvent) {
    guard !interactiveMode.isActive else { return }
    guard let obj = event.trackingArea?.userInfo?["obj"] as? Int else {
      log("No data for tracking area", level: .warning)
      return
    }
    mouseExitEnterCount += 1
    if obj == 0 {
      // main window
      isMouseInWindow = false
      if oscFloatingView.isDragging { return }
      destroyTimer()
      hideUI()
      // reset after moved out of window
      isMomentumScrollingAllowed = false
    } else if obj == 1 {
      // slider
      isMouseInSlider = false
      refreshSeekTimeAndThumbnail(from: event)
    }
  }

  override func mouseMoved(with event: NSEvent) {
    guard !interactiveMode.isActive else { return }

    refreshSeekTimeAndThumbnail(from: event)
    if isMouseInWindow {
      showUI()
    }
    // check whether mouse is in osc
    if event.inAnyOf([currentControlBar, titleBarView]) {
      destroyTimer()
    } else {
      updateTimer()
    }
  }

  private var pictureViewport: CGSize = .zero
  private var pictureTopMargin = 0.0
  private var consumedNotchPinch = false
  private var lastNotchExtension: CGFloat = 0

  func notchPictureDidChange(width: Int64, height: Int64, top: Int64) {
    pictureViewport = CGSize(width: CGFloat(width), height: CGFloat(height))
    pictureTopMargin = Double(top)
    refreshNotchFullscreen()
  }

  private func eligibleForNotch(on screen: NSScreen) -> Bool {
    guard screen.safeAreaInsets.top > 0, let player = livePlayer,
          player.info.state.loaded, let track = player.info.currentTrack(.video), !track.isAlbumart,
          pipStatus == .notInPIP, !interactiveMode.isActive,
          let size = displayedVideoSize, size.width > 0, size.height > 0 else { return false }
    let safeHeight = screen.frame.height - screen.safeAreaInsets.top
    // Prefer the actual mpv picture margins, including zoom, pan and crop,
    // when the renderer has reported the fullscreen viewport.
    if pictureViewport.height > 0,
       abs(pictureViewport.width / pictureViewport.height * safeHeight - screen.frame.width) < 3 {
      return pictureTopMargin <= 1
    }
    return screen.frame.width * size.height / size.width >= safeHeight - 1
  }

  func prepareNotchFullscreen() {
    guard let window = window as? MainWindow, let screen = window.screen else { return }
    window.notchFullscreen.prepare(window: window, eligible: eligibleForNotch(on: screen),
                                   enabled: Preference.bool(for: .useFullDisplayHeight))
  }

  private func refreshNotchFullscreen() {
    guard case .fullscreen = fsState, let window = window as? MainWindow, let screen = window.screen else { return }
    window.notchFullscreen.update(window: window, eligible: eligibleForNotch(on: screen),
                                  enabled: Preference.bool(for: .useFullDisplayHeight))
    fullscreenTitlebar.controlFrame = window.notchFullscreen.originalFrame
    titleBarView?.fullscreenNotchInset = window.notchFullscreen.isExpanded ? screen.safeAreaInsets.top : 0
    applyNotchExtension(window.notchFullscreen.horizontalExtension)
  }

  private func applyNotchExtension(_ extensionWidth: CGFloat) {
    let delta = extensionWidth - lastNotchExtension
    guard delta != 0 else { return }
    lastNotchExtension = extensionWidth
    for side in [NSLayoutConstraint.Attribute.leading, .trailing] {
      videoViewConstraints[side]?.constant -= delta
    }
  }

  private func leaveNotchFullscreen() {
    if let window = window as? MainWindow { window.notchFullscreen.restore(window: window, leavingSpace: true) }
    titleBarView?.fullscreenNotchInset = 0
    applyNotchExtension(0)
  }

  @objc func handleMagnifyGesture(recognizer: NSMagnificationGestureRecognizer) {
    guard pinchAction != .none else { return }
    guard !interactiveMode.isActive, let window, let screenFrame = window.screen?.visibleFrame else { return }

    if recognizer.state == .began { consumedNotchPinch = false }
    if case .fullscreen = fsState, let screen = window.screen, eligibleForNotch(on: screen) {
      if !consumedNotchPinch, abs(recognizer.magnification) >= 0.06,
         recognizer.state == .began || recognizer.state == .changed {
        consumedNotchPinch = true
        Preference.set(recognizer.magnification > 0, for: .useFullDisplayHeight)
      }
      return
    }
    if consumedNotchPinch { return }
    switch pinchAction {
    case .none:
      return
    case .fullscreen:
      // enter/exit fullscreen
      if recognizer.state == .began {
        let isEnlarge = recognizer.magnification > 0
        if isEnlarge != fsState.isFullscreen {
          recognizer.state = .recognized
          self.toggleWindowFullScreen()
        }
      }
    case .windowSize:
      if fsState.isFullscreen { return }

      // adjust window size
      if recognizer.state == .began {
        // began
        lastMagnification = recognizer.magnification
        videoView.videoLayer.inLiveResize = true
        frameWhenStartedPinching = window.frame
      } else if recognizer.state == .changed {
        // changed
        let scale = 1 + recognizer.magnification - lastMagnification
        if quickSettingsHost != nil {
          let size = frameWhenStartedPinching.size.multiply(max(0.01, scale))
            .satisfyMinSizeWithSameAspectRatio(window.minSize)
            .satisfyMaxSizeWithSameAspectRatio(screenFrame.size)
          window.setFrame(frameWhenStartedPinching.centeredResize(to: size).constrain(in: screenFrame), display: true)
        } else {
          let width = window.frame.width * scale
          let height = width / frameWhenStartedPinching.size.aspect
          if height < screenFrame.height && height > AppData.mainWindowMinSize.height && width > AppData.mainWindowMinSize.width {
            window.setFrame(frameWhenStartedPinching.centeredResize(to: NSSize(width: width, height: height)), display: true)
          }
          lastMagnification = recognizer.magnification
        }
      } else if [.ended, .cancelled, .failed].contains(recognizer.state) {
        updateWindowParametersForMPV()
        videoView.videoLayer.inLiveResize = false
      }
    }
  }

  // MARK: - Window delegate: Open / Close

  /// Displays the window.
  /// - Important: AppKit will refuse to move a window to a different screen before the window has been shown. If the origin
  ///     places the window on a screen other than `window.screen` then
  ///     [showWindow](https://developer.apple.com/documentation/appkit/nswindowcontroller/showwindow(_:))
  ///     will adjust the origin such that the window is within the current screen of the window. This will happen when
  ///     `determineScreenToUse` selects a different screen for the window based on `MainWindowLastPosition`.  To
  ///     workaround the AppKit behavior requires allowing `showWindow` to complete and then resetting the origin to display the
  ///     window on the correct screen. As of macOS Tahoe this AppKit defect has been fixed.
  /// - Parameter sender: The control sending the message; can be `nil`.
  override func showWindow(_ sender: Any?) {
    guard let window else { return }
    log("Showing window at \(window.frame)")
    super.showWindow(sender)
    resetCollectionBehavior()
    // start tracking mouse event
    let cv = playerOverlayView
    if cv.trackingAreas.isEmpty {
      cv.addTrackingArea(NSTrackingArea(rect: cv.bounds,
                                        options: [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                        owner: self, userInfo: ["obj": 0]))
    }
    if playSlider.trackingAreas.isEmpty {
      playSlider.addTrackingArea(NSTrackingArea(rect: playSlider.bounds,
                                                options: [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                                owner: self, userInfo: ["obj": 1]))
    }
    // Track the thumbs on the progress bar representing the A-B loop points and treat them as part
    // of the slider.
    if playSlider.abLoopA.trackingAreas.count <= 1 {
      playSlider.abLoopA.addTrackingArea(NSTrackingArea(rect: playSlider.abLoopA.bounds, options:  [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: ["obj": 1]))
    }
    if playSlider.abLoopB.trackingAreas.count <= 1 {
      playSlider.abLoopB.addTrackingArea(NSTrackingArea(rect: playSlider.abLoopB.bounds, options: [.activeAlways, .enabledDuringMouseDrag, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: ["obj": 1]))
    }

    // update timer
    updateTimer()

  }

  override func retireWindow() {
    finishWelcomePlayback()
    super.retireWindow()
    NotificationCenter.default.removeObserver(self)
    destroyTimer()
#if DEBUG
    pipTransitionTrace?.finish()
#endif
    pipController?.delegate = nil
    if let pipVideo, let pipController, pipTransition.needsDismissalOnRetirement,
       pipVideo.presentingViewController === pipController {
      pipController.dismiss(pipVideo)
    }
    pipTransition = PiPTransitionState()
    stopPiPSubtitleSession()
    cancelPiPSubtitleRestoreRetry()
  }

  func windowWillClose(_ notification: Notification) {
    fullscreenTitlebar.follow(nil)
    finishWelcomePlayback()
    finishClockTimer?.invalidate()
    leaveNotchFullscreen()
    PlaybackSettingsWindowController.dismiss(for: player)
    cancelPendingPiPEntry()
    shouldApplyInitialWindowSize = true
    // A source-window close must not reopen that window when native PiP
    // finishes dismissing, including a close already in progress.
    if let session = pipTransition.sessionID {
      pipTransition.preventWindowRestore(session)
      pipController?.replacementWindow = nil
      pipController?.replacementRect = .zero
    }
    if pipStatus == .inPIP {
      exitPIP(restoringWindow: false)
    }
    // stop playing
    player.stop()
    // stop tracking mouse event
    guard window != nil else { return }
    let cv = playerOverlayView
    cv.trackingAreas.forEach(cv.removeTrackingArea)
    playSlider.trackingAreas.forEach(playSlider.removeTrackingArea)
    AppEnvironment.defaults.set(NSStringFromRect(window!.frame), forKey: "MainWindowLastPosition")
    // Reset default visibilities
    thumbnailPeekView.isHidden = true
    timePreviewView.isHidden = true
    isMouseInSlider = false

    player.events.emit(.windowWillClose)
  }

  // MARK: - Window delegate: Full screen

  func beginWelcomePlayback(_ source: WelcomeCardPlayback) {
    guard let window else { return }
    welcomePlayback = source
    playerOverlayView.alphaValue = 0
    fadeableViews.update()
    source.prepare(window, video: videoViewContainer)
#if IINA_ENABLE_METAL_RENDERER
    videoView.videoLayer.setWelcomeViewport(on: window.screen)
#endif
    source.observeVideo(in: self)
  }

  func finishWelcomePlayback() {
    guard let source = welcomePlayback, let window else { return }
    welcomePlayback = nil
#if IINA_ENABLE_METAL_RENDERER
    videoView.videoLayer.observeWelcomeFrame(nil)
    videoView.videoLayer.setWelcomeViewport(on: nil)
#endif
    source.finish(window, video: videoViewContainer, restore: fsState == .windowed)
    playerOverlayView.alphaValue = 1
    fadeableViews.update()
  }

  // Keep the full unified toolbar for rollover. Without autoHideToolbar
  // AppKit pins its opaque row over the movie even when the controls fade.
  func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
    -> NSApplication.PresentationOptions {
    proposedOptions.union([.fullScreen, .autoHideToolbar])
  }

  func customWindowsToEnterFullScreen(for window: NSWindow) -> [NSWindow]? {
    return [window]
  }

  func customWindowsToExitFullScreen(for window: NSWindow) -> [NSWindow]? {
    return [window]
  }

  func window(_ window: NSWindow, startCustomAnimationToEnterFullScreenOn screen: NSScreen, withDuration duration: TimeInterval) {
    if let welcomePlayback {
      var destination = screen.frame
      if (window as? MainWindow)?.notchFullscreen.isExpanded != true {
        destination.size.height -= screen.safeAreaInsets.top
      }
      welcomePlayback.expand(window, to: destination, video: videoViewContainer, duration: duration)
      return
    }
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = duration
      window.animator().setFrame(screen.frame, display: true, animate: !Preference.bool(for: PK.disableAnimations))
    }, completionHandler: nil)
  }

  func window(_ window: NSWindow, startCustomAnimationToExitFullScreenWithDuration duration: TimeInterval) {
    if NSMenu.menuBarVisible() {
      NSMenu.setMenuBarVisible(false)
    }
    let priorWindowedFrame = fsState.priorWindowedFrame!

    NSAnimationContext.runAnimationGroup({ context in
      context.duration = duration
      window.animator().setFrame(priorWindowedFrame, display: true, animate: !Preference.bool(for: PK.disableAnimations))
    }, completionHandler: nil)

    NSMenu.setMenuBarVisible(true)
  }

  /// The window is about to enter full screen mode.
  ///
  /// The `NSWindowDelegate` method
  /// [windowWillEnterFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowwillenterfullscreen(_:))
  /// is called after the AppKit
  /// [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// method has been called when the window is not in full screen mode. Prepare the window to start transitioning to full screen mode.
  /// - Attention: After altering this method you _must_ update the
  ///     [windowDidFailToEnterFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidfailtoenterfullscreen(_:))
  ///     method which is responsible for reverting changes made by this method should the transition to full screen mode fail.
  /// - Parameter notification: A notification named
  ///     [willEnterFullScreenNotification](https://developer.apple.com/documentation/appkit/nswindow/willenterfullscreennotification).
  func windowWillEnterFullScreen(_ notification: Notification) {
    prepareNotchFullscreen()
#if DEBUG
    player.recordMediaOpeningStage("fullscreen will enter")
#endif
    log("Entering full screen mode")
    // When playback is paused the display link is stopped in order to avoid wasting energy on
    // needless processing. It must be running while transitioning to full screen mode.
    videoView.displayActive()
    interactiveMode.exit()

    liveText.clearAnalysis()

    // Set the appearance to match the theme so the titlebar matches the theme
    let yinaTheme = Preference.enum(for: .themeMaterial) as Preference.Theme
    window?.appearance = NSAppearance(yinaTheme: yinaTheme)

    // show titlebar
    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: true)

    setWindowFloatingOnTop(false, updateOnTopStatus: false)

    thumbnailPeekView.isHidden = true
    timePreviewView.isHidden = true
    isMouseInSlider = false

    fsState.startAnimatingToFullScreen(priorWindowedFrame: welcomePlayback?.restoreFrame ?? window!.frame)
    setWindowToolbar()
    fadeableViews.update()
  }

  /// The window has entered full screen mode.
  ///
  /// The `NSWindowDelegate` method
  /// [windowDidEnterFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidenterfullscreen(_:))
  /// is called after the transition into full screen mode has finished. Finish configuring the window for full screen mode.
  /// - Parameter notification: A notification named
  ///     [didEnterFullScreenNotification](https://developer.apple.com/documentation/appkit/nswindow/didenterfullscreennotification).
  func windowDidEnterFullScreen(_ notification: Notification) {
#if DEBUG
    player.recordMediaOpeningStage("fullscreen did enter")
#endif
    log("Entered full screen mode")
    fsState.finishAnimating()
    welcomePlayback?.didEnter(in: self)
    refreshNotchFullscreen()
    wasFullscreenOnActiveSpace = window?.isOnActiveSpace == true

    window?.titlebarAppearsTransparent = true

    liveText.requestAnalysis()

    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    forceDraw("entered full screen mode")

    if Preference.bool(for: .blackOutMonitor) {
      blackOutOtherMonitors()
    }
    fadeableViews.update()

    if player.info.state == .paused {
      if Preference.bool(for: .playWhenEnteringFullScreen) {
        player.resume()
      } else {
        // When playback is paused the display link is stopped in order to avoid wasting energy on
        // needless processing. It must be running while transitioning to full screen mode. Now that
        // the transition has completed it can be stopped.
        videoView.displayIdle()
      }
    }

    updateWindowParametersForMPV()

    // Exit PIP if necessary
    if pipStatus == .inPIP {
      exitPIP()
    }

    additionalInfoView.update()
    player.events.emit(.windowFullscreenChanged, data: true)
    NotificationCenter.default.post(name: .yinaFullscreenChanged, object: nil, userInfo: ["enable": true])
    presentPendingPiPIfReady()
  }

  /// Called if the window failed to enter full screen mode.
  ///
  /// The AppKit [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// method can fail. If that happens while transitioning into full screen mode the `NWWindowDelegate` method
  /// [windowDidFailToEnterFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidfailtoenterfullscreen(_:))
  /// is called. When this happens the changes made by `windowWillEnterFullScreen` must be reverted.
  /// - Parameter window: The window that failed to enter to full screen mode.
  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    leaveNotchFullscreen()
    log("AppKit failed to enter full screen mode! Restoring previous windowed state", level: .warning)
    guard case .animating(let toFullscreen, let priorWindowedFrame) = fsState,
            toFullscreen else {
      // Must not occur! Represents an error in YINA or AppKit.
      log("Unable to restore windowed state: \(fsState)", level: .error)
      return
    }

    liveText.requestAnalysis()

    // Reset the full screen state to indicate exiting full screen mode so that finishAnimating
    // will correctly set the state to windowed.
    fsState = .animating(toFullscreen: false, priorWindowedFrame: priorWindowedFrame)
    fsState.finishAnimating()
    finishWelcomePlayback()

    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: false)
    setWindowToolbar()
    fadeableViews.update()
    showUI()
    updateTimer()

    if player.info.state == .playing {
      setWindowFloatingOnTop(isOntop, updateOnTopStatus: false)
    }

    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    forceDraw("failed to enter full screen mode")
    if player.info.state.active {
      updateWindowParametersForMPV()
    }
    presentPendingPiPIfReady()
  }

  /// The window is about to exit full screen mode.
  ///
  /// The `NSWindowDelegate` method [windowWillExitFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowwillexitfullscreen(_:))
  /// is called after the AppKit
  /// [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// method has been called when the window is in full screen mode. Prepare the window to start transitioning to windowed mode.
  /// - Attention: After altering this method you _must_ update the
  ///     [windowDidFailToExitFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidfailtoexitfullscreen(_:))
  ///     method which is responsible for reverting changes made by this method should the transition to windowed mode fail.
  /// - Parameter notification: A notification named
  ///     [willExitFullScreenNotification](https://developer.apple.com/documentation/appkit/nswindow/willexitfullscreennotification).
  func windowWillExitFullScreen(_ notification: Notification) {
    finishWelcomePlayback()
    leaveNotchFullscreen()
    log("Exiting full screen mode")
    // When playback is paused the display link is stopped in order to avoid wasting energy on
    // needless processing. It must be running while transitioning from full screen mode.
    videoView.displayActive()
    interactiveMode.exit()

    liveText.clearAnalysis()

    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: false)

    thumbnailPeekView.isHidden = true
    timePreviewView.isHidden = true
    additionalInfoView.isHidden = true
    isMouseInSlider = false

    fsState.startAnimatingToWindow()
    fadeableViews.update()
  }

  /// The window has left full screen mode.
  ///
  /// The `NSWindowDelegate` method
  /// [windowDidExitFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidexitfullscreen(_:))
  /// is called after the transition to windowed mode initiated by calling
  /// [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// completes. Finish configuring YINA for windowed mode.
  /// - Important: The following unexpected sequence of calls from AppKit has been encountered:
  ///     - windowWillExitFullScreen
  ///     - windowDidFailToExitFullScreen
  ///     - windowDidExitFullScreen
  ///
  ///     As this AppKit behavior is very hard to trigger it is not entirely clear why is happening. The working assumption is that this
  ///     occurs when the app starts to terminate after failing to exit full screen mode. See issue
  ///     [#5368](https://github.com/iina/iina/issues/5368) for more details.
  /// - Parameter notification: A notification named
  ///     [didExitFullScreenNotification](https://developer.apple.com/documentation/appkit/nswindow/didexitfullscreennotification).
  func windowDidExitFullScreen(_ notification: Notification) {
    // AppKit may repeat the completed callback. Keep the late callback after
    // a failed exit (still fullscreen), but do not repeat windowed cleanup.
    if case .windowed = fsState { return }
    log("Exited full screen mode")

    if fsState.isFullscreen {
      // YINA should not be in full screen mode at this point. The fsState should indicate YINA is
      // animating to the windowed state. This happens when AppKit calls windowDidExitFullScreen
      // after having called windowDidFailToExitFullScreen. As we think this is triggered when the
      // app starts terminating we only change fsState to indicate YINA was animating to windowed
      // mode. If this is not done the call to finishAnimating below will trigger a fatal error.
      log("AppKit exited full screen mode without informing yina", level: .warning)
      fsState.startAnimatingToWindow()
    }

    liveText.requestAnalysis()

    let priorFrame = fsState.priorWindowedFrame
    fsState.finishAnimating()
    setWindowToolbar()
    // AppKit can complete the Space switch without running our exit animation.
    // Restore the normal playback frame, never the small card used at entry.
    if let priorFrame, window?.frame != priorFrame {
      window?.setFrame(priorFrame, display: true, animate: false)
    }
    fadeableViews.update()

    if Preference.bool(for: .blackOutMonitor) {
      removeBlackWindow()
    }

    if player.info.state == .paused {
      // When playback is paused the display link is stopped in order to avoid wasting energy on
      // needless processing. It must be running while transitioning from full screen mode. Now that
      // the transition has completed it can be stopped.
      videoView.displayIdle()
    }

    // Must not access mpv while it is asynchronously processing stop and quit commands.
    // See comments in windowWillExitFullScreen for details.
    guard player.info.state.active else { return }
    showUI()
    updateTimer()

    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    forceDraw("exited full screen mode")

    if Preference.bool(for: .pauseWhenLeavingFullScreen) && player.info.state == .playing {
      player.pause()
    }

    // restore ontop status
    if player.info.state == .playing {
      setWindowFloatingOnTop(isOntop, updateOnTopStatus: false)
    }

    resetCollectionBehavior()
    updateWindowParametersForMPV()

    player.events.emit(.windowFullscreenChanged, data: false)
    NotificationCenter.default.post(name: .yinaFullscreenChanged, object: nil, userInfo: ["enable": false])
    presentPendingPiPIfReady()
  }

  /// Called if the window failed to exit full screen mode.
  ///
  /// The AppKit [toggleFullScreen](https://developer.apple.com/documentation/appkit/nswindow/togglefullscreen(_:))
  /// method can fail. If that happens while transitioning out of full screen mode the `NWWindowDelegate` method
  /// [windowDidFailToExitFullScreen](https://developer.apple.com/documentation/appkit/nswindowdelegate/windowdidfailtoexitfullscreen(_:))
  /// is called. When this happens the changes made by `windowWillExitFullScreen` must be reverted.
  /// - Parameter window: The window that failed to exit to full screen mode.
  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    log("AppKit failed to exit full screen mode! Restoring full screen state", level: .error)
    guard case .animating(let toFullscreen, let priorWindowedFrame) = fsState,
            !toFullscreen else {
      // Must not occur! Represents an error in YINA or AppKit.
      log("Unable to restore full screen state: \(fsState)", level: .error)
      return
    }

    liveText.requestAnalysis()

    // Reset the full screen state to indicate entering full screen mode so that finishAnimating
    // will correctly set the state to  full screen mode.
    fsState = .animating(toFullscreen: true, priorWindowedFrame: priorWindowedFrame)
    fsState.finishAnimating()
    refreshNotchFullscreen()

    titleBarView.update(hasOSC: oscPosition == .top, inFullScreen: true)
    setWindowToolbar()
    fadeableViews.update()
    showUI()
    updateTimer()

    additionalInfoView.update()

    videoView.needsLayout = true
    videoView.layoutSubtreeIfNeeded()
    forceDraw("failed to exit full screen mode")
    if player.info.state.active {
      updateWindowParametersForMPV()
    }
    presentPendingPiPIfReady()
  }

  func toggleWindowFullScreen() {
    guard let window = self.window else { fatalError("make sure the window exists before animating") }

    switch fsState {
    case .windowed:
      log("Requesting AppKit enter full screen mode")
      window.toggleFullScreen(self)
    case .fullscreen:
      log("Requesting AppKit exit full screen mode")
      window.toggleFullScreen(self)
    case let .animating(toFullscreen, _):
      let enteringExiting = toFullscreen ? "entering" : "exiting"
      log("""
        AppKit is currently \(enteringExiting) full screen mode, \
        ignoring request to toggle full screen mode
        """)
    }
  }

  // MARK: - Window delegate: Size

  func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
    guard loaded, let window else { return frameSize }
    // disable resizing in interactive mode, little benefit but complicates the layout logic
    if interactiveMode.isActive {
      return window.frame.size
    }
    if !window.inLiveResize {
      liveText.clearAnalysis()
    }
    // AppKit applies the native aspect ratio and resize limits. Do not project
    // its proposal onto a different axis or resize the window a second time.
    return frameSize
  }

  func windowDidResize(_ notification: Notification) {
    guard loaded, let window else { return }
    if !window.inLiveResize {
      liveText.requestAnalysis()
    }

    // update control bar position
    if oscPosition == .floating && !isMiniaturizingOrMiniaturized {
      oscFloatingView.updatePosition()
    }

    player.events.emit(.windowResized, data: window.frame)
  }

  func windowWillStartLiveResize(_ notification: Notification) {
    videoView.videoLayer.inLiveResize = true
    liveText.clearAnalysis()
  }

  // resize framebuffer in videoView after resizing.
  func windowDidEndLiveResize(_ notification: Notification) {
    // Must not access mpv while it is asynchronously processing stop and quit commands.
    // See comments in windowWillExitFullScreen for details.
    guard player.info.state.active else { return }
    videoView.videoLayer.inLiveResize = false
    updateWindowParametersForMPV()
    liveText.requestAnalysis()
  }

  func windowDidChangeBackingProperties(_ notification: Notification) {
    if let oldScale = (notification.userInfo?[NSWindow.oldScaleFactorUserInfoKey] as? NSNumber)?.doubleValue,
      oldScale != Double(window!.backingScaleFactor) {
      videoView.videoLayer.contentsScale = window!.backingScaleFactor
    }
  }

  override func windowDidChangeScreen(_ notification: Notification) {
    guard let player = livePlayer else { return }
    super.windowDidChangeScreen(notification)
    refreshNotchFullscreen()
    if quickSettingsHost != nil { applyQuickSettingsMinimum() }

    player.events.emit(.windowScreenChanged)
  }

  // MARK: - Window delegate: Activeness status
  func windowDidMove(_ notification: Notification) {
    guard loaded, let window else { return }
    player.events.emit(.windowMoved, data: window.frame)
  }

  func windowDidBecomeKey(_ notification: Notification) {
    if let window = window as? MainWindow { window.notchFullscreen.reassertLevel(after: window) }
    window!.makeFirstResponder(window!)
    if Preference.bool(for: .pauseWhenInactive) && isPausedDueToInactive {
      player.resume()
      isPausedDueToInactive = false
    }
  }

  func windowDidResignKey(_ notification: Notification) {
    if let window = window as? MainWindow { window.notchFullscreen.yieldLevel(window) }
    // keyWindow is nil: The whole app is inactive
    // keyWindow is another MainWindow: Switched to another video window
    if NSApp.keyWindow == nil || NSApp.keyWindow?.windowController is MainWindowController {
      if Preference.bool(for: .pauseWhenInactive), player.info.state == .playing {
        player.pause()
        isPausedDueToInactive = true
      }
    }
  }

  override func windowDidBecomeMain(_ notification: Notification) {
    super.windowDidBecomeMain(notification)

    if fsState.isFullscreen && Preference.bool(for: .blackOutMonitor) {
      blackOutOtherMonitors()
    }
    player.events.emit(.windowMainStatusChanged, data: true)
  }

  override func windowDidResignMain(_ notification: Notification) {
    super.windowDidResignMain(notification)
    if Preference.bool(for: .blackOutMonitor) {
      removeBlackWindow()
    }
    player.events.emit(.windowMainStatusChanged, data: false)
  }

  func windowWillMiniaturize(_ notification: Notification) {
    finishWelcomePlayback()
    isMiniaturizingOrMiniaturized = true
    if Preference.bool(for: .pauseWhenMinimized), player.info.state == .playing {
      isPausedDueToMiniaturization = true
      player.pause()
    }
  }

  func windowDidMiniaturize(_ notification: Notification) {
    if Preference.bool(for: .togglePipByMinimizingWindow) && (!Preference.bool(for: .togglePipByMinimizingWindowForVideoOnly) ||  player.info.isAudio == .notAudio) && !isWindowMiniaturizedDueToPip {
      enterPIP()
    }
    player.events.emit(.windowMiniaturized)
  }

  func windowDidDeminiaturize(_ notification: Notification) {
    isMiniaturizingOrMiniaturized = false
    if Preference.bool(for: .pauseWhenMinimized) && isPausedDueToMiniaturization {
      player.resume()
      isPausedDueToMiniaturization = false
    }
    if Preference.bool(for: .togglePipByMinimizingWindow) && (!Preference.bool(for: .togglePipByMinimizingWindowForVideoOnly) ||  player.info.isAudio == .notAudio) && !isWindowMiniaturizedDueToPip {
      exitPIP()
    }
    player.events.emit(.windowDeminiaturized)
  }

  // MARK: - UI: Show / Hide

  func seekStateDidChange() {
    if player.playbackControls.button.showsActivity {
      destroyTimer()
      showUI()
    } else {
      updateTimer()
    }
  }

  @objc func hideUIAndCursor() {
    // don't hide UI when dragging control bar
    if player.playbackControls.button.showsActivity || quickSettingsHost != nil || oscFloatingView.isDragging { return }
    hideUI()
    NSCursor.setHiddenUntilMouseMoves(true)
  }

  func hideUI(force: Bool = false) {
    guard force || !player.playbackControls.button.showsActivity else { return }
    if quickSettingsHost != nil {
      guard force else { return }
      PlaybackSettingsWindowController.dismiss(for: player)
    }
    // Don't hide UI when in PIP
    guard pipStatus == .notInPIP || animationState == .hidden else {
      return
    }
    // Don't hide UI when auto hide control bar is disabled
    guard force || Preference.bool(for: .enableControlBarAutoHide) else { return }
    guard animationState != .hidden, animationState != .willHide else { return }

    let duration = PlaybackControlStyle.Visibility.disappearing.duration
    fadeableViews.setVisible(false, duration: duration) {
      finishClockTimer?.invalidate()
      player.refreshSyncUITimer()
      if oscPosition == .floating, PlaybackControlStyle.Visibility.usesBlur(duration: duration) {
        oscFloatingView.animateDissolveBlur(to: PlaybackControlStyle.Visibility.hiddenBlurRadius, duration: duration)
      } else {
        oscFloatingView.finishDissolveAppearance()
      }
    }
  }

  func showUI() {
    guard pipStatus == .notInPIP else { return }
    if player.disableUI { return }
    guard !liveText.isActive, !interactiveMode.isActive else { return }
    updateOSCExtendedDynamicRange()
    let previous = animationState
    let duration = PlaybackControlStyle.Visibility.appearing.duration
    fadeableViews.setVisible(true, duration: duration) {
      standardWindowButtons.forEach { $0.isEnabled = true }
      if oscPosition == .floating, PlaybackControlStyle.Visibility.usesBlur(duration: duration) {
        let start = previous == .hidden ? PlaybackControlStyle.Visibility.hiddenBlurRadius : nil
        if let start { oscFloatingView.prepareDissolveBlur(start) }
        oscFloatingView.animateDissolveBlur(to: 0, duration: duration, startingAt: start)
      } else {
        oscFloatingView.finishDissolveAppearance()
      }
      player.refreshSyncUITimer()
      if rightLabel.mode == .finish && player.effectivePaused {
        updatePlayTime(withDuration: true, andProgressBar: false)
      }
    } completion: { [weak self] in self?.oscFloatingView.finishDissolveAppearance() }
  }

  // MARK: - UI: Show / Hide Timer

  func updateTimer() {
    destroyTimer()
    createTimer()
  }

  private func destroyTimer() {
    // if timer exist, destroy first
    if hideControlTimer != nil {
      hideControlTimer!.invalidate()
      hideControlTimer = nil
    }
  }

  private func createTimer() {
    guard quickSettingsHost == nil, !player.playbackControls.button.showsActivity else { return }
    // create new timer
    let timeout = Preference.float(for: .controlBarAutoHideTimeout)
    hideControlTimer = Timer.scheduledTimer(timeInterval: TimeInterval(timeout), target: self, selector: #selector(self.hideUIAndCursor), userInfo: nil, repeats: false)
  }

  // MARK: - UI: Title

  @objc
  override func updateTitle() {
    if player.info.isNetworkResource {
      window?.representedURL = nil
      window?.title = player.getMediaTitle()
    } else {
      // Mounted volumes can disappear independently of playback. AppKit resolves a
      // represented URL again during fullscreen transitions, synchronously on main.
      let isMountedFile = player.info.currentURL?.path.hasPrefix("/Volumes/") == true
      window?.representedURL = isMountedFile ? nil : player.info.currentURL
      if let currentURL = player.info.currentURL {
        if !isMountedFile { window?.setTitleWithRepresentedFilename(currentURL.path) }
        let fileName = Preference.bool(for: .showExtensions)
          ? currentURL.lastPathComponent
          : currentURL.deletingPathExtension().lastPathComponent
        window?.title = fileName
      } else {
        window?.setTitleWithRepresentedFilename("")
      }
    }
    fadeableViews.update()
  }

  // MARK: - UI: Interactive mode

  /// This will either show & position, or hide, as appropriate, `thumbnailPeekView` and/or `timePreviewView`.
  private func refreshSeekTimeAndThumbnail(from event: NSEvent) {
    let isCoveredBySidebar = sidebars.isEventCoveringVisibleSidebar(event)
    if isMouseInSlider, !isCoveredBySidebar {
      updateTimePreviewAndThumbnail(event.locationInWindow)
    } else {
      thumbnailPeekView.isHidden = true
      timePreviewView.isHidden = true
    }
  }

  /// Determine if the thumbnail preview can be shown above the progress bar in the on screen controller..
  ///
  /// Normally the OSC's thumbnail preview is shown above the time preview. This is the preferred location. However the
  /// thumbnail preview extends beyond the frame of the OSC. If the OSC is near the top of the window this could result
  /// in the thumbnail extending outside of the window resulting in clipping. This method checks if there is room for the
  /// thumbnail to fully fit in the window. Otherwise the thumbnail must be displayed below the OSC's progress bar.
  /// - Parameters:
  ///   - timePreviewYPos: The y-coordinate of the time preview `TextField`.
  ///   - thumbnailHeight: The height of the thumbnail.
  /// - Returns: `true` if the thumbnail can be shown above the slider, `false` otherwise.
  private func canShowThumbnailAbove(timePreviewYPos: Double, thumbnailHeight: Double) -> Bool {
    guard oscPosition != .bottom else { return true }
    guard oscPosition != .top else { return false }
    // The layout preference for the on screen controller is set to the default floating layout.
    // Must insure the top of the thumbnail would be below the top of the window.
    let topOfThumbnail = timePreviewYPos + timePreviewView.frame.height + thumbnailHeight
    let windowContentHeight = window!.contentLayoutRect.height
    return topOfThumbnail <= windowContentHeight
  }

  // MARK: - UI: Window size / aspect

  private func setWindowAspectRatio(_ aspectRatio: NSSize) {
    guard let window else { return }
    guard aspectRatio.width > 0, aspectRatio.height > 0 else { return }
    window.aspectRatio = aspectRatio
    if quickSettingsHost != nil { applyQuickSettingsMinimum() }
  }

  /// Calculate the window frame from a parsed struct of mpv's `geometry` option.
  func windowFrameFromGeometry(newSize: NSSize? = nil, screen: NSScreen? = nil) -> NSRect? {
    guard let geometry = cachedGeometry ?? player.getGeometry(),
      let screenFrame = (screen ?? window?.screen)?.visibleFrame else { return nil }

    cachedGeometry = geometry
    var winFrame = window!.frame
    if let ns = newSize {
      winFrame.size.width = ns.width
      winFrame.size.height = ns.height
    }
    let winAspect = winFrame.size.aspect
    var widthOrHeightIsSet = false
    // w and h can't take effect at same time
    if let strw = geometry.w, strw != "0" {
      var w: CGFloat
      if strw.hasSuffix("%") {
        w = CGFloat(Double(String(strw.dropLast()))! * 0.01 * Double(screenFrame.width))
      } else {
        w = CGFloat(Int(strw)!)
      }
      w = max(AppData.mainWindowMinSize.width, w)
      winFrame.size.width = w
      winFrame.size.height = w / winAspect
      widthOrHeightIsSet = true
    } else if let strh = geometry.h, strh != "0" {
      var h: CGFloat
      if strh.hasSuffix("%") {
        h = CGFloat(Double(String(strh.dropLast()))! * 0.01 * Double(screenFrame.height))
      } else {
        h = CGFloat(Int(strh)!)
      }
      h = max(AppData.mainWindowMinSize.height, h)
      winFrame.size.height = h
      winFrame.size.width = h * winAspect
      widthOrHeightIsSet = true
    }
    // x, origin is window center
    if let strx = geometry.x, let xSign = geometry.xSign {
      let x: CGFloat
      if strx.hasSuffix("%") {
        x = CGFloat(Double(String(strx.dropLast()))! * 0.01 * Double(screenFrame.width)) - winFrame.width / 2
      } else {
        x = CGFloat(Int(strx)!)
      }
      winFrame.origin.x = xSign == "+" ? x : screenFrame.width - x
      // if xSign equals "-", need set right border as origin
      if (xSign == "-") {
        winFrame.origin.x -= winFrame.width
      }
    }
    // y
    if let stry = geometry.y, let ySign = geometry.ySign {
      let y: CGFloat
      if stry.hasSuffix("%") {
        y = CGFloat(Double(String(stry.dropLast()))! * 0.01 * Double(screenFrame.height)) - winFrame.height / 2
      } else {
        y = CGFloat(Int(stry)!)
      }
      winFrame.origin.y = ySign == "+" ? y : screenFrame.height - y
      if (ySign == "-") {
        winFrame.origin.y -= winFrame.height
      }
    }
    // if x and y are not specified
    if geometry.x == nil && geometry.y == nil && widthOrHeightIsSet {
      winFrame.origin.x = (screenFrame.width - winFrame.width) / 2
      winFrame.origin.y = (screenFrame.height - winFrame.height) / 2
    }
    // if the screen has offset
    winFrame.origin.x += screenFrame.origin.x
    winFrame.origin.y += screenFrame.origin.y

    return winFrame
  }

  /// Determine the screen to use for the window.
  /// - Parameter window: Window to determine the screen for.
  /// - Returns: Screen to use for the given window.
  private func determineScreenToUse(_ window: NSWindow) -> NSScreen {
    // If the window is currently showing on a screen, use this screen
    if window.isOnActiveSpace, let currentScreen = window.screen {
      NSScreen.log("Window is currently showing on screen", currentScreen, subsystem: subsystem)
      return currentScreen
    }
    guard let rectString = AppEnvironment.defaults.value(forKey: "MainWindowLastPosition") as? String else {
      let selected = window.selectDefaultScreen()
      NSScreen.log("MainWindowLastPosition not found, using default screen", selected,
                   subsystem: subsystem)
      return selected
    }
    let rect = NSRectFromString(rectString)
    guard let lastScreen = NSScreen.screens.first(where: { NSPointInRect(rect.origin, $0.frame) }) else {
      // The previous window origin is not on any screen. Could be an external screen is no longer
      // connected or the arrangement of the screens has changed.
      let selected = window.selectDefaultScreen()
      NSScreen.log("MainWindowLastPosition \(rect.origin) is not within any screens, using default screen",
                   selected, subsystem: subsystem)
      return selected
    }
    // Found a screen containing the previous window origin. Use that screen for the window.
    NSScreen.log("MainWindowLastPosition \(rect.origin) matched", lastScreen, subsystem: subsystem)
    return lastScreen
  }

  override func handleVideoSizeChange() {
    handleVideoSizeChange(keepWindowSize: false)
  }

  /// Fit the window while the decoder starts. Only the later, authoritative
  /// output geometry can release the startup hold or finish the initial resize.
  func prepareInitialVideoSize(_ size: NSSize) {
    guard shouldApplyInitialWindowSize, loaded, let window, window.isVisible,
          case .windowed = fsState, welcomePlayback == nil, !hasPendingPiPEntry,
          pipStatus == .notInPIP, rotation == 0, player.info.rotation == 0 else { return }
    let frame = videoWindowFrame(window, size: size, keepWindowSize: false)
    if window.frame != frame { window.setFrame(frame, display: true, animate: false) }
  }

  /** Set window size when info available, or video size changed. */
  func handleVideoSizeChange(keepWindowSize: Bool) {
    guard loaded, let window else { return }

    let (width, height) = player.videoSizeForDisplay
    displayedVideoSize = NSSize(width: width, height: height)
    refreshNotchFullscreen()

    // set aspect ratio
    let originalVideoSize = NSSize(width: width, height: height)
    setWindowAspectRatio(originalVideoSize)
    pip.aspectRatio = originalVideoSize

    let rect = videoWindowFrame(window, size: originalVideoSize, keepWindowSize: keepWindowSize)
    let initialSize = shouldApplyInitialWindowSize
    shouldApplyInitialWindowSize = false

    if let welcomePlayback, case .windowed = fsState {
      welcomePlayback.restoreFrame = rect
    } else if fsState.isFullscreen {
      log("In full screen mode, setting prior window frame")
      fsState.priorWindowedFrame = rect
    } else {
      log("Setting window frame to: \(rect)")
      if initialSize || player.disableWindowAnimation || Preference.bool(for: .disableAnimations) || !window.isVisible {
        if window.frame != rect { window.setFrame(rect, display: true, animate: false) }
      } else {
        // animated `setFrame` can be inaccurate!
        window.setFrame(rect, display: true, animate: true)
        window.setFrame(rect, display: true)
      }
      updateWindowParametersForMPV(withFrame: rect)
    }

    // generate thumbnails after video loaded if it's the first time
    if !isVideoLoaded {
      player.generateThumbnails()
      isVideoLoaded = true
    }

    // UI and slider
    updatePlayTime(withDuration: true, andProgressBar: true)
    if oscPosition == .floating {
      // The new image aspect can change without a window resize. Wait for
      // AppKit's pending geometry update before positioning the floating OSC.
      DispatchQueue.main.async { [weak self] in self?.oscFloatingView.updatePosition() }
    }
    player.events.emit(.windowSizeAdjusted, data: rect)
  }

  private func videoWindowFrame(_ window: NSWindow, size originalVideoSize: NSSize, keepWindowSize: Bool) -> NSRect {
    // The playback-restart event can arrive before the geometry reply.
    let isStarting = shouldApplyInitialWindowSize || player.info.justStartedFile
    let screen = isStarting ? determineScreenToUse(window) : window.selectDefaultScreen()
    let screenRect = screen.visibleFrame
    let screenSize = screenRect.size
    var rect: NSRect
    let needResizeWindow: Bool

    let frame = fsState.priorWindowedFrame ?? welcomePlayback?.restoreFrame ?? window.frame

    if isStarting {
      // Many settings can require the window to be resized/repositioned:
      // - Initial window size
      // - Initial window position
      // - Resize the window to fit video size
      // - Use physical resolution on Retina displays
      // - Direct use of the mpv geometry option
      let resizeTiming = Preference.enum(for: .resizeWindowTiming) as Preference.ResizeWindowTiming
      switch resizeTiming {
      case .always:
        needResizeWindow = true
      case .onlyWhenOpen:
        needResizeWindow = player.info.justOpenedFile || shouldApplyInitialWindowSize
      case .never:
        needResizeWindow = shouldApplyInitialWindowSize
      }
    } else {
      // video size changed during playback
      needResizeWindow = !keepWindowSize
    }

    if needResizeWindow {
      log("Need to resize window")
      // get videoSize on screen
      var videoSize = originalVideoSize
      if Preference.bool(for: .usePhysicalResolution) {
        videoSize = window.convertFromBacking(
          NSMakeRect(window.frame.origin.x, window.frame.origin.y, originalVideoSize.width, originalVideoSize.height)).size
        if videoSize != originalVideoSize {
          log("""
            Adjusted size from \(originalVideoSize) to \(videoSize) based on physical \
            resolution of display
            """)
        }
      }
      let resizePreference = Preference.enum(for: .resizeWindowOption) as Preference.ResizeWindowOption
      if isStarting {
        let sizeBefore = videoSize
        if resizePreference == .fitScreen {
          videoSize = videoSize.shrink(toSize: screenSize)
          if sizeBefore != videoSize {
            log("Resized window to \(videoSize) to fit in screen")
          }
        } else {
          let resizeRatio = resizePreference.ratio
          videoSize = videoSize.multiply(CGFloat(resizeRatio))
          if sizeBefore != videoSize {
            log("Resized window to \(resizeRatio)x video size \(videoSize)")
          }
        }
      }
      // check screen size
      videoSize = videoSize.satisfyMaxSizeWithSameAspectRatio(screenSize)
      // guard min size
      // must be slightly larger than the min size, or it will crash when the min size is auto saved as window frame size.
      videoSize = videoSize.satisfyMinSizeWithSameAspectRatio(AppData.mainWindowMinSize)
      if shouldApplyInitialWindowSize {
        // check if have geometry set (initial window position/size)
        if let wfg = windowFrameFromGeometry(newSize: videoSize, screen: screen) {
          rect = wfg
          log("Adjusted window frame based on geometry option: \(rect)")
        } else {
          rect = videoSize.centeredRect(in: screenRect)
          log("Centered window in screen: \(rect)")
        }
      } else if isStarting, resizePreference == .fitScreen {
        rect = screenRect.centeredResize(to: videoSize)
        log("Centered window in screen and resized: \(rect)")
      } else {
        rect = frame.centeredResize(to: videoSize)
        log("Resized window preserving centering: \(rect)")
      }
    } else if shouldApplyInitialWindowSize {
      rect = originalVideoSize.centeredRect(in: screenRect)
      log("Centered original sized window in screen: \(rect)")
    } else {
      // user is navigating in playlist. remain same window area.
      rect = frame.areaPreservingResized(newWidth: originalVideoSize.width, height: originalVideoSize.height)
      log("Adjusted height of window preserving area: \(rect)")
    }

    let rectBefore = rect
    rect = rect.constrain(in: screenRect)
    if rectBefore != rect {
      log("Constrained window frame to be in screen: \(rect)")
    }

    // Geometry options, saved sizes and screen constraints must not distort video.
    rect = rect.centeredResize(to: originalVideoSize.shrink(toSize: rect.size))
    return rect
  }

  func updateWindowParametersForMPV(withFrame frame: NSRect? = nil) {
    // The full-screen completion and recovery callbacks publish the final scale.
    if case .animating = fsState { return }
    guard let window else { return }
    if let videoWidth = player.info.videoWidth {
      let windowScale = Double((frame ?? window.frame).width) / Double(videoWidth)
      player.info.cachedWindowScale = windowScale
      player.mpv.setAsync(MPVOption.Window.windowScale, .double(windowScale), coalescing: true)
    }
  }

  func setWindowScale(_ scale: Double) {
    guard loaded, let window, fsState == .windowed else { return }
    let screenFrame = (window.screen ?? NSScreen.main!).visibleFrame
    let (videoWidth, videoHeight) = player.videoSizeForDisplay
    let newFrame: NSRect
    // calculate 1x size
    let useRetinaSize = Preference.bool(for: .usePhysicalResolution)
    let logicalFrame = NSRect(x: window.frame.origin.x,
                             y: window.frame.origin.y,
                             width: CGFloat(videoWidth),
                             height: CGFloat(videoHeight))
    var finalSize = (useRetinaSize ? window.convertFromBacking(logicalFrame) : logicalFrame).size
    // calculate scaled size
    let scalef = CGFloat(scale)
    finalSize.width *= scalef
    finalSize.height *= scalef
    // set size
    if finalSize.width > screenFrame.size.width || finalSize.height > screenFrame.size.height {
      // if final size is bigger than screen
      newFrame = window.frame.centeredResize(to: window.frame.size.shrink(toSize: screenFrame.size)).constrain(in: screenFrame)
    } else {
      // otherwise, resize the window normally
      newFrame = window.frame.centeredResize(to: finalSize.satisfyMinSizeWithSameAspectRatio(AppData.mainWindowMinSize)).constrain(in: screenFrame)
    }
    window.setFrame(newFrame, display: true, animate: true)
    MemoryUsage.shared.logUsage("after window scale changed (\(newFrame.width)x\(newFrame.height))")
  }

  // MARK: - UI: Others

  private func blackOutOtherMonitors() {
    screens = NSScreen.screens.filter { $0 != window?.screen }

    for window in blackWindows {
      window.orderOut(self)
    }
    blackWindows = []

    for screen in screens {
      var screenRect = screen.frame
      screenRect.origin = CGPoint(x: 0, y: 0)
      let blackWindow = NSWindow(contentRect: screenRect, styleMask: [], backing: .buffered, defer: false, screen: screen)
      blackWindow.backgroundColor = .black
      blackWindow.level = .yinaBlackScreen

      blackWindows.append(blackWindow)
      blackWindow.orderFront(self)
    }
  }

  private func removeBlackWindow() {
    for window in blackWindows {
      window.orderOut(self)
    }
    blackWindows = []
  }

  override func setWindowFloatingOnTop(_ onTop: Bool, updateOnTopStatus: Bool = true) {
    guard !fsState.isFullscreen else { return }
    super.setWindowFloatingOnTop(onTop, updateOnTopStatus: updateOnTopStatus)

    resetCollectionBehavior()
    // don't know why they will be disabled
    standardWindowButtons.forEach { $0.isEnabled = true }
  }

  func showSubChooseMenu(forView view: NSView, showLoadedSubs: Bool = false) {
    let activeSubs = player.info.trackList(.sub) + player.info.trackList(.secondSub)
    let menu = NSMenu()
    menu.autoenablesItems = false
    // loaded subtitles
    if showLoadedSubs {
      if player.info.subTracks.isEmpty {
        menu.addItem(withTitle: NSLocalizedString("subtrack.no_loaded", comment: "No subtitles loaded"), enabled: false)
      } else {
        menu.addItem(withTitle: NSLocalizedString("track.none", comment: "<None>"),
                     action: #selector(self.chosenSubFromMenu(_:)), target: self,
                     stateOn: player.info.sid == 0 ? true : false)

        for sub in player.info.subTracks {
          menu.addItem(withTitle: sub.readableTitle,
                       action: #selector(self.chosenSubFromMenu(_:)),
                       target: self,
                       obj: sub,
                       stateOn: sub.id == player.info.sid ? true : false)
        }
      }
      menu.addItem(NSMenuItem.separator())
    }
    // external subtitles
    let addMenuItem = { (sub: FileInfo) -> Void in
      let isActive = !showLoadedSubs && activeSubs.contains { $0.externalFilename == sub.path }
      menu.addItem(withTitle: "\(sub.filename).\(sub.ext)",
                   action: #selector(self.chosenSubFromMenu(_:)),
                   target: self,
                   obj: sub,
                   stateOn: isActive ? true : false)

    }
    if player.info.currentSubsInfo.isEmpty {
      menu.addItem(withTitle: NSLocalizedString("subtrack.no_external", comment: "No external subtitles found"),
                   enabled: false)
    } else {
      if let videoInfo = player.info.currentVideosInfo.first(where: { $0.url == player.info.currentURL }),
        !videoInfo.relatedSubs.isEmpty {
        videoInfo.relatedSubs.forEach(addMenuItem)
        menu.addItem(NSMenuItem.separator())
      }
      player.info.currentSubsInfo.sorted { (f1, f2) in
        return f1.filename.localizedStandardCompare(f2.filename) == .orderedAscending
      }.forEach(addMenuItem)
    }
    NSMenu.popUpContextMenu(menu, with: NSApp.currentEvent!, for: view)
  }

  @objc func chosenSubFromMenu(_ sender: NSMenuItem) {
    if let fileInfo = sender.representedObject as? FileInfo {
      player.loadExternalSubFile(fileInfo.url)
    } else if let sub = sender.representedObject as? MPVTrack {
      player.setTrack(sub.id, forType: .sub)
    } else {
      player.setTrack(0, forType: .sub)
    }
  }

  @objc func menuToggleLiveText(_ item: NSMenuItem) {
    Preference.set(!Preference.bool(for: .enableLiveText), for: .enableLiveText)
  }

  @objc private func showExtensionsDidChange() {
    guard !isRetired else { return }
    updateTitle()
  }

  // MARK: - Sync UI with playback

  func isUITimerNeeded() -> Bool {
    animationState == .shown || animationState == .willShow
  }

  private var finishClockTimer: Timer?

  override func updatePlayTime(withDuration duration: Bool, andProgressBar: Bool) {
    super.updatePlayTime(withDuration: duration, andProgressBar: andProgressBar)
    syncPIPPlaybackState()

    // While paused the playback timer sleeps. Wake only when the displayed
    // finish minute changes, which can be partway through a wall-clock minute.
    finishClockTimer?.invalidate()
    finishClockTimer = nil
    guard loaded, player.info.state.loaded, player.effectivePaused, isUITimerNeeded(),
          rightLabel.mode == .finish, let finish = rightLabel.finishDate else { return }
    let delay = 60 - finish.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60)
    finishClockTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
      guard let self, !self.isRetired, self.isUITimerNeeded(), self.player.info.state.loaded else { return }
      self.updatePlayTime(withDuration: true, andProgressBar: false)
    }
  }

  func updatePlaybackAccessories(paused: Bool) {
    if rightLabel?.mode == .finish { updatePlayTime(withDuration: true, andProgressBar: false) }
    if paused {
      speedValueIndex = AppData.availableSpeedValues.count / 2
    }
    syncPIPPlaybackState()
  }

  /// Configure the OSC arrow buttons based on YINA's `Use left/right button for` setting.
  ///
  /// For most settings the button is configured to be a
  /// [momentaryPushIn](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/momentarypushin)
  /// button. However if the button is set to control playback speed the button is configured to be a
  /// [multiLevelAccelerator](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/multilevelaccelerator)
  /// button. This allows the user to control the speed using pressure when using devices that support pressure sensitivity.
  func updateArrowButtons() {
    if oscPosition == .floating {
      let config = NSImage.SymbolConfiguration(pointSize: 27, weight: .semibold)
      if arrowBtnFunction == .playlist {
        leftArrowButton.image = .sf("backward.end.fill", withConfiguration: config)
        rightArrowButton.image = .sf("forward.end.fill", withConfiguration: config)
      } else {
        leftArrowButton.image = .sf("backward.fill", withConfiguration: config)
        rightArrowButton.image = .sf("forward.fill", withConfiguration: config)
      }
    } else if arrowBtnFunction == .playlist {
      leftArrowButton.image = #imageLiteral(resourceName: "nextl")
      rightArrowButton.image = #imageLiteral(resourceName: "nextr")
    } else {
      leftArrowButton.image = #imageLiteral(resourceName: "speedl")
      rightArrowButton.image = #imageLiteral(resourceName: "speed")
    }
    dockedOSCState.leftImage = leftArrowButton.image
    dockedOSCState.rightImage = rightArrowButton.image
    dockedOSCState.usesPressure = arrowBtnFunction == .speed
    if arrowBtnFunction == .speed {
      leftArrowButton.setButtonType(.multiLevelAccelerator)
      rightArrowButton.setButtonType(.multiLevelAccelerator)
    } else {
      leftArrowButton.setButtonType(.momentaryPushIn)
      rightArrowButton.setButtonType(.momentaryPushIn)
    }
  }

  override func updateVolume() {
    guard loaded else { return }
    super.updateVolume()
    dockedOSCState.volume = min(max(player.info.volume, dockedOSCState.volumeRange.lowerBound), dockedOSCState.volumeRange.upperBound)
    dockedOSCState.muted = player.info.isMuted
  }

  // MARK: - IBActions

  override func playButtonAction() {
    super.playButtonAction()
    if player.info.state == .paused {
      // speed is already reset by playerCore
      speedValueIndex = AppData.availableSpeedValues.count / 2
      // set speed to 0 if is fastforwarding
      if isFastforwarding {
        player.setSpeed(1)
        isFastforwarding = false
      }
    }
  }

  /// User has triggered the left button in the OSC.
  ///
  /// The behavior of the button depends upon the `Use left/right button for` setting found in the
  /// `On Screen Controller` section on the `UI` tab of YINA's settings. For most settings the button is configured to be a
  /// [momentaryPushIn](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/momentarypushin)
  /// button. However if the button is set to control playback speed the button is configured to be a
  /// [multiLevelAccelerator](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/multilevelaccelerator)
  /// button. This allows the user to control the speed using pressure when using devices that support pressure sensitivity.
  /// - Parameter sender: The button invoking this action.
  @IBAction func leftButtonAction(_ sender: NSButton) {
    switch arrowBtnFunction {
    case .playlist, .seek:
      arrowButtonAction(left: true)
    case .speed:
      let speeds = AppData.availableSpeedValues.count
      // If fast forwarding change speed to 1x
      if speedValueIndex > speeds / 2 {
        speedValueIndex = speeds / 2
      }

      if sender.intValue == 0 { // Released
        if maxPressure == 1 &&
          (speedValueIndex < speeds / 2 - 1 ||
          Date().timeIntervalSince(lastClick) < minimumPressDuration) { // Single click ended, 2x speed
          speedValueIndex = oldIndex - 1
        } else { // Force Touch or long press ended
          speedValueIndex = speeds / 2
        }
        maxPressure = 0
      } else {
        if sender.intValue == 1 && maxPressure == 0 { // First press
          oldIndex = speedValueIndex
          speedValueIndex -= 1
          lastClick = Date()
        } else { // Force Touch
          speedValueIndex = max(oldIndex - Int(sender.intValue), 0)
        }
        maxPressure = max(maxPressure, sender.intValue)
      }
      arrowButtonAction(left: true)
    }
  }

  /// User has triggered the right button in the OSC.
  ///
  /// The behavior of the button depends upon the `Use left/right button for` setting found in the
  /// `On Screen Controller` section on the `UI` tab of YINA's settings. For most settings the button is configured to be a
  /// [momentaryPushIn](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/momentarypushin)
  /// button. However if the button is set to control playback speed the button is configured to be a
  /// [multiLevelAccelerator](https://developer.apple.com/documentation/appkit/nsbutton/buttontype/multilevelaccelerator)
  /// button. This allows the user to control the speed using pressure when using devices that support pressure sensitivity.
  /// - Parameter sender: The button invoking this action.
  @IBAction func rightButtonAction(_ sender: NSButton) {
    switch arrowBtnFunction {
    case .playlist, .seek:
      arrowButtonAction(left: false)
    case .speed:
      let speeds = AppData.availableSpeedValues.count
      // If rewinding change speed to 1x
      if speedValueIndex < speeds / 2 {
        speedValueIndex = speeds / 2
      }

      if sender.intValue == 0 { // Released
        if maxPressure == 1 &&
          (speedValueIndex > speeds / 2 + 1 ||
          Date().timeIntervalSince(lastClick) < minimumPressDuration) { // Single click ended
          speedValueIndex = oldIndex + 1
        } else { // Force Touch or long press ended
          speedValueIndex = speeds / 2
        }
        maxPressure = 0
      } else {
        if sender.intValue == 1 && maxPressure == 0 { // First press
          oldIndex = speedValueIndex
          speedValueIndex += 1
          lastClick = Date()
        } else { // Force Touch
          speedValueIndex = min(oldIndex + Int(sender.intValue), speeds - 1)
        }
        maxPressure = max(maxPressure, sender.intValue)
      }
      arrowButtonAction(left: false)
    }
  }

  /** handle action of both left and right arrow button */
  func arrowButtonAction(left: Bool) {
    switch arrowBtnFunction {
    case .speed:
      isFastforwarding = true
      let speedValue = AppData.availableSpeedValues[speedValueIndex]
      player.setSpeed(speedValue)
      // if is paused
      if player.info.state == .paused {
        player.resume()
      }

    case .playlist:
      player.navigateInPlaylist(nextMedia: !left)

    case .seek:
      player.seek(relativeSecond: left ? -10 : 10, option: .relative)

    }
  }

  func updateSpeedLabel(speed: Double) {
    if rightLabel?.mode == .finish { updatePlayTime(withDuration: true, andProgressBar: false) }
    if (speed == 1) {
      oscSpeedLabelLeft.isHidden = true
      oscSpeedLabelRight.isHidden = true
    } else if speed < 1 {
      oscSpeedLabelLeft.isHidden = false
      oscSpeedLabelRight.isHidden = true
      oscSpeedLabelLeft.stringValue = String(format: "%.2fx", speed)
    } else if speed > 1 {
      oscSpeedLabelLeft.isHidden = true
      oscSpeedLabelRight.isHidden = false
      let fmt = NumberFormatter()
      fmt.numberStyle = .decimal
      fmt.maximumSignificantDigits = 3
      oscSpeedLabelRight.stringValue = fmt.string(for: speed)! + "x"
    }
  }

  @objc func ontopButtonAction(_ sender: NSButton) {
    setWindowFloatingOnTop(!isOntop)
  }

  /** When slider changes */
  @IBAction override func playSliderChanges(_ sender: NSSlider) {
    // guard let event = NSApp.currentEvent else { return }
    guard player.info.state.active, player.info.state != .loading else { return }
    super.playSliderChanges(sender)

    updateTimePreview(sender.doubleValue / sender.maxValue)
  }

  @objc func toolBarButtonAction(_ sender: NSButton) {
    guard let buttonType = Preference.ToolBarButton(rawValue: sender.tag) else { return }
    performToolbarButtonAction(buttonType, anchor: sender)
  }

  private func performToolbarButtonAction(_ buttonType: Preference.ToolBarButton, anchor: NSView) {
    switch buttonType {
    case .fullScreen:
      toggleWindowFullScreen()
    case .pip:
      togglePIP()
    case .settings:
      sidebars.show(sidebar: .settings)
    case .subTrack:
      showSubChooseMenu(forView: anchor, showLoadedSubs: true)
    case .screenshot:
      player.screenshot()
    case .plugins:
      guard IINA_ENABLE_PLUGIN_SYSTEM else { return }
      sidebars.show(sidebar: .plugins)
    case .liveText:
      Preference.set(!Preference.bool(for: .enableLiveText), for: .enableLiveText)
    case .volume:
      break
    }
  }

  override func handleYINACommand(_ cmd: YINACommand) {
    super.handleYINACommand(cmd)
    switch cmd {
    case .liveText:
      menuToggleLiveText(.dummy)
    default:
      break
    }
  }

  // MARK: - Time Preveiew & Thumbnail

  private var swiftUITimelineFrameInWindow: NSRect?
  private var dockedVolumeFrameInWindow: NSRect?

  private func dockedVolumeHover(_ frame: CGRect?) {
    guard let host = dockedOSCTransport, let frame else { dockedVolumeFrameInWindow = nil; return }
    let local = NSRect(x: frame.minX, y: host.isFlipped ? frame.minY : host.bounds.height - frame.maxY,
                       width: frame.width, height: frame.height)
    dockedVolumeFrameInWindow = host.convert(local, to: nil)
  }

  private func swiftUITimelineHover(_ point: CGPoint?, frame: CGRect) {
    guard let host: NSView = oscPosition == .floating ? floatingOSCTransport : dockedOSCTransport else { return }
    let local = NSRect(x: frame.minX, y: host.isFlipped ? frame.minY : host.bounds.height - frame.maxY,
                       width: frame.width, height: frame.height)
    let windowFrame = host.convert(local, to: nil)
    swiftUITimelineFrameInWindow = windowFrame
    guard let point else {
      isMouseInSlider = false
      thumbnailPeekView.isHidden = true
      timePreviewView.isHidden = true
      return
    }
    isMouseInSlider = true
    let localPoint = NSPoint(x: local.minX + point.x,
                             y: host.isFlipped ? local.minY + point.y : local.maxY - point.y)
    updateTimePreviewAndThumbnail(host.convert(localPoint, to: nil))
  }

  private var timelineFrameInWindow: NSRect {
    if let frame = swiftUITimelineFrameInWindow { return frame }
    return playSlider.convert(playSlider.bounds, to: nil)
  }

  /** Display time label when mouse over slider */
  private func updateTimePreviewAndThumbnail(_ posInWindow: NSPoint) {
    guard let duration = player.info.videoDuration?.second, duration.isFinite, duration > 0 else {
      thumbnailPeekView.isHidden = true
      timePreviewView.isHidden = true
      return
    }

    let sliderFrameInWindow = timelineFrameInWindow
    let fraction: Double
    if swiftUITimelineFrameInWindow != nil {
      fraction = OSCTimelineGeometry.fraction(at: posInWindow.x - sliderFrameInWindow.minX,
                                             width: sliderFrameInWindow.width, knobWidth: oscTimeline.knobSize.width)
    } else {
      let mouseXPos = playSlider.convert(posInWindow, from: nil).x
      let bar = playSlider.sliderCell.barRect(flipped: playSlider.isFlipped)
      let knob = playSlider.sliderCell.knobRect(flipped: playSlider.isFlipped)
      fraction = OSCTimelineGeometry.fraction(at: mouseXPos - bar.minX, width: bar.width, knobWidth: knob.width)
    }

    timePreviewView.isHidden = false
    updateTimePreview(fraction)
    let seconds = OSCTimelineGeometry.previewSeconds(fraction: fraction, duration: duration,
                                                     frameRate: player.info.currentTrack(.video)?.demuxFps)

#if IINA_ENABLE_METAL_RENDERER
    let canPreview = Preference.bool(for: .enableThumbnailPreview) && !player.info.isNetworkResource
#else
    let canPreview = player.info.thumbnailsReady && player.info.getThumbnail(forSecond: seconds) != nil
#endif
    if canPreview {
#if !IINA_ENABLE_METAL_RENDERER
      if let image = player.info.getThumbnail(forSecond: seconds)?.image {
        thumbnailPeekView.setImage(image, rotation: rotation, hdrEnabled: player.info.hdrEnabled && !ProcessInfo.processInfo.isLowPowerModeEnabled)
        thumbnailPeekView.isHidden = false
      }
#endif

      // In some formats (like most of Japanese TV video formats), display aspect ratios (DAR) are different from the
      // sample aspect ratio (SAR). A typical configuration is SAR 1440x1080i (4:3) w/ DAR 1920x1080 (16:9). We use video
      // display size to consider pixel formats as well as rotation from metadata properly display the thumbnail.
      let (videoWidth, videoHeight) = player.videoSizeForDisplay
      let displayAspectRatio = CGFloat(videoWidth) / CGFloat(videoHeight)

      let width = CGFloat(AppEnvironment.defaults.integer(forKey: "thumbnailWidth"))
      let height = round(width / displayAspectRatio)
      let showAbove = canShowThumbnailAbove(timePreviewYPos: timePreviewView.frame.origin.y, thumbnailHeight: height)
      let yPos = if showAbove {
        max(sliderFrameInWindow.maxY, timePreviewView.frame.maxY) + 5
      } else {
        min(sliderFrameInWindow.minY, timePreviewView.frame.minY) - height - 5
      }
      thumbnailPeekView.frame.size = NSSize(width: width, height: height)
      thumbnailPeekView.frame.origin = NSPoint(x: round(posInWindow.x - thumbnailPeekView.frame.width / 2), y: yPos)
#if IINA_ENABLE_METAL_RENDERER
      thumbnailPeekView.renderPreview(player: player, seconds: seconds)
#endif
    } else {
      thumbnailPeekView.isHidden = true
    }
  }

  private func updateTimePreview(_ fraction: Double) {
    guard let duration = player.info.videoDuration else { return }
    let time = duration * fraction
    timePreviewView.update(time: time.stringRepresentation)
    timePreviewView.layoutSubtreeIfNeeded()
    let previewSize = timePreviewView.fittingSize

    let sliderFrame = timelineFrameInWindow
    let timeLabelYPos: CGFloat
    if oscPosition == .floating {
      timeLabelYPos = sliderFrame.minY - previewSize.height - 5
    } else if oscPosition == .top {
      timeLabelYPos = sliderFrame.origin.y - previewSize.height - 5
    } else {
      timeLabelYPos = sliderFrame.maxY + 5
    }
    let targetFrame = NSRect(
      x: round(sliderFrame.origin.x + sliderFrame.size.width * fraction - previewSize.width / 2),
      y: timeLabelYPos,
      width: previewSize.width,
      height: previewSize.height)
    timePreviewView.setPreviewFrame(targetFrame)
  }


  // MARK: - Utility

  private func resetCollectionBehavior() {
    guard !fsState.isFullscreen else { return }
    window?.collectionBehavior = [.managed, .fullScreenPrimary]
  }

}

// MARK: - Picture in Picture

extension MainWindowController: PIPViewControllerDelegate {

  /// The system PiP window owns transport controls. Keep the original host
  /// free of a stale OSC, especially when it remains in its full screen Space.
  private func hideMainWindowControlsForPiP() {
    destroyTimer()
    fadeableViews.hideImmediately()
    oscFloatingView.finishDissolveAppearance()
    player.refreshSyncUITimer()
  }

  private func startPiPSubtitleSession() {
    pipSubtitleGeneration &+= 1
    pipSubtitleSessionActive = true
    cancelPiPSubtitleRestoreRetry()
    pipSubtitleRestoreAttempts = 0
    pipSubtitleHostWindow = nil
    pipSubtitlePanel?.detach()
    let names: [Notification.Name] = [
      .yinaSubtitleTextChanged, .yinaSIDChanged, .yinaSubVisibilityChanged, .yinaSubScaleChanged,
      .yinaFileLoaded, .yinaPlayerStopped, .yinaPlayerShutdown, SubtitleGaramond.didLoad
    ]
    for name in names {
      pipSubtitleObservers.append(NotificationCenter.default.addObserver(forName: name,
        object: player, queue: .main) { [weak self] _ in self?.refreshPiPSubtitlePanel() })
    }
    let preferences = Preference.Observer()
    preferences.addAll([.subTextFont, .subTextSize, .subTextColorString,
                        .subBorderSize, .subBorderColorString, .subShadowSize,
                        .subShadowColorString, .subBlur, .subBold, .subItalic,
                        .subSpacing, .subBorderStyle, .subAlignX, .subMarginX]) { [weak self] _ in
      DispatchQueue.main.async { self?.refreshPiPSubtitlePanel() }
    }
    pipSubtitlePreferences = preferences
    reconcilePiPSubtitlePresentation()
  }

  private func stopPiPSubtitleSession() {
    guard pipSubtitleSessionActive else { return }
    pipSubtitleSessionActive = false
    pipSubtitleGeneration &+= 1
    cancelPiPSubtitleRestoreRetry()
    pipSubtitleRestoreAttempts = 0
    pipSubtitleObservers.forEach(NotificationCenter.default.removeObserver)
    pipSubtitleObservers.removeAll()
    pipSubtitlePreferences = nil
    pipSubtitleHostWindow = nil
    pipSubtitlePanel?.detach()
    pipSubtitlePanel = nil
    pipSubtitleDesired = PiPSubtitleSuppression()
    reconcilePiPSubtitlePresentation()
  }

  /// Called when the system PiP controller obtains or releases its actual
  /// host window. PiP can present asynchronously on some macOS versions.
  func revealPiPBackdropIfDetached() {
    guard pipStatus == .inPIP, let source = window, let host = videoView.window,
          host !== source, !pipPlaceholderState.isVisible else { return }
    if let session = pipTransition.sessionID { didAttachPiP(session) }
#if DEBUG
    pipTransitionTrace?.sample("before-backdrop-reveal")
#endif
    setPiPPlaceholderVisible(true)
#if DEBUG
    pipTransitionTrace?.sample("after-backdrop-reveal")
#endif
  }

  private func didAttachPiP(_ session: UInt64) {
    // The controller can obtain its host before AppKit moves the video view.
    guard let source = window, let host = videoView.window, host !== source,
          pipTransition.attached(session) else { return }
    // Let AppKit finish its attachment callback before asking it to dismiss.
    DispatchQueue.main.async { [weak self] in
      guard let self, let restore = self.pipTransition.takePendingExit(session) else { return }
      self.exitPIP(restoringWindow: restore)
    }
  }

  func pipHostWindowDidChange(_ window: NSWindow?, from controller: VideoPIPViewController) {
    guard isCurrentPiPController(controller), pipStatus == .inPIP else { return }
#if DEBUG
    pipTransitionTrace?.sample("pip-host-change")
#endif
    if let window, window !== self.window {
      didAttachPiP(controller.sessionID)
      revealPiPBackdropIfDetached()
    }
    pipSubtitleHostWindow = window
    refreshPiPSubtitlePanel()
  }

  func pipRequestRedraw(_ reason: String, from controller: VideoPIPViewController) {
    guard isCurrentPiPController(controller) else { return }
    forceDraw(reason)
  }

  func pipHostGeometryChanged(from controller: VideoPIPViewController) {
    guard isCurrentPiPController(controller), pipStatus == .inPIP else { return }
    refreshPiPSubtitlePanel()
  }

  private func plainPiPSubtitle(_ track: MPVTrack?) -> Bool {
    guard let track, !track.isImageSub, let codec = track.codec?.lowercased() else { return false }
    // Box and blur rendering cannot be reproduced by the external AppKit text
    // surface without changing the user's chosen appearance.
    guard (Preference.enum(for: .subBorderStyle) as Preference.SubBorderStyle) == .outlineAndShadow,
          Preference.float(for: .subBlur) == 0 else { return false }
    return ["subrip", "srt", "text", "webvtt", "mov_text"].contains(codec)
  }

  private func refreshPiPSubtitlePanel() {
    guard !isRetired, pipStatus == .inPIP, player.info.state.loaded,
          let host = pipSubtitleHostWindow else {
      pipSubtitlePanel?.detach()
      pipSubtitleDesired = PiPSubtitleSuppression()
      reconcilePiPSubtitlePresentation()
      return
    }
    let info = player.info
    let primary = info.isSubVisible && (info.sid ?? 0) > 0 &&
      plainPiPSubtitle(info.currentTrack(.sub))
    let secondary = info.isSecondSubVisible && (info.secondSid ?? 0) > 0 &&
      plainPiPSubtitle(info.currentTrack(.secondSub))
    let desired = PiPSubtitleSuppression(primary: primary, secondary: secondary)
    guard desired.any else {
      pipSubtitlePanel?.detach()
      pipSubtitleDesired = PiPSubtitleSuppression()
      reconcilePiPSubtitlePresentation()
      return
    }
    let panel = pipSubtitlePanel ?? PiPSubtitlePanel()
    pipSubtitlePanel = panel
    guard panel.attach(to: host, primaryText: player.subtitleText,
                       secondaryText: player.secondarySubtitleText,
                       primaryScale: player.info.subScale, secondaryScale: player.info.secondarySubScale,
                       showPrimary: primary, showSecondary: secondary) else {
      pipSubtitleDesired = PiPSubtitleSuppression()
      reconcilePiPSubtitlePresentation()
      return
    }
    pipSubtitleDesired = desired
    if !pipSubtitleRequestInFlight && pipSubtitleAppliedKnown && pipSubtitleApplied == desired { panel.reveal() }
    else { panel.conceal() }
    reconcilePiPSubtitlePresentation()
  }

  private func reconcilePiPSubtitlePresentation() {
    guard !isRetired, !pipSubtitleRequestInFlight else { return }
    if pipSubtitleRestoreRetry != nil {
      if pipSubtitleDesired.any {
        cancelPiPSubtitleRestoreRetry()
        pipSubtitleRestoreAttempts = 0
      } else { return }
    }
    if !pipSubtitleDesired.any && !pipSubtitleAppliedKnown &&
       pipSubtitleRestoreAttempts >= 3 && !pipSubtitleRestoreRetryReady { return }
    guard !pipSubtitleAppliedKnown || pipSubtitleDesired != pipSubtitleApplied else {
      if pipSubtitleDesired.any { pipSubtitlePanel?.reveal() }
      return
    }
    pipSubtitleRequestInFlight = true
    pipSubtitleRestoreRetryReady = false
    let requested = pipSubtitleDesired
    let generation = pipSubtitleGeneration
    player.mpv.setSubtitlePresentationSuppressed(primary: requested.primary,
                                                  secondary: requested.secondary) { [weak self] success in
      guard let self, !self.isRetired else { return }
      self.pipSubtitleRequestInFlight = false
      self.pipSubtitleApplied = requested
      self.pipSubtitleAppliedKnown = success
      if !success && generation == self.pipSubtitleGeneration && requested.any {
        self.pipSubtitleDesired = PiPSubtitleSuppression()
        self.pipSubtitlePanel?.detach()
      }
      if !success && !requested.any && !self.pipSubtitleDesired.any {
        self.schedulePiPSubtitleRestoreRetry()
      } else if !self.pipSubtitleAppliedKnown || self.pipSubtitleDesired != self.pipSubtitleApplied {
        self.reconcilePiPSubtitlePresentation()
      } else if success && requested.any {
        // A confirmed write can serve a new PiP session with the same desired
        // visibility after rapid close/reopen; its host panel is the current one.
        self.pipSubtitlePanel?.reveal()
      }
    }
  }

  private func cancelPiPSubtitleRestoreRetry() {
    pipSubtitleRestoreRetry?.cancel()
    pipSubtitleRestoreRetry = nil
    pipSubtitleRestoreRetryID &+= 1
    pipSubtitleRestoreRetryReady = false
  }

  private func schedulePiPSubtitleRestoreRetry() {
    guard pipSubtitleRestoreAttempts < 3, pipSubtitleRestoreRetry == nil else { return }
    let delays: [TimeInterval] = [0.1, 0.3, 0.9]
    let delay = delays[pipSubtitleRestoreAttempts]
    pipSubtitleRestoreAttempts += 1
    pipSubtitleRestoreRetryID &+= 1
    let retryID = pipSubtitleRestoreRetryID
    let generation = pipSubtitleGeneration
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.pipSubtitleRestoreRetryID == retryID else { return }
      self.pipSubtitleRestoreRetry = nil
      guard self.pipSubtitleGeneration == generation, !self.pipSubtitleDesired.any else { return }
      self.pipSubtitleRestoreRetryReady = true
      self.reconcilePiPSubtitlePresentation()
    }
    pipSubtitleRestoreRetry = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func activeSpaceDidChange() {
    guard let player = livePlayer, loaded, case .fullscreen = fsState, let window, window.isVisible else { return }
    let onActiveSpace = window.isOnActiveSpace
    guard onActiveSpace != wasFullscreenOnActiveSpace else { return }
    wasFullscreenOnActiveSpace = onActiveSpace

    if onActiveSpace {
      if pipOpenedBySpaceChange { exitPIP() }
      return
    }
    let info = player.info
    guard info.state == .playing, !info.pausedForCache, !player.isPreparingMedia,
          let track = info.currentTrack(.video), !track.isAlbumart,
          pipStatus == .notInPIP, !hasPendingPiPEntry else { return }
    enterPIP(forSpaceChange: true)
  }

  func togglePIP() {
    if hasPendingPiPEntry { cancelPendingPiPEntry() }
    else if pipStatus == .inPIP { exitPIP() }
    else { enterPIP() }
  }

  func enterPIP() {
    enterPIP(forSpaceChange: false)
  }

  private func enterPIP(forSpaceChange: Bool) {
    finishWelcomePlayback()
    PlaybackSettingsWindowController.dismiss(for: player)
    if pipStatus == .intermediate {
      pipTransition.waitForVideo()
      return
    }
    guard pipStatus == .notInPIP else { return }
    if case .animating = fsState {
      pipTransition.waitForVideo()
      return
    }
    guard !player.isPreparingMedia, player.info.state.loaded, window != nil else {
      pipTransition.waitForVideo()
      return
    }
    guard let session = pipTransition.beginEntry() else { return }
    pipOpenedBySpaceChange = forSpaceChange
    // Give each native presentation its own identity. Delayed callbacks from a
    // prior controller cannot close or reattach the new session's video view.
    _ = makePiPController(session: session)
    pendingShow = false
#if DEBUG
    pipTransitionTrace?.finish()
    let trace = PiPTransitionTrace(source: window, video: videoView,
      overlayVisible: { [weak self] in self?.pipPlaceholderState.isVisible ?? false })
    pipTransitionTrace = trace
    var stateQueryPending = false
    trace.onSample = { [weak self, weak trace] in
      guard let self, let trace, trace.isActive, !stateQueryPending,
            self.player.info.state.active else { return }
      stateQueryPending = true
      trace.record("mpv-query-begin")
      self.player.mpv.asyncClient.get(["pause", "paused-for-cache", "core-idle",
        "time-pos", "demuxer-cache-duration", "cache-buffering-state", "avsync",
        "frame-drop-count", "decoder-frame-drop-count"], strings: true) { values in
        stateQueryPending = false
        trace.record("mpv-query-reply", values.keys.sorted().map {
          "\($0)=\(values[$0]!)"
        }.joined(separator: " "))
      }
    }
#if IINA_ENABLE_METAL_RENDERER
    videoView.videoLayer.pipTrace = trace
#endif
    trace.onFinish = { [weak self] in
      self?.pipTransitionTrace = nil
#if IINA_ENABLE_METAL_RENDERER
      self?.videoView.videoLayer.pipTrace = nil
#endif
    }
    trace.record("subtitle-dissolve-begin")
#endif
    player.finishSubtitleDissolve()
#if DEBUG
    trace.record("subtitle-session-begin")
#endif
    startPiPSubtitleSession()
#if DEBUG
    trace.record("live-text-clear-begin")
#endif
    liveText.clearAnalysis()
#if DEBUG
    trace.record("controls-hide-begin")
#endif
    hideMainWindowControlsForPiP()
#if DEBUG
    pipTransitionTrace?.sample("controls-hidden")
#endif

    pipVideo = NSViewController()
    pipVideo.view = videoView
    pip.playing = player.info.state == .playing
    pip.title = window?.title

#if DEBUG
    pipTransitionTrace?.sample("before-system-present")
#endif
    pip.presentAsPicture(inPicture: pipVideo)
#if DEBUG
    pipTransitionTrace?.sample("after-system-present")
#endif
    // Presentation can return before AppKit reparents the video. The window
    // move callback reveals the inexpensive placeholder only after detachment.
    revealPiPBackdropIfDetached()
    syncPIPPlaybackState()

    if let window = self.window {
      // Keep the original full screen window in its Space. Closing PiP can then
      // return the video to that same window without destroying the Space.
      let plan = PiPEntryPlan.make(
        isFullscreen: fsState.isFullscreen || window.styleMask.contains(.fullScreen),
        isMiniaturized: window.isMiniaturized,
        preferredAction: Preference.enum(for: .windowBehaviorWhenPip),
        pausePreference: !forSpaceChange && Preference.bool(for: .pauseWhenPip))
      switch plan.windowAction {
      case .doNothing:
        break
      case .hide:
        isWindowHidden = true
        window.orderOut(self)
      case .minimize:
        isWindowMiniaturizedDueToPip = true
        window.miniaturize(self)
      }
      if plan.pausePlayback {
        player.pause()
      }
    }

    player.events.emit(.pipChanged, data: true)
    NotificationCenter.default.post(name: .yinaPIPStatusChanged, object: self, userInfo: ["enable": true])
  }

  func exitPIP(restoringWindow: Bool = true) {
    guard pipStatus == .inPIP else { return }
    if pipTransition.deferExitUntilAttached(restoringWindow: restoringWindow) {
#if DEBUG
      pipTransitionTrace?.record("exit-deferred-until-attachment")
#endif
      return
    }
    prepareForPIPClosure(pip, restoringWindow: restoringWindow)
    // Prod Swift to pick the dismiss(_ viewController: NSViewController)
    // overload over dismiss(_ sender: Any?). A change in the way implicitly
    // unwrapped optionals are handled in Swift means that the wrong method
    // is chosen in this case. See https://bugs.swift.org/browse/SR-8956.
    pip.dismiss(pipVideo!)
  }

  func doneExitingPIP(_ controller: PIPViewController) {
    guard isCurrentPiPController(controller),
          let session = pipTransition.sessionID,
          let isRestoringWindow = pipTransition.completeExit(session) else { return }
    pipOpenedBySpaceChange = false
    controller.delegate = nil
    stopPiPSubtitleSession()
    restoreSourceWindowAfterPiP(restoringWindow: isRestoringWindow)

    addVideoViewToWindow()
    pipController = nil
    pipVideo = nil
    oscFloatingView.updatePosition()

    // Similarly, we need to run a redraw here as well. We check to make sure we are paused, because
    // this causes a janky animation in either case but as it's not necessary while the video is
    // playing and significantly more noticeable, we only redraw if we are paused. The forceDraw
    // method checks to make sure drawing is required.
    forceDraw("exiting PiP")

    updateTimer()

    isWindowMiniaturizedDueToPip = false
    liveText.requestAnalysis()
    player.events.emit(.pipChanged, data: false)
    NotificationCenter.default.post(name: .yinaPIPStatusChanged, object: self, userInfo: ["enable": false])
    if pipTransition.hasPendingEntry {
      DispatchQueue.main.async { [weak self] in self?.presentPendingPiPIfReady() }
    }
  }

  /// Final cleanup also runs when AppKit omits will-close. Consume the pending
  /// source-window show so a later resize cannot reopen a non-restoring close.
  private func restoreSourceWindowAfterPiP(restoringWindow: Bool) {
    setPiPPlaceholderVisible(false)
    if restoringWindow {
      if isWindowHidden || window?.isVisible != true || pendingShow {
        window?.makeKeyAndOrderFront(self)
      }
      isWindowHidden = false
    }
    pendingShow = false
  }

  func prepareForPIPClosure(_ pip: PIPViewController, restoringWindow: Bool) {
    guard isCurrentPiPController(pip), let session = pipTransition.sessionID,
          pipTransition.beginExit(session, restoringWindow: restoringWindow) else { return }
#if DEBUG
    pipTransitionTrace?.sample("prepare-close")
#endif
    stopPiPSubtitleSession()
    guard let window else { return }

    // Hide the overlay view preemptively, to prevent any issues where it does
    // not hide in time and ends up covering the video view (which will be added
    // to the window under everything else, including the overlay).
    setPiPPlaceholderVisible(false)

    if pipTransition.restoresWindow {
      // Set frame to animate back to
      let newVideoSize = videoView.frame.size.shrink(toSize: window.frame.size)
      pip.replacementRect = newVideoSize.centeredRect(in: .init(origin: .zero, size: window.frame.size))
      pip.replacementWindow = window

      // A Space-driven return already has its replacement window onscreen.
      let returningToActiveSpace = pipOpenedBySpaceChange && window.isOnActiveSpace
      if isWindowHidden || window.isMiniaturized ||
        (window.styleMask.contains(.fullScreen) && !returningToActiveSpace) {
        NSApp.activate(ignoringOtherApps: true)
      }
      if window.isMiniaturized { window.deminiaturize(pip) }
    } else {
      pip.replacementWindow = nil
      pip.replacementRect = .zero
    }
  }

  func pipWillClose(_ pip: PIPViewController) {
    prepareForPIPClosure(pip, restoringWindow: pipTransition.restoresWindow)
  }

  func pipDidClose(_ pip: PIPViewController) {
    doneExitingPIP(pip)
  }

  func pipActionPlay(_ pip: PIPViewController) {
    guard isCurrentPiPController(pip) else { return }
    player.resume()
  }

  func pipActionPause(_ pip: PIPViewController) {
    guard isCurrentPiPController(pip) else { return }
    player.pause()
  }

  func pipActionStop(_ pip: PIPViewController) {
    // The system close button should dismiss PiP without restoring YINA's window.
    guard isCurrentPiPController(pip), let session = pipTransition.sessionID else { return }
    pipTransition.preventWindowRestore(session)
    player.pause()
  }

  func pipAction(_ pip: PIPViewController, skipInterval interval: TimeInterval) {
    guard isCurrentPiPController(pip) else { return }
    player.seek(relativeSecond: interval, option: .relative)
  }

  func setPiPPlaying(_ playing: Bool) {
    guard pipStatus == .inPIP else { return }
    pip.playing = playing
  }

  func syncPIPPlaybackState() {
    guard pipStatus == .inPIP,
          pip.responds(to: NSSelectorFromString("updatePlaybackStateUsingBlock:")) else { return }
    let playing = player.info.state == .playing
    let elapsed = player.info.videoPosition?.second ?? 0
    let duration = player.info.videoDuration?.second ?? 0
    pip.updatePlaybackState { state in
      state.contentType = 1
      state.contentDuration = duration
      state.setPlaybackRate(playing ? player.info.playSpeed : 0, elapsedTime: elapsed, timeControlStatus: playing ? 2 : 0)
    }
  }
}
