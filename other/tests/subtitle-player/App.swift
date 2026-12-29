import Cocoa
import Metal
import UniformTypeIdentifiers

private let name = "Adaptive subtitles"

@MainActor
private final class MovieView: NSView {
  var dropped: (([URL]) -> Void)?
  var clicked: ((Int) -> Void)?
  var moved: (() -> Void)?
  var resized: (() -> Void)?
  override var acceptsFirstResponder: Bool { true }
  override func layout() { super.layout(); resized?() }
  override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resized?() }
  override func mouseDown(with event: NSEvent) { clicked?(event.clickCount) }
  override func mouseMoved(with event: NSEvent) { moved?() }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let urls = sender.draggingPasteboard.readObjects(forClasses:[NSURL.self],
        options:[.urlReadingFileURLsOnly:true]) as? [URL] ?? []
    guard !urls.isEmpty else {return false}
    dropped?(urls)
    return true
  }
}

@main @MainActor
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate {
  private let layer = CaptionLayer()
  private var player: Playback!
  private var window: NSWindow!
  private let picture = MovieView()
  private let glass = NSGlassEffectView()
  private let timeline = NSSlider()
  private let counter = NSTextField(labelWithString:"0:00")
  private let play = NSButton()
  private let sound = NSButton()
  private var selection: NSSegmentedControl!
  private var hide: Timer?
  private let formats = Set(["srt","ass","ssa","vtt","sup","sub"])
  private var lastSize = CGSize.zero
  private var lastRoom:Float = 0
  private var menuItems = [NSToolbarItem.Identifier:NSToolbarItem]()
  private var adaptive = true
  private var playingIcon: Bool?
  private var mutedIcon: Bool?

  static func main() {
    let application = NSApplication.shared
    let delegate = App()
    if let slot = CommandLine.arguments.firstIndex(of:"--measure") {
      application.setActivationPolicy(.prohibited)
      do {
        let layer = delegate.layer
        layer.drawableSize = CGSize(width:2560,height:1440)
        layer.device = MTLCreateSystemDefaultDevice()
        let probe = FrameProbe()
        layer.probe = probe
        let player = try Playback(layer:layer,measuring:true)
        defer {player.close()}
        layer.light?.headroom = Float(NSScreen.main?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        try probe.measure(player,folder:URL(fileURLWithPath:CommandLine.arguments[slot+1]))
      } catch {
        fputs("\(error.localizedDescription)\n",stderr)
        exit(1)
      }
      return
    }
    application.setActivationPolicy(.regular)
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    installMenu()
    let bounds = NSScreen.main?.visibleFrame.size ?? NSSize(width:1200,height:800)
    let width = min(1120,bounds.width * 0.8,(bounds.height - 110)*16/9).rounded()
    let size = NSSize(width:width,height:(width*9/16).rounded())
    window = NSWindow(contentRect:NSRect(origin:.zero,size:size),
        styleMask:[.titled,.closable,.resizable,.miniaturizable,.fullSizeContentView],
        backing:.buffered,defer:false)
    window.isReleasedWhenClosed = false
    window.title = name
    window.titlebarAppearsTransparent = true
    window.toolbarStyle = .unified
    window.titlebarSeparatorStyle = .none
    window.contentMinSize = NSSize(width:630,height:355)
    window.acceptsMouseMovedEvents = true
    window.backgroundColor = .black
    window.collectionBehavior = [.fullScreenPrimary]
    window.appearance = NSAppearance(named:.darkAqua)
    layer.device = MTLCreateSystemDefaultDevice()
    layer.maximumDrawableCount = 3
    layer.contentsGravity = .resizeAspect
    if CommandLine.arguments.contains("--verify-presentation") {
      layer.firstPresentation = { [weak self] in
        guard let self else {return}
        let result = "Auto HDR presented. Visible \(self.window.isVisible), muted \(self.player.isMuted), " +
              "format \(self.layer.pixelFormat.rawValue), drawable \(self.layer.drawableSize), " +
              "decoder \(self.player.string("hwdec-current")), HDR headroom \(self.lastRoom)"
        print(result)
        NSLog("%@", result)
        fflush(stdout)
      }
    }
    layer.drawableSize = CGSize(width:size.width*window.backingScaleFactor,height:size.height*window.backingScaleFactor)
    picture.frame = NSRect(origin:.zero,size:size)
    picture.layer = layer
    picture.wantsLayer = true
    picture.autoresizingMask = [.width,.height]
    picture.registerForDraggedTypes([.fileURL])
    window.contentView!.addSubview(picture)
    do {
      player = try Playback(layer:layer,measuring:false)
    } catch {
      fputs("Preview: \(error.localizedDescription)\n",stderr)
      NSAlert(error:error).runModal()
      NSApp.terminate(nil)
      return
    }
    picture.dropped = { [weak self] in self?.load($0) }
    picture.clicked = { [weak self] count in
      if count == 2 {self?.window.toggleFullScreen(nil)} else {self?.reveal()}
    }
    picture.moved = { [weak self] in self?.reveal() }
    picture.resized = { [weak self] in self?.resize() }
    player.report = { [weak self] text in self?.warning(text) }
    player.changed = { [weak self] in self?.refresh() }
    window.delegate = self
    makeToolbar()
    makeTransport()
    window.center()
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(picture)
    resize()
    player.play()
    reveal()
  }

  private func installMenu() {
    let main = NSMenu()
    func section(_ title:String) -> NSMenu {
      let item = NSMenuItem()
      main.addItem(item)
      let menu = NSMenu(title:title)
      item.submenu = menu
      return menu
    }
    func entry(_ menu:NSMenu,_ title:String,_ sel:Selector,_ key:String,
               _ mods:NSEvent.ModifierFlags = [.command]) {
      let item = menu.addItem(withTitle:title,action:sel,keyEquivalent:key)
      item.target = self
      item.keyEquivalentModifierMask = mods
    }
    let app = section(name)
    app.addItem(withTitle:"Quit " + name,action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
    let file = section("File")
    entry(file,"Open Movie…",#selector(openMovie),"o")
    entry(file,"Add Subtitles…",#selector(openSubtitle),"o",[.command,.shift])
    entry(file,"Water",#selector(water),"1")
    file.addItem(.separator())
    file.addItem(withTitle:"Close",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
    let playback = section("Playback")
    entry(playback,"Play or Pause",#selector(toggle)," ",[])
    entry(playback,"Mute or Unmute",#selector(mute),"m",[])
    entry(playback,"Original",#selector(original),"o",[])
    entry(playback,"Auto HDR",#selector(adapt),"a",[])
    entry(playback,"Back 5 Seconds",#selector(back),String(UnicodeScalar(NSLeftArrowFunctionKey)!),[])
    entry(playback,"Forward 5 Seconds",#selector(forward),String(UnicodeScalar(NSRightArrowFunctionKey)!),[])
    entry(playback,"Full Screen",#selector(fullScreen),"f",[])
    NSApp.mainMenu = main
  }

  private func makeToolbar() {
    let toolbar = NSToolbar(identifier:"Subtitles")
    selection = NSSegmentedControl(labels:["Original","Auto HDR"],trackingMode:.selectOne,
                                  target:self,action:#selector(selectStyle))
    selection.selectedSegment = 1
    selection.setAccessibilityLabel("Subtitle rendering")
    selection.toolTip = "Original (O) or Auto HDR (A)"
    let styles = NSToolbarItem(itemIdentifier:.init("Treatment"))
    styles.label = "Subtitle rendering"
    styles.view = selection
    menuItems[styles.itemIdentifier] = styles
    for (id,symbol,action) in [("Open","folder",#selector(openMovie)),
                               ("Subtitles","captions.bubble",#selector(tracks(_:)))] {
      let item = NSToolbarItem(itemIdentifier:.init(id))
      item.label = id
      item.toolTip = id
      item.image = NSImage(systemSymbolName:symbol,accessibilityDescription:id)
      item.target = self
      item.action = action
      item.isBordered = true
      menuItems[item.itemIdentifier] = item
    }
    toolbar.displayMode = .iconOnly
    toolbar.delegate = self
    window.toolbar = toolbar
  }

  func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar) -> [NSToolbarItem.Identifier] {
    [.flexibleSpace,.init("Treatment"),.init("Subtitles"),.init("Open")]
  }
  func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar)
  }
  func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier id:NSToolbarItem.Identifier,
               willBeInsertedIntoToolbar flag:Bool) -> NSToolbarItem? { menuItems[id] }

  private func makeTransport() {
    glass.style = .clear
    glass.cornerRadius = 22
    glass.effectIsInteractive = true
    glass.translatesAutoresizingMaskIntoConstraints = false
    let root = window.contentView!
    root.addSubview(glass)
    let stack = NSStackView(views:[play,timeline,counter,sound])
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 14
    stack.edgeInsets = .init(top:0,left:15,bottom:0,right:15)
    for (button,label,sel) in [(play,"Play or Pause",#selector(toggle)),(sound,"Mute or Unmute",#selector(mute))] {
      button.isBordered = false
      button.imagePosition = .imageOnly
      button.contentTintColor = .white
      button.target = self
      button.action = sel
      button.toolTip = label
      button.setAccessibilityLabel(label)
      button.widthAnchor.constraint(equalToConstant:26).isActive = true
    }
    counter.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
    counter.textColor = .white
    timeline.target = self
    timeline.action = #selector(seek)
    timeline.isContinuous = true
    timeline.setAccessibilityLabel("Playback position")
    timeline.setContentHuggingPriority(.defaultLow,for:.horizontal)
    glass.contentView = stack
    NSLayoutConstraint.activate([
      glass.centerXAnchor.constraint(equalTo:root.centerXAnchor),
      glass.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-15),
      glass.widthAnchor.constraint(equalToConstant:440),
      glass.heightAnchor.constraint(equalToConstant:44)
    ])
  }

  private func resize() {
    guard player != nil, let window else {return}
    let size = picture.convertToBacking(picture.bounds).size
    let room = Float(window.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
    guard size != lastSize || room != lastRoom else { return }
    lastSize = size
    lastRoom = room
    player.resize(size,headroom:room)
  }

  func windowDidChangeScreen(_ notification:Notification) { resize() }
  func windowDidResize(_ notification:Notification) { resize() }
  func applicationDidChangeScreenParameters(_ notification:Notification) { resize() }

  private func refresh() {
    let filename = player.source.lastPathComponent
    if window.subtitle != filename { window.subtitle = filename }
    if playingIcon != !player.isPaused {
      playingIcon = !player.isPaused
      play.image = NSImage(systemSymbolName:player.isPaused ? "play.fill":"pause.fill",
                           accessibilityDescription:player.isPaused ? "Play":"Pause")
      reveal()
    }
    if mutedIcon != player.isMuted {
      mutedIcon = player.isMuted
      sound.image = NSImage(systemSymbolName:player.isMuted ? "speaker.slash.fill":"speaker.wave.2.fill",
                            accessibilityDescription:player.isMuted ? "Unmute":"Mute")
    }
    guard glass.alphaValue > 0 else { return }
    refreshTime()
  }

  private func refreshTime() {
    guard player.time.isFinite && player.duration.isFinite else {return}
    let now = max(0,Int(player.time))
    let stamp = String(format:"%d:%02d",now/60,now%60)
    if stamp != counter.stringValue {counter.stringValue = stamp}
    if !timeline.isHighlighted {
      if timeline.maxValue != max(0.01,player.duration) { timeline.maxValue = max(0.01,player.duration) }
      timeline.doubleValue = max(0,player.time)
    }
  }

  private func reveal() {
    hide?.invalidate()
    if glass.alphaValue == 0 {refreshTime()}
    glass.alphaValue = 1
    guard !player.isPaused else {return}
    hide = Timer.scheduledTimer(withTimeInterval:2.4,repeats:false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, !self.timeline.isHighlighted else {return}
        NSAnimationContext.runAnimationGroup { c in
          c.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
          self.glass.animator().alphaValue = 0
        }
      }
    }
  }

  @objc private func selectStyle() {
    adaptive = selection.selectedSegment == 1
    player.setAdaptive(adaptive)
  }
  @objc private func original() {selection.selectedSegment=0; selectStyle()}
  @objc private func adapt() {selection.selectedSegment=1; selectStyle()}
  @objc private func toggle() {player.command("cycle","pause")}
  @objc private func mute() {player.command("cycle","mute")}
  @objc private func seek() {player.command("seek",String(timeline.doubleValue),"absolute+exact"); reveal()}
  @objc private func back() {player.command("seek","-5","relative+exact")}
  @objc private func forward() {player.command("seek","5","relative+exact")}
  @objc private func fullScreen() {window.toggleFullScreen(nil)}
  @objc private func water() {player.play()}
  @objc private func sample() {
    player.addSubtitles(Bundle.main.url(forResource:"Sample",withExtension:"srt")!)
  }

  private func warning(_ text:String) {
    guard window.attachedSheet == nil else {return}
    let dialog = NSAlert()
    dialog.messageText = text
    dialog.beginSheetModal(for:window)
  }

  private func load(_ urls:[URL]) {
    let subtitle = urls.first {formats.contains($0.pathExtension.lowercased())}
    if let file = urls.first(where:{!formats.contains($0.pathExtension.lowercased())}) {
      player.play(file,subtitles:subtitle)
    } else if let subtitle {player.addSubtitles(subtitle)}
  }
  private func choose(_ subs:Bool) {
    let chooser = NSOpenPanel()
    chooser.allowsMultipleSelection = !subs
    chooser.canChooseDirectories = false
    chooser.title = subs ? "Add Subtitles" : "Open Movie"
    if subs {chooser.allowedContentTypes = formats.compactMap {UTType(filenameExtension:$0)}}
    chooser.beginSheetModal(for:window) { [weak self] answer in
      if answer == .OK {self?.load(chooser.urls)}
    }
  }
  @objc private func openMovie() {choose(false)}
  @objc private func openSubtitle() {choose(true)}
  @objc private func chooseTrack(_ item:NSMenuItem) {
    if let id = item.representedObject as? String {player.command("set","sid",id)}
  }
  @objc private func tracks(_ sender:NSToolbarItem) {
    let menu = NSMenu()
    let current = player.string("sid")
    let choices = [("no","Off")] + player.tracks.map { ($0.id,$0.label) }
    for (id,label) in choices {
      let row = menu.addItem(withTitle:label,action:#selector(chooseTrack(_:)),keyEquivalent:"")
      row.state = current == id ? .on : .off
      row.representedObject = id
      row.target = self
    }
    menu.addItem(.separator())
    menu.addItem(withTitle:"Add Subtitles…",action:#selector(openSubtitle),keyEquivalent:"").target = self
    if player.source != Playback.movie {
      menu.addItem(withTitle:"Show Sample",action:#selector(sample),keyEquivalent:"").target = self
    }
    menu.addItem(withTitle:"Water",action:#selector(water),keyEquivalent:"").target = self
    menu.popUp(positioning:nil,at:window.mouseLocationOutsideOfEventStream,in:window.contentView)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool {true}
  func applicationWillTerminate(_ notification:Notification) {
    hide?.invalidate()
    player?.close()
  }
}
