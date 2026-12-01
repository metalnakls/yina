//
//  LogWindowController.swift
//  yina
//
//  Created by Yuze Jiang on 2022/11/10.
//  Copyright © 2022 lhc. All rights reserved.
//

import AppKit
import SwiftUI

private func logLabel(_ key: String, _ comment: String) -> String {
  NSLocalizedString("logwindow." + key, comment: comment)
}

private struct LogRow: Identifiable {
  let log: Logger.Log
  var id: ObjectIdentifier { ObjectIdentifier(log) }
}

private final class LogViewerModel: ObservableObject {
  @Published private(set) var rows: [LogRow] = []
  @Published var selection = Set<ObjectIdentifier>()
  @Published var level = Logger.Level.preferred { didSet { filter() } }
  @Published var subsystems = Set<String>() { didSet { filter() } }
  @Published var search = "" { didSet { filter() } }
  @Published var following = false
  @Published var scrollRequest = 0
  @Published private(set) var availableSubsystems: [Logger.Subsystem] = []

  private var logs: [Logger.Log] = []
  var subtitleChanged: ((String) -> Void)?
  var save: ((Bool) -> Void)?

  var subtitle: String {
    let names = subsystems.isEmpty ? logLabel("all_subsystems", "All subsystems") : String(describing: subsystems)
    return "\(names) - \(level)"
  }

  func refreshSubsystems() {
    availableSubsystems = Logger.$subsystems.withLock { $0 }
  }

  func append(_ incoming: [Logger.Log]) {
    guard !incoming.isEmpty else { return }
    logs.append(contentsOf: incoming)
    if logs.count > Logger.maximumLogCount {
      logs.removeFirst(logs.count - Logger.maximumLogCount)
    }
    filter()
    if following { scrollRequest += 1 }
  }

  private func filter() {
    rows = logs.filter { log in
      (subsystems.isEmpty || subsystems.contains(log.subsystem)) &&
      log.level >= level &&
      (search.isEmpty || log.message.localizedCaseInsensitiveContains(search))
    }.map(LogRow.init)
    selection.formIntersection(Set(rows.map(\.id)))
    subtitleChanged?(subtitle)
  }

  func follow() {
    following = true
    scrollRequest += 1
  }

  var selectedText: String {
    rows.filter { selection.contains($0.id) }.map { $0.log.logString }.joined()
  }

  func copySelection() { copySelection(to: .general) }

  func copySelection(to pasteboard: NSPasteboard) {
    pasteboard.clearContents()
    pasteboard.setString(selectedText, forType: .string)
  }

  func output(filtered: Bool) -> String {
    (filtered ? rows.map(\.log) : logs).map(\.logString).joined()
  }
}

// SwiftUI Table owns the rows and selection. Its native scroll view does not
// publish SwiftUI scroll geometry, so observe only user-initiated live scrolling.
private struct LogScrollObserver: NSViewRepresentable {
  var didScroll: (Bool) -> Void

  func makeNSView(context: Context) -> Probe {
    let view = Probe()
    view.didScroll = didScroll
    return view
  }

  func updateNSView(_ view: Probe, context: Context) {
    view.didScroll = didScroll
    view.connectWhenReady()
  }

  final class Probe: NSView {
    var didScroll: ((Bool) -> Void)?
    private var observer: NSObjectProtocol?
    private weak var observedScrollView: NSScrollView?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      connectWhenReady()
    }

    func connectWhenReady() {
      DispatchQueue.main.async { [weak self] in self?.connect() }
    }

    private func connect() {
      var ancestor = superview
      while let view = ancestor {
        if let scrollView = findScrollView(in: view) {
          guard observedScrollView !== scrollView else { return }
          if let observer { NotificationCenter.default.removeObserver(observer) }
          observedScrollView = scrollView
          observer = NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification, object: scrollView, queue: .main
          ) { [weak self, weak scrollView] _ in
            guard let scrollView, let document = scrollView.documentView else { return }
            let visible = scrollView.documentVisibleRect
            let bottom: CGFloat
            if let table = document as? NSTableView, table.numberOfRows > 0 {
              bottom = table.rect(ofRow: table.numberOfRows - 1).maxY
            } else {
              bottom = document.bounds.maxY
            }
            self?.didScroll?(visible.maxY >= bottom - 2)
          }
          return
        }
        ancestor = view.superview
      }
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
      if let scrollView = view as? NSScrollView { return scrollView }
      for child in view.subviews {
        if let scrollView = findScrollView(in: child) { return scrollView }
      }
      return nil
    }

    deinit {
      if let observer { NotificationCenter.default.removeObserver(observer) }
    }
  }
}

private struct LogViewer: View {
  @ObservedObject var model: LogViewerModel

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Button(action: model.follow) {
          Image(systemName: model.following ? "arrow.up.left.circle.fill" : "arrow.up.left.circle")
        }
        .help(logLabel("now.desc", "Follow latest logs"))
        .accessibilityLabel(logLabel("now", "Now"))

        Menu {
          ForEach(Logger.Level.allCases, id: \.rawValue) { level in
            Button { model.level = level } label: {
              Label(level.description, systemImage: model.level == level ? "checkmark.circle.fill" : "circle.fill")
            }
          }
        } label: {
          Image(systemName: "circle.fill").foregroundStyle(Color(nsColor: model.level.color))
        }
        .help(logLabel("log_level", "Log level"))
        .accessibilityLabel(logLabel("log_level", "Log level"))

        Menu {
          Button(logLabel("clear_subsystem_selections", "Clear Selections")) { model.subsystems.removeAll() }
          Divider()
          ForEach(model.availableSubsystems, id: \.rawValue) { subsystem in
            Button {
              if model.subsystems.contains(subsystem.rawValue) {
                model.subsystems.remove(subsystem.rawValue)
              } else {
                model.subsystems.insert(subsystem.rawValue)
              }
            } label: {
              if model.subsystems.contains(subsystem.rawValue) {
                Label(subsystem.rawValue, systemImage: "checkmark")
              } else {
                Text(subsystem.rawValue)
              }
            }
          }
        } label: {
          Label(model.subsystems.isEmpty ? "" : "\(model.subsystems.count)", systemImage: "square.stack.3d.up")
        }
        .help(logLabel("subsystem", "Subsystem"))
        .accessibilityLabel(logLabel("subsystem", "Subsystem"))

        Menu {
          Button(logLabel("save", "Save")) { model.save?(false) }
          Button(logLabel("save_filtered", "Save filtered logs")) { model.save?(true) }
        } label: {
          Image(systemName: "square.and.arrow.down")
        }
        .help(logLabel("save", "Save"))
        .accessibilityLabel(logLabel("save", "Save"))
        Spacer()
        TextField(logLabel("filter", "Filter"), text: $model.search)
          .textFieldStyle(.roundedBorder)
          .frame(maxWidth: 200)
      }
      .padding()

      ScrollViewReader { proxy in
        Table(model.rows, selection: $model.selection) {
          TableColumn("") { row in
            Image(systemName: "circle.fill")
              .foregroundStyle(Color(nsColor: row.log.level.color))
              .font(.system(size: NSFont.smallSystemFontSize))
          }.width(10)
          TableColumn(logLabel("time", "Time")) { row in
            Text(row.log.date).lineLimit(1)
          }.width(min: 90, ideal: 90)
          TableColumn(logLabel("subsystem", "Subsystem")) { row in
            Text(row.log.subsystem).lineLimit(1)
          }.width(min: 100, ideal: 150, max: 200)
          TableColumn(logLabel("message", "Message")) { row in
            Text(row.log.message).textSelection(.disabled)
          }
        }
        .font(.system(size: NSFont.smallSystemFontSize, design: .monospaced))
        .contextMenu { Button(logLabel("copy", "Copy"), action: model.copySelection) }
        .background(LogScrollObserver { model.following = $0 })
        .onChange(of: model.scrollRequest) { _, _ in
          if let id = model.rows.last?.id { proxy.scrollTo(id, anchor: .bottom) }
        }
      }
    }
    .onAppear { model.refreshSubsystems() }
  }
}

class LogWindowController: NSWindowController {
  private let model = LogViewerModel()
  private var flushTimer: Timer?
  private var observers: [NSObjectProtocol] = []
  private var isWindowVisible: Bool { window?.occlusionState.contains(.visible) ?? false }

  convenience init() {
    let window = CommonWindow(
      contentRect: NSRect(origin: .zero, size: NSSize(width: 800, height: 500)),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false, usesUnifiedToolbar: true)
    window.minSize = NSSize(width: 800, height: 500)
    window.title = logLabel("title", "Log Viewer")
    self.init(window: window)
    windowFrameAutosaveName = "LogWindow"
    window.contentViewController = NSHostingController(rootView: LogViewer(model: model))
    window.subtitle = model.subtitle
    model.subtitleChanged = { [weak window] in window?.subtitle = $0 }
    model.save = { [weak self] in self?.save(filtered: $0) }
    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
      self?.occlusionChanged()
    })
    observers.append(center.addObserver(forName: .yinaLogAppended, object: nil, queue: .main) { [weak self] _ in
      self?.scheduleFlush()
    })
  }

  deinit {
    flushTimer?.invalidate()
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  override func showWindow(_ sender: Any?) {
    model.refreshSubsystems()
    super.showWindow(sender)
    if isWindowVisible { flushBuffer() }
  }

  @IBAction func copy(_ sender: Any) { model.copySelection() }

  private func save(filtered: Bool) {
    let filename = filtered ? (window?.subtitle ?? "filtered") + " yina.log" : "iina.log"
    Utility.quickSavePanel(title: "Log", filename: filename, sheetWindow: window) { [weak self] url in
      guard let self else { return }
      do {
        if !filtered && Logger.enabled {
          try Logger.exportLog(to: url)
        } else {
          try self.model.output(filtered: filtered).write(to: url, atomically: true, encoding: .utf8)
        }
      } catch {
        Utility.showAlert("error_saving_file", arguments: [logLabel("logs", "logs"), error.localizedDescription])
      }
    }
  }

  private func scheduleFlush() {
    guard flushTimer == nil && isWindowVisible else { return }
    flushTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { [weak self] _ in
      guard let self else { return }
      self.flushTimer = nil
      if self.isWindowVisible { self.flushBuffer() }
    }
  }

  private func flushBuffer() {
    let incoming = Logger.$buffer.withLock { buffer -> [Logger.Log] in
      let copy = buffer
      buffer.removeAll(keepingCapacity: true)
      return copy
    }
    model.append(incoming)
    model.refreshSubsystems()
  }

  private func occlusionChanged() {
    if isWindowVisible {
      flushBuffer()
    } else {
      flushTimer?.invalidate()
      flushTimer = nil
    }
  }
}
