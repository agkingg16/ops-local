import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Deliberately separate from the on-disk preferences. Only built-in IDs and
// display choices can cross profiles, even if new settings are added later.
private struct LayoutFile: Codable, Equatable {
  let version: Int
  let order, hidden: [Int]
  let columns: Int
  let showAI, sent: Bool
  let homeOrder, hiddenHome: [String]
  let homeList: Bool
  let pill: PortablePill?
  typealias Preview = (layout: DashboardLayout, pill: PortablePill?)
  private static let limit = 4096
  enum Invalid: Error { case layout }

  init(_ layout: DashboardLayout, pill: PortablePill? = nil) {
    version = pill == nil ? 1 : 2
    self.pill = pill
    order = layout.order
    hidden = layout.hidden.sorted()
    columns = layout.columns
    showAI = layout.showAI
    sent = layout.sent
    homeOrder = layout.sections
    hiddenHome = (layout.hiddenHome ?? []).sorted()
    homeList = layout.homeList == true
  }

  func data() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    let bytes = try encoder.encode(self)
    _ = try Self.decode(bytes)
    return bytes
  }

  static func decode(_ bytes: Data) throws -> Preview {
    guard bytes.count <= limit,
      let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
      else { throw Invalid.layout }
    let value = try JSONDecoder().decode(Self.self, from: bytes)
    // Only a v2 file may contain pill appearance. A missing or null object
    // cannot silently downgrade an imported file to dashboard-only.
    switch value.version {
    case 1:
      guard object.count == 9, object["pill"] == nil else { throw Invalid.layout }
    case 2:
      guard object.count == 10, value.pill?.valid == true,
        let pill = object["pill"] as? [String: Any],
        Set(pill.keys) == ["mode", "theme", "opacity", "remaining", "colors"]
        else { throw Invalid.layout }
    default: throw Invalid.layout
    }
    guard Set(value.hidden).count == value.hidden.count,
      Set(value.hiddenHome).count == value.hiddenHome.count else { throw Invalid.layout }
    var layout = DashboardLayout()
    layout.order = value.order
    layout.hidden = Set(value.hidden)
    layout.columns = value.columns
    layout.showAI = value.showAI
    layout.sent = value.sent
    layout.homeOrder = value.homeOrder
    layout.hiddenHome = Set(value.hiddenHome)
    layout.homeList = value.homeList
    guard layout.valid else { throw Invalid.layout }
    return (layout, value.pill)
  }

  static func read(_ url: URL) throws -> Preview {
    guard url.isFileURL else { throw Invalid.layout }
    let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Invalid.layout }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      (1...Int64(limit)).contains(info.st_size),
      let bytes = try file.read(upToCount: limit + 1), bytes.count == info.st_size
      else { throw Invalid.layout }
    return try decode(bytes)
  }
}

@MainActor enum LayoutTransfer {
  private static var window: NSWindow?
  static func show() {
    if window == nil {
      let panel = NSWindow(contentViewController: NSHostingController(rootView:
        LayoutBrowser(settings: DashboardPreferences.shared)))
      panel.title = profileName.map { "Dashboard layouts · \($0)" } ?? "Dashboard layouts · Default profile"
      panel.isReleasedWhenClosed = false
      panel.isRestorable = false
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  fileprivate static var presets: [(String, DashboardLayout)] {
    var mac = DashboardLayout()
    mac.first("This Mac")
    mac.hiddenHome = Set(mac.sections).subtracting(["This Mac", "App activity"])
    mac.showAI = false
    mac.columns = 2
    mac.homeList = true
    var work = DashboardLayout()
    work.first("Workflow results")
    work.first("Git activity")
    work.hidden = Set([Widget.fans, .battery, .temperature, .ssd].map(\.rawValue))
    work.columns = 2
    return [("Mac essentials", mac), ("Development", work), ("Default", DashboardLayout())]
  }

  fileprivate struct Undo {
    let before, applied: DashboardLayout
    @MainActor func restore(_ settings: DashboardPreferences) -> Bool {
      guard settings.stillSaved(applied) else { return false }
      settings.change { $0 = before }
      return settings.layout == before && settings.issue == nil
    }
  }

  @MainActor fileprivate static func apply(_ layout: DashboardLayout, to settings: DashboardPreferences) -> Undo? {
    let before = settings.layout
    guard layout.valid, LayoutFile(before) != LayoutFile(layout) else { return nil }
    settings.change { $0 = layout }
    guard settings.layout == layout, settings.issue == nil else { return nil }
    return Undo(before: before, applied: layout)
  }
}

@MainActor private struct LayoutBrowser: View {
  @ObservedObject var settings: DashboardPreferences
  @State private var preview: DashboardLayout?
  @State private var title = ""
  @State private var exportPill = false
  @State private var pillPreview: PortablePill?
  @State private var pillUndo: (before: PortablePill, applied: PortablePill)?
  @State private var undo: LayoutTransfer.Undo?
  @State private var status = ""

  private func select(_ layout: DashboardLayout, _ name: String, pill: PortablePill? = nil) {
    pillPreview = pill
    preview = layout
    title = name
    status = ""
  }

  private func load() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.resolvesAliases = false
    panel.prompt = "Preview"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let item = try LayoutFile.read(url)
      select(item.layout, "Imported layout", pill: item.pill)
    }
    catch {
      preview = nil
      pillPreview = nil
      status = "Couldn’t read this layout. Choose an Ops Local layout JSON file up to 4 KB."
    }
  }

  private func save() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Dashboard Layout.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let pill = exportPill ? QuotaDashboard.portablePill : nil
      guard !exportPill || pill != nil else {
        status = "Pill appearance unavailable. Uncheck the option to export only the dashboard."
        return
      }
      try LayoutFile(settings.layout, pill: pill).data().write(to: url, options: .atomic)
      status = "Current layout exported."
    } catch { status = "Couldn’t export this layout. Try a different location." }
  }

  private func applyPill(_ next: PortablePill) {
    guard let current = QuotaDashboard.portablePill else {
      status = "Pill settings unavailable. Appearance unchanged."
      return
    }
    if current == next { status = "This pill appearance is already active."; return }
    guard QuotaDashboard.applyPortablePill(next, replacing: current) else {
      status = "Couldn’t update pill settings. Check your saved preferences."
      return
    }
    pillUndo = (current, next)
    pillPreview = nil
    status = "Pill appearance applied. Dashboard settings unchanged."
  }

  private func undoPill() {
    guard let saved = pillUndo,
      QuotaDashboard.applyPortablePill(saved.before, replacing: saved.applied) else {
      status = "Couldn’t restore the pill. Its settings may have changed."
      return
    }
    pillUndo = nil
    status = "Previous pill appearance restored."
  }

  @ViewBuilder private var pillControls: some View {
    if let pill = pillPreview {
      let colors = pill.colors.keys.sorted().compactMap { key in
        pill.colors[key].map { key.capitalized + " " + $0 }
      }
      VStack(alignment: .leading, spacing: 5) {
        Text("Pill preview · \(pill.mode) · \(pill.theme) · \(pill.opacity)% opacity").bold()
        Text((pill.remaining ? "Remaining" : "Used") + " · " +
          (colors.isEmpty ? "Default colors" : colors.joined(separator: ", ")))
        Text("Apply separately. Visibility and position stay unchanged.").foregroundStyle(.secondary)
      }
    }
    if pillPreview != nil || pillUndo != nil {
      HStack {
        if pillUndo != nil { Button("Undo pill appearance", action: undoPill) }
        Spacer()
        if let pill = pillPreview { Button("Apply pill appearance") { applyPill(pill) } }
      }
    }
  }

  var body: some View {
    let layout = preview ?? settings.layout
    let unchanged = LayoutFile(layout) == LayoutFile(settings.layout)
    let home = layout.sections.filter { !(layout.hiddenHome ?? []).contains($0) }
    VStack(alignment: .leading, spacing: 14) {
      Text("Dashboard layouts").font(.title2.bold())
      Text("Share Home and Mac display choices. Collection, permissions, accounts and activity stay separate.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Menu("Preview preset") {
          ForEach(LayoutTransfer.presets, id: \.0) { item in
            Button(item.0) { select(item.1, item.0) }
          }
        }.fixedSize()
        Button("Import…", action: load)
        Spacer()
        Button("Export current…", action: save)
      }
      Toggle("Include pill appearance in export", isOn: $exportPill)
      GroupBox {
        VStack(alignment: .leading, spacing: 10) {
          Text(preview == nil ? "Current layout" : "Preview · " + title).font(.headline)
          Text(layout.homeList == true ? "Home · Single column" : "Home · Grid").bold()
          Text(home.joined(separator: " → "))
          Text("Mac · \(layout.columns) columns").bold()
          Text(layout.tiles.map(\.title).joined(separator: " → "))
          Text("Network \(layout.sent ? "sent" : "received") · AI connections \(layout.showAI ? "shown" : "hidden")")
            .foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
      }
      pillControls
      if !status.isEmpty { Text(status).fixedSize(horizontal: false, vertical: true) }
      else if preview != nil && unchanged { Text("This dashboard layout is already active.") }
      HStack {
        Button("Undo layout") {
          if undo?.restore(settings) == true {
            undo = nil
            preview = nil
            status = "Previous layout restored."
          } else { status = settings.issue ?? "The layout changed since it was applied." }
        }.disabled(undo?.applied != settings.layout)
        Spacer()
        Button("Clear preview") {
          preview = nil
          pillPreview = nil
          status = ""
        }.disabled(preview == nil && pillPreview == nil)
        Button("Apply layout") {
          guard let preview else { return }
          if let saved = LayoutTransfer.apply(preview, to: settings) {
            undo = saved
            self.preview = nil
            status = "Layout applied. Undo is available until the next layout change or quit."
          } else { status = settings.issue ?? "Layout unchanged." }
        }.disabled(unchanged).buttonStyle(.borderedProminent)
      }
    }.onChange(of: settings.layout) { _, current in
      if let undo, undo.applied != current {
        self.undo = nil
        status = "Layout changed elsewhere. Undo is no longer available."
      }
    }.padding(20).frame(width: 510).fixedSize(horizontal: false, vertical: true)
  }
}

#if OPS_TEST
extension LayoutTransfer {
  static func test() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let settings = DashboardPreferences(folder: folder)
    let url = folder.appendingPathComponent("layout.json")
    // Independent fixture from the dashboard-only format, before pill sharing.
    let previous = Data("""
      {"version":1,"order":[0,1,2,3,4,5,6,7],"hidden":[1],"columns":3,
       "showAI":false,"sent":true,"homeOrder":["AI sessions","Limits now","Git activity",
       "This Mac","App activity","Workflow results"],"hiddenHome":["Limits now"],"homeList":true}
      """.utf8)
    let dashboardOnly = try LayoutFile.decode(previous)
    precondition(dashboardOnly.pill == nil && dashboardOnly.layout.columns == 3 &&
      dashboardOnly.layout.hidden == [1] && dashboardOnly.layout.hiddenHome == ["Limits now"])
    for (_, preset) in presets {
      let bytes = try LayoutFile(preset).data()
      try bytes.write(to: url)
      let loaded = try LayoutFile.read(url)
      precondition(loaded.pill == nil && LayoutFile(loaded.layout) == LayoutFile(preset))
    }
    let before = settings.layout
    var custom = presets[0].1
    custom.order.swapAt(0, 1)
    custom.sent = true
    custom.hidden = [0]
    let bytes = try LayoutFile(custom).data()
    var object = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
    precondition(Set(object.keys) == ["version", "order", "hidden", "columns", "showAI",
      "sent", "homeOrder", "hiddenHome", "homeList"])
    let style: [String: Any] = ["mode": "Icons", "theme": "Dark", "opacity": 77,
      "colors": ["codex": "Teal", "claude": "Orange"], "remaining": true]
    let pill = try JSONDecoder().decode(PortablePill.self, from: JSONSerialization.data(withJSONObject: style))
    let portable = try LayoutFile(custom, pill: pill).data()
    let v2 = try JSONSerialization.jsonObject(with: portable) as! [String: Any]
    let appearance = v2["pill"] as! [String: Any]
    precondition(v2["version"] as? Int == 2 && Set(v2.keys) == Set(object.keys).union(["pill"]))
    precondition(Set(appearance.keys) == Set(style.keys))
    try portable.write(to: url)
    let loaded = try LayoutFile.read(url)
    precondition(loaded.pill == pill && LayoutFile(loaded.layout) == LayoutFile(custom))
    for (key, value) in [("origin", [1, 2] as Any), ("history", true), ("pill", true),
      ("mode", "Unknown"), ("theme", "custom"), ("opacity", 59), ("remaining", "yes"),
      ("order", ["codex"]), ("colors", ["private": "Blue"]), ("colors", ["codex": "/path"])] {
      var altered = style
      altered[key] = value
      var bad = v2
      bad["pill"] = altered
      let bytes = try JSONSerialization.data(withJSONObject: bad)
      precondition((try? LayoutFile.decode(bytes)) == nil)
    }
    var mismatched = v2
    mismatched["version"] = 1
    let downgrade = try JSONSerialization.data(withJSONObject: mismatched)
    precondition((try? LayoutFile.decode(downgrade)) == nil)
    let legacy = try LayoutFile.decode(bytes)
    precondition(legacy.pill == nil && LayoutFile(legacy.layout) == LayoutFile(custom))
    for (key, value) in [("version", 2 as Any), ("columns", 1), ("collector", true),
      ("hidden", [0, 0]), ("hidden", custom.order), ("hiddenHome", custom.sections),
      ("homeOrder", ["unknown"]), ("order", [1, 1]), ("showAI", "true")] {
      var invalid = object
      invalid[key] = value
      let data = try JSONSerialization.data(withJSONObject: invalid)
      precondition((try? LayoutFile.decode(data)) == nil)
    }
    object.removeValue(forKey: "sent")
    let incomplete = try JSONSerialization.data(withJSONObject: object)
    precondition((try? LayoutFile.decode(incomplete)) == nil)
    try (bytes + Data(repeating: 32, count: 4096)).write(to: url)
    precondition((try? LayoutFile.read(url)) == nil)
    try bytes.write(to: url)
    let link = folder.appendingPathComponent("link.json")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
    precondition((try? LayoutFile.read(link)) == nil)
    let candidate = try LayoutFile.read(url).layout
    precondition(settings.layout == before)
    let saved = apply(candidate, to: settings)
    precondition(DashboardPreferences(folder: folder).layout == candidate)
    precondition(saved?.restore(settings) == true && DashboardPreferences(folder: folder).layout == before)
    let stale = apply(candidate, to: settings)
    settings.change { $0.columns = 3 }
    precondition(stale?.restore(settings) == false && settings.layout.columns == 3)
    let diskUndo = apply(before, to: settings)
    let other = DashboardPreferences(folder: folder)
    other.change { $0.columns = 2 }
    precondition(diskUndo?.restore(settings) == false)
    precondition(DashboardPreferences(folder: folder).layout.columns == 2 && settings.layout == before)
    // Even if the applied layout is the default, a failed read is not a match.
    let file = folder.appendingPathComponent("dashboard.json")
    let malformed = Data("invalid".utf8)
    try malformed.write(to: file)
    precondition(diskUndo?.restore(settings) == false && (try? Data(contentsOf: file)) == malformed)
    try FileManager.default.removeItem(at: file)
    precondition(diskUndo?.restore(settings) == false && !FileManager.default.fileExists(atPath: file.path))
    let missing = DashboardPreferences(folder: folder.appendingPathComponent("absent"))
    precondition(apply(candidate, to: missing) == nil && missing.layout == before)
    print("Dashboard v1, optional pill appearance v2, validation, presets, persistence and guarded undo passed")
  }
}
#endif
