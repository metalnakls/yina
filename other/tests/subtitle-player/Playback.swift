import AppKit
import Metal
import QuartzCore

final class Playback {
  static let movie = Bundle.main.url(forResource:"Water", withExtension:"mov")!
  static let captions = Bundle.main.url(forResource:"Water", withExtension:"srt")!
  let layer: CaptionLayer
  let drawQueue = DispatchQueue(label:"Subtitles.render", qos:.userInteractive)
  private let handle: OpaquePointer
  private var render: OpaquePointer?
  private lazy var updates = DispatchSource.makeUserDataAddSource(queue:drawQueue)
  private lazy var events = DispatchSource.makeUserDataAddSource(queue:.main)
  private var closed = false
  private var loaded = false
  private var nativeHDR = true
  private var pending: URL?
  private var access = [URL]()
  private(set) var isPaused = false
  private(set) var isMuted = true
  private(set) var time: Double = 0
  private(set) var duration: Double = 0
  private(set) var source = Playback.movie
  var changed: (() -> Void)?
  var report: ((String) -> Void)?

  init(layer: CaptionLayer, measuring: Bool) throws {
    guard let device = layer.device, subtitle_preview_abi() == 1, let core = mpv_create()
      else { throw PreviewError("Metal preview unavailable") }
    self.layer = layer
    layer.renderQueue = drawQueue
    handle = core
    layer.light = try Light(device)
    guard let path = Bundle.main.path(forResource:"Garamond",ofType:"plist"),
          let style = NSDictionary(contentsOfFile:path) as? [String:String],
          let ps = style["sub-font"], let face = NSFont(name:ps,size:42),
          let name = face.displayName, face.coveredCharacterSet.isSuperset(of:CharacterSet(charactersIn:"А"..."я"))
      else { throw PreviewError("This test needs the Cyrillic Garamond installed on this Mac.") }

    var options = ["config":"no","load-scripts":"no","access-references":"no","vo":"libmpv",
                   "hwdec":"videotoolbox","mute":"yes","osc":"no","osd-level":"0",
                   "input-default-bindings":"no","sub-auto":"no","loop-file":"inf",
                   "sub-ass-override":"force","secondary-sub-ass-override":"force",
                   "sub-margin-y":"22","sub-margin-x":"0","sub-use-margins":"no",
                   "sub-scale-by-window":"yes","sub-scale-with-window":"no","embeddedfonts":"no",
                   "target-peak":"auto","tone-mapping":"clip","inverse-tone-mapping":"no",
                   "icc-profile-auto":"no","target-trc":"pq","target-prim":"bt.2020"]
    options.merge(style) { _, value in value }
    // load-scripts controls external files only. The test player supplies its
    // own controls and needs no bundled Lua interpreters or JIT entitlement.
    for key in ["ytdl", "load-stats-overlay", "load-console", "load-auto-profiles",
                "load-select", "load-positioning", "load-commands", "load-context-menu"] {
      options[key] = "no"
    }
    options["sub-font"] = name
    if measuring { options["ao"] = "null" }
    for (option,value) in options {
      guard mpv_set_option_string(core,option,value) >= 0 else { throw PreviewError("Unsupported mpv option \(option)") }
    }
    guard mpv_initialize(core) == 0 else { throw PreviewError("mpv failed to initialize") }
    var setup = mpv_metal_init_params(layer: Unmanaged.passUnretained(layer).toOpaque(),
                       metal_device:Unmanaged.passUnretained(device as AnyObject).toOpaque())
    var advanced: Int32 = 1
    let result = "metal".withCString { api in
      withUnsafeMutablePointer(to:&setup) { metal in
        withUnsafeMutablePointer(to:&advanced) { flags in
          var params = [
            mpv_render_param(type:MPV_RENDER_PARAM_API_TYPE,data:UnsafeMutableRawPointer(mutating:api)),
            mpv_render_param(type:MPV_RENDER_PARAM_METAL_INIT_PARAMS,data:metal),
            mpv_render_param(type:MPV_RENDER_PARAM_ADVANCED_CONTROL,data:flags),mpv_render_param()]
          return mpv_render_context_create(&render,core,&params)
        }
      }
    }
    guard result == 0 else { throw PreviewError("The Metal player failed to initialize.") }
    updates.setEventHandler { [weak self] in self?.draw(force:false) }
    events.setEventHandler { [weak self] in self?.drainEvents() }
    updates.resume()
    events.resume()
    let ptr = Unmanaged.passUnretained(self).toOpaque()
    mpv_render_context_set_update_callback(render, { opaque in
      Unmanaged<Playback>.fromOpaque(opaque!).takeUnretainedValue().updates.add(data:1)
    },ptr)
    mpv_set_wakeup_callback(core,{ opaque in
      Unmanaged<Playback>.fromOpaque(opaque!).takeUnretainedValue().events.add(data:1)
    },ptr)
    for key in ["mute","pause"] { mpv_observe_property(core,0,key,MPV_FORMAT_FLAG) }
    for key in ["time-pos","duration"] { mpv_observe_property(core,0,key,MPV_FORMAT_DOUBLE) }
    if measuring {
      for key in ["frame-drop-count","decoder-frame-drop-count"] {
        mpv_observe_property(core,0,key,MPV_FORMAT_INT64)
      }
    }
  }

  func string(_ key:String) -> String {
    guard !closed, let str = mpv_get_property_string(handle,key) else { return "" }
    defer { mpv_free(str) }
    return String(cString:str)
  }

  func command(_ args:String...) {
    guard !closed else { return }
    let c = args.map { strdup($0) }
    defer { c.forEach { free($0) } }
    var argv = c.map { UnsafePointer<CChar>($0) } + [nil]
    let status = mpv_command_async(handle,0,&argv)
    if status < 0 { report?(String(cString:mpv_error_string(status))) }
  }

  private func retainAccess(_ url:URL) {
    if !access.contains(url), url.startAccessingSecurityScopedResource() { access.append(url) }
  }

  func play(_ url:URL = Playback.movie, subtitles:URL? = nil) {
    guard url.isFileURL else { return }
    loaded = false
    pending = subtitles ?? (url == Self.movie ? Self.captions : nil)
    source = url
    time = 0
    duration = 0
    retainAccess(url)
    drawQueue.async { self.layer.light?.reset() }
    command("loadfile",url.path,"replace")
    command("set","pause","no")
    changed?()
  }

  func addSubtitles(_ url:URL) {
    guard url.isFileURL else { return }
    if !loaded { pending = url; return }
    retainAccess(url)
    command("sub-add",url.path,"select")
  }

  func setAdaptive(_ enabled:Bool) {
    drawQueue.async {
      self.layer.light?.adaptive = enabled
      self.draw(force:true)
    }
  }

  func resize(_ size:CGSize, headroom:Float) {
    guard size.width >= 2 && size.height >= 2 else { return }
    drawQueue.async {
      let changed = self.layer.light?.headroom != headroom
      self.layer.light?.headroom = headroom
      if self.layer.drawableSize != size {
        self.layer.light?.reset()
        self.layer.drawableSize = size
        self.draw(force:true)
      } else if changed && self.layer.light?.needsPausedSample == true {
        self.draw(force:true)
      }
    }
  }

  private func draw(force:Bool) {
    guard let render else { return }
    let flags = mpv_render_context_update(render)
    guard force || (flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue)) != 0 else { return }
    autoreleasepool {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      defer { CATransaction.commit() }
      layer.probe?.beginFrame(layer.light!)
      // Only Auto HDR reads the current picture. The original path can
      // keep the swapchain framebuffer-only outside the paused test captures.
      let writeOnly = layer.light?.adaptive == false && layer.probe?.capturing != true
      if layer.framebufferOnly != writeOnly { layer.framebufferOnly = writeOnly }
      var params = [mpv_render_param()]
      let error = mpv_render_context_render(render,&params)
      if error < 0 { print("Render failed \(error)") }
    }
  }

  private func drainEvents() {
    guard !closed else { return }
    while let event = mpv_wait_event(handle,0)?.pointee, event.event_id != MPV_EVENT_NONE {
      switch event.event_id {
      case MPV_EVENT_FILE_LOADED, MPV_EVENT_VIDEO_RECONFIG:
        guard string("path") == source.path else { continue }
        let gamma = string("video-params/gamma")
        let hdr = gamma == "pq" || gamma == "hlg"
        if !gamma.isEmpty && hdr != nativeHDR {
          nativeHDR = hdr
          mpv_set_property_string(handle,"target-prim",hdr ? "bt.2020":"bt.709")
          mpv_set_property_string(handle,"target-trc",hdr ? "pq":"srgb")
        }
        guard event.event_id == MPV_EVENT_FILE_LOADED else { continue }
        loaded = true
        if let url = pending { pending = nil; addSubtitles(url) }
        else if let id = tracks.first(where:{$0.type == "sub" && $0.text})?.id, string("sid") == "no" {
          command("set","sid",id)
        }
      case MPV_EVENT_SEEK:
        drawQueue.async { self.layer.light?.reset() }
      case MPV_EVENT_END_FILE:
        if let data = event.data?.assumingMemoryBound(to:mpv_event_end_file.self),
           data.pointee.reason == MPV_END_FILE_REASON_ERROR {
          report?(String(cString:mpv_error_string(data.pointee.error)))
        }
      case MPV_EVENT_PROPERTY_CHANGE:
        let property = event.data!.assumingMemoryBound(to:mpv_event_property.self).pointee
        guard let data = property.data else { continue }
        let key = String(cString:property.name)
        switch key {
        case "frame-drop-count","decoder-frame-drop-count":
          layer.probe?.counter(key,data.load(as:Int64.self))
        case "pause":
          isPaused = data.load(as:Int32.self) != 0
          drawQueue.async { [isPaused] in self.layer.light?.paused = isPaused }
        case "mute": isMuted = data.load(as:Int32.self) != 0
        case "time-pos": time = data.load(as:Double.self)
        case "duration": duration = data.load(as:Double.self)
        default: break
        }
        changed?()
      case MPV_EVENT_COMMAND_REPLY:
        if event.error < 0 { report?(String(cString:mpv_error_string(event.error))) }
      default: break
      }
    }
  }

  struct Track {
    let type, id, label: String
    let text: Bool
  }

  var tracks:[Track] {
    (0..<(Int(string("track-list/count")) ?? 0)).compactMap { index in
      let path = "track-list/\(index)/"
      let type = string(path+"type")
      guard type == "sub" else { return nil }
      let id = string(path+"id")
      let fields = ["lang","title"].map { string(path+$0) }.filter { !$0.isEmpty }
      let codec = string(path+"codec")
      return Track(type:type,id:id,label:fields.isEmpty ? "Track \(id) · \(codec)" : fields.joined(separator:" · "),
                   text:!["dvd_subtitle","hdmv_pgs_subtitle","dvb_subtitle","xsub"].contains(codec))
    }
  }

  func close() {
    guard !closed else { return }
    closed = true
    mpv_set_wakeup_callback(handle,nil,nil)
    events.cancel()
    drawQueue.sync {
      guard let render = self.render else { return }
      mpv_render_context_set_update_callback(render,nil,nil)
      self.updates.cancel()
      mpv_render_context_free(render)
      self.render = nil
    }
    mpv_terminate_destroy(handle)
    access.forEach { $0.stopAccessingSecurityScopedResource() }
    access.removeAll()
  }
}
