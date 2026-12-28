import AppKit
import SwiftUI

struct DashboardLayout: Codable, Equatable {
  var order = Widget.allCases.map(\.rawValue)
  var hidden = Set<Int>()
  var columns = 4
  var showAI = true
  var hiddenHome: Set<String>?
  var sent = false
  var valid: Bool {
    let ids = Set(Widget.allCases.map(\.rawValue))
    return Set(order) == ids && order.count == ids.count && hidden.isStrictSubset(of: ids)
      && (2...4).contains(columns)
  }
  var tiles: [Widget] {
    order.filter { !hidden.contains($0) }.compactMap(Widget.init(rawValue:))
  }
}

@MainActor final class DashboardPreferences: ObservableObject {
  static let shared = DashboardPreferences(folder: liveState)
  private let file: URL
  @Published private(set) var layout = DashboardLayout()
  @Published private(set) var issue: String?
  init(folder: URL) {
    file = folder.appendingPathComponent("dashboard.json")
    guard FileManager.default.fileExists(atPath: file.path) else { return }
    guard let attrs = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
      attrs.isRegularFile == true, attrs.isSymbolicLink != true, (attrs.fileSize ?? 4097) <= 4096,
      let bytes = try? Data(contentsOf: file), let value = try? JSONDecoder().decode(DashboardLayout.self, from: bytes),
      value.valid else {
      issue = "Using defaults because the saved dashboard layout couldn’t be read."
      return
    }
    layout = value
  }

  func change(_ update: (inout DashboardLayout) -> Void) {
    var next = layout
    update(&next)
    guard next.valid else { return }
    do {
      try JSONEncoder().encode(next).write(to: file, options: .atomic)
      layout = next
      issue = nil
    } catch { issue = "Couldn’t save this layout. Your previous choices are still active." }
  }

  private var window: NSWindow?
  func show() {
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 555),
        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
      panel.title = "Customize dashboard"
      panel.isRestorable = false
      panel.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: LayoutControls(settings: self))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width: 440, height: 440)
      panel.setContentSize(NSSize(width: 470, height: 555))
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
  func close() { window?.close() }
}

private struct LayoutControls: View {
  @ObservedObject var settings: DashboardPreferences
  private var layout: DashboardLayout { settings.layout }
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Dashboard tiles").font(.title2.bold())
      Text("Choose and reorder tiles for this profile. Menu bar meters stay separate.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Picker("Columns", selection: Binding(get: { layout.columns }, set: { n in settings.change { $0.columns = n } })) {
        ForEach(2...4, id: \.self) { Text(String($0)).tag($0) }
      }.pickerStyle(.segmented)
      ScrollView {
        VStack(spacing: 7) {
          ForEach(layout.order, id: \.self) { id in
            if let meter = Widget(rawValue: id), let index = layout.order.firstIndex(of: id) {
              tile(meter, index)
            }
          }
        }
      }
      Divider()
      Picker("Network chart", selection: Binding(get: { layout.sent }, set: { sent in settings.change { $0.sent = sent } })) {
        Text("Received").tag(false)
        Text("Sent").tag(true)
      }.pickerStyle(.segmented)
      Toggle("Show AI connections on the dashboard", isOn: Binding(
        get: { layout.showAI }, set: { shown in settings.change { $0.showAI = shown } }))
      if let issue = settings.issue { Text(issue).foregroundStyle(.orange) }
      HStack {
        Button("Restore defaults") { settings.change { $0 = DashboardLayout() } }
        Spacer()
        Button("Done") { settings.close() }.keyboardShortcut(.defaultAction)
      }
    }.padding(20)
  }

  private func tile(_ meter: Widget, _ index: Int) -> some View {
    let id = meter.rawValue
    return HStack {
      Toggle(meter.title, isOn: Binding(get: { !layout.hidden.contains(id) }, set: { shown in
        settings.change { value in
          if shown { value.hidden.remove(id) } else { value.hidden.insert(id) }
        }
      })).disabled(layout.tiles.count == 1 && !layout.hidden.contains(id))
      Spacer()
      ForEach([-1, 1], id: \.self) { step in
        Button {
          settings.change { value in
            if let i = value.order.firstIndex(of: id), value.order.indices.contains(i + step) {
              value.order.swapAt(i, i + step)
            }
          }
        } label: { Image(systemName: step < 0 ? "chevron.up" : "chevron.down") }
          .disabled(!layout.order.indices.contains(index + step))
          .accessibilityLabel("Move \(meter.title) \(step < 0 ? "up" : "down")")
      }
    }
  }
}

#if OPS_TEST
extension DashboardPreferences {
  static func check() throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    let prefs = DashboardPreferences(folder: temp)
    prefs.change { $0.order.swapAt(0, 1); $0.hidden.insert(0); $0.columns = 2; $0.sent = true; $0.showAI = false }
    let saved = DashboardPreferences(folder: temp)
    precondition(saved.layout == prefs.layout && saved.layout.tiles.first == .ram)
    saved.change { $0.hidden = Set($0.order) }
    saved.change { $0.columns = 8 }
    saved.change { $0.order = [1, 1] }
    precondition(saved.layout == prefs.layout)
    let other = DashboardPreferences(folder: temp.appendingPathComponent("absent"))
    other.change { $0.columns = 2 }
    precondition(other.layout == DashboardLayout() && other.issue != nil)
    try Data("bad".utf8).write(to: prefs.file)
    precondition(DashboardPreferences(folder: temp).layout == DashboardLayout())
    print("Dashboard order, visibility, size, isolation and invalid preferences passed")
  }
}
#endif
