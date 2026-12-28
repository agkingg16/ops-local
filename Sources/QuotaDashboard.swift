import AppKit
import SwiftUI

// Store only fixed provider keys, limit durations and numeric observations.
// The native menu and history never initiate CLI calls.
enum QuotaSource: String, CaseIterable, Codable, Identifiable {
  case codex, claude, gemini
  var id: String { rawValue }
  var title: String {
    switch self {
    case .codex: return "Codex"
    case .claude: return "Claude"
    case .gemini: return "Gemini"
    }
  }
  var color: Color {
    switch self {
    case .codex: return .blue
    case .claude: return .orange
    case .gemini: return .purple
    }
  }
}

private enum Limit: Int, Codable, CaseIterable {
  case short = 300, week = 10080
  var title: String { self == .short ? "5-hour" : "Weekly" }
}

private struct Observation: Codable, Equatable {
  let provider: QuotaSource
  let limit: Limit
  let at: Date
  let percent: Double
  let reset: Date?

  func current(_ now: Date) -> Bool {
    (0..<900).contains(now.timeIntervalSince(at)) && (reset.map { $0 > now } ?? true)
  }

  static func read(_ provider: QuotaSource, usage: CodexUsage, now: Date) -> [Self] {
    guard usage.isCurrent(at: now) else { return [] }
    return Limit.allCases.compactMap { limit in
      let expected = provider == .gemini
        ? "Gemini · " + limit.title
        : limit.title + " limit"
      let windows = usage.windows.filter { $0.windowMinutes == limit.rawValue && $0.label == expected }
      guard windows.count == 1, let window = windows.first,
        (0...100).contains(window.usedPercent),
        window.resetsAt.map({ $0 > now }) ?? true else { return nil }
      return Self(provider: provider, limit: limit, at: usage.observedAt,
                  percent: window.usedPercent, reset: window.resetsAt)
    }
  }
}

private enum QuotaPeriod: String, CaseIterable {
  case day = "24 hours", week = "7 days", month = "30 days"
  var bins: Int {
    switch self { case .day: return 24; case .week: return 7; case .month: return 30 }
  }
  var seconds: Double { self == .day ? 3600 : 86400 }
}

// Per-hour high water marks, anchored to Unix hours. A gap stays nil.
// Peak percentages from successive checks never become a cumulative total.
private struct QuotaHistory {
  static let maxRows = 6 * 720
  var rows = [Observation]()

  static func hour(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / 3600) }

  mutating func update(_ input: [Observation], now: Date) {
    let end = Self.hour(now)
    rows.removeAll { point in
      !(0...253402300799).contains(point.at.timeIntervalSince1970)
        || point.at > now || Self.hour(point.at) <= end - 720
        || !(0...100).contains(point.percent)
    }
    for point in input where point.current(now) {
      if let index = rows.lastIndex(where: {
        $0.provider == point.provider && $0.limit == point.limit && Self.hour($0.at) == Self.hour(point.at)
      }) {
        if point.percent > rows[index].percent { rows[index] = point }
      } else if Self.hour(point.at) > end - 720 {
        rows.append(point)
      }
    }
  }

  func peaks(_ provider: QuotaSource, limit: Limit, period: QuotaPeriod, now: Date) -> [Double?] {
    var values = [Double?](repeating: nil, count: period.bins)
    let last = Self.hour(now)
    let step = period == .day ? 1 : 24
    for row in rows where row.provider == provider && row.limit == limit && row.at <= now {
      let i = period.bins - 1 - (last - Self.hour(row.at)) / step
      if values.indices.contains(i) { values[i] = max(values[i] ?? 0, row.percent) }
    }
    return values
  }
}

private struct QuotaSettings: Codable {
  var history = false
  var pill = false
  var limit: Limit = .week
}

private func privateQuotaFile<T: Decodable>(_ type: T.Type, at url: URL, maxBytes: Int) throws -> T? {
  let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
  guard fd >= 0 else {
    if errno == ENOENT { return nil }
    throw CocoaError(.fileReadNoPermission)
  }
  defer { close(fd) }
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
    info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
    (1...maxBytes).contains(Int(info.st_size)),
    let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: maxBytes),
    bytes.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
  return try JSONDecoder().decode(type, from: bytes)
}

@MainActor
private final class QuotaModel: ObservableObject {
  private let file: URL
  private let config: URL
  private var readable = true
  private var healthy = true
  @Published private(set) var history = QuotaHistory()
  @Published private(set) var settings = QuotaSettings()
  @Published private(set) var current = [QuotaSource: [Observation]]()
  @Published private(set) var failed = Set<QuotaSource>()
  @Published var period: QuotaPeriod = .week
  @Published private(set) var now = Date()
  @Published private(set) var errorMessage = ""

  init(_ profile: URL) {
    file = profile.appendingPathComponent("quota-history.json")
    config = profile.appendingPathComponent("quota-display.json")
    do {
      settings = try privateQuotaFile(QuotaSettings.self, at: config, maxBytes: 1024) ?? QuotaSettings()
    } catch {
      readable = false
      errorMessage = "Couldn’t read quota-display.json. Existing files were left untouched."
      return
    }
    guard settings.history else {
      if FileManager.default.fileExists(atPath: file.path) {
        needsClear = true
        errorMessage = "Recording is off. A previous quota file still exists in this profile."
      }
      return
    }
    do {
      let stored = try privateQuotaFile([Observation].self, at: file, maxBytes: 1048576) ?? []
      guard stored.count <= QuotaHistory.maxRows else { throw CocoaError(.fileReadCorruptFile) }
      var seen = Set<String>()
      for item in stored {
        guard (0...253402300799).contains(item.at.timeIntervalSince1970),
              (0...100).contains(item.percent),
              seen.insert("\(item.provider.rawValue)-\(item.limit.rawValue)-\(QuotaHistory.hour(item.at))").inserted
        else { throw CocoaError(.fileReadCorruptFile) }
      }
      history.rows = stored
      recordHistory([])
    } catch {
      healthy = false
      errorMessage = "Couldn’t read quota-history.json. Turn history off to clear it and start over."
    }
  }

  func change(_ modify: (inout QuotaSettings) -> Void) {
    guard readable else { return }
    var next = settings
    modify(&next)
    guard !next.history || !needsClear else { return }
    // Stop in memory first. A failed preferences write must not allow new
    // observations to be saved after the user explicitly stopped recording.
    if settings.history && !next.history {
      settings = next
      clearSaved()
      return
    }
    do {
      try JSONEncoder().encode(next).write(to: config, options: .atomic)
      now = Date()
      let starting = !settings.history && next.history
      settings = next
      if healthy && !needsClear { errorMessage = "" }
      if starting { recordHistory(current.values.flatMap { $0 }) }
    } catch { errorMessage = "Couldn’t update quota settings. Check the profile folder." }
  }

  @Published private(set) var needsClear = false

  func clearSaved() {
    guard !settings.history else { return }
    history = QuotaHistory()
    do {
      try JSONEncoder().encode(settings).write(to: config, options: .atomic)
    } catch {
      healthy = false
      needsClear = true
      errorMessage = "Recording paused for this session. Couldn’t save the off setting or clear saved peaks. Retry before quitting."
      return
    }
    needsClear = unlink(file.path) != 0 && errno != ENOENT
    healthy = !needsClear
    errorMessage = needsClear ? "Recording stopped. Couldn’t remove quota-history.json." : ""
  }

  private func recordHistory(_ input: [Observation]) {
    guard settings.history, healthy else { return }
    var updated = history
    updated.update(input, now: now)
    guard updated.rows != history.rows else { return }
    do {
      try JSONEncoder().encode(updated.rows).write(to: file, options: .atomic)
      history = updated
      errorMessage = ""
    } catch { errorMessage = "Couldn’t save quota history. Check the profile folder." }
  }

  func record(_ source: QuotaSource, _ usage: CodexUsage, at stamp: Date = Date()) {
    now = stamp
    let points = Observation.read(source, usage: usage, now: now)
    current[source] = points
    failed.remove(source)
    recordHistory(points)
  }

  func invalidate(_ source: QuotaSource) {
    current[source] = nil
    failed.insert(source)
  }

  func timelinePeaks(from: Date, to: Date) -> [Int: [String: Double]]? {
    guard settings.history, healthy, readable, from < to else { return nil }
    var result: [Int: [String: Double]] = [:]
    let cutoff = QuotaHistory.hour(Date()) - 720
    for point in history.rows where point.limit == .week && point.at >= from && point.at < to
      && QuotaHistory.hour(point.at) > cutoff && point.at <= Date() {
      let minute = Int(point.at.timeIntervalSince1970) / 60
      result[minute, default: [:]][point.provider.title] = point.percent
    }
    return result
  }

  func advanceClock() { now = Date() }

  func tick() {
    now = Date()
    if let usage = ClaudeStatus.latest() {
      record(.claude, usage)
    } else {
      current[.claude] = nil
      recordHistory([])
    }
  }

  func latest(_ source: QuotaSource) -> Observation? {
    current[source]?.first { $0.limit == settings.limit && $0.current(now) }
  }
}

private func quotaValue(_ percent: Double) -> String {
  if percent > 0 && percent < 0.1 { return "<0.1%" }
  if percent < 100 && percent > 99.9 { return ">99.9%" }
  return String(format: percent.rounded() == percent ? "%.0f%%" : "%.1f%%", percent)
}

private struct QuotaChart: View {
  let source: QuotaSource
  let values: [Double?]
  let now: Date
  let period: QuotaPeriod

  private func stamp(_ index: Int) -> String {
    let start = Date(timeIntervalSince1970: Double(QuotaHistory.hour(now)) * 3600 + 3600
      - Double(values.count - index) * period.seconds)
    let end = min(now, start.addingTimeInterval(period.seconds))
    return "\(start.formatted(date: .abbreviated, time: .shortened)) – \(end.formatted(date: .abbreviated, time: .shortened))"
  }

  var body: some View {
    HStack(alignment: .bottom, spacing: 3) {
      ForEach(values.indices, id: \.self) { i in
        let caption = values[i].map(quotaValue) ?? "No reading"
        let detail = stamp(i) + " · " + caption
        ZStack(alignment: .bottom) {
          RoundedRectangle(cornerRadius: 3).fill(.secondary.opacity(0.09))
          if let percent = values[i] {
            RoundedRectangle(cornerRadius: 3).fill(source.color)
              .frame(height: max(2, percent * 0.42))
          }
        }
        .frame(maxWidth: .infinity).frame(height: 42)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail)
        .help(detail)
      }
    }
  }
}

private struct QuotaPanel: View {
  @ObservedObject var model: QuotaModel
  @State private var confirmDisable = false

  private func provider(_ source: QuotaSource) -> some View {
    let values = model.history.peaks(source, limit: model.settings.limit, period: model.period, now: model.now)
    let present = values.compactMap { $0 }
    return VStack(alignment: .leading, spacing: 7) {
      HStack {
        Circle().fill(source.color).frame(width: 9, height: 9).accessibilityHidden(true)
        Text(source == .claude ? "Claude Code" : source.title).font(.headline)
        Spacer()
        if let point = model.latest(source) {
          Text(quotaValue(point.percent) + " used").bold().monospacedDigit()
          Text(point.at.formatted(date: .omitted, time: .shortened))
            .font(.callout).foregroundStyle(.secondary)
        } else {
          Text(model.failed.contains(source) ? "Recheck needed" : "No current reading")
            .font(.callout).foregroundStyle(.secondary)
        }
      }
      if let point = model.latest(source), let reset = point.reset {
        Text("Resets " + reset.formatted(date: .abbreviated, time: .shortened))
          .font(.caption).foregroundStyle(.secondary)
      }
      if model.settings.history {
        if let peak = present.max() {
          QuotaChart(source: source, values: values, now: model.now, period: model.period)
          HStack {
            Text("Observed peak \(quotaValue(peak))")
            Spacer()
            Text("\(present.count) of \(values.count) intervals sampled")
          }.font(.caption).foregroundStyle(.secondary)
        } else {
          Text("No saved readings for this period.").font(.callout).foregroundStyle(.secondary)
        }
      }
    }.padding(13).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("AI usage").font(.largeTitle.bold())
        Button("Connections…") { Dashboard.openConnections() }
          .help("Show provider checks on the dashboard")
        Spacer()
        Toggle("Floating pill", isOn: Binding(get: { model.settings.pill }, set: { enabled in
          model.change { $0.pill = enabled }
          QuotaDashboard.syncPill()
        })).toggleStyle(.switch)
      }
      HStack {
        Picker("Limit", selection: Binding(get: { model.settings.limit }, set: { choice in
          model.change { $0.limit = choice }
        })) {
          ForEach(Limit.allCases, id: \.self) { value in Text(value.title).tag(value) }
        }.pickerStyle(.segmented).frame(width: 225)
        Spacer()
        if model.settings.history {
          Picker("Period", selection: $model.period) {
            ForEach(QuotaPeriod.allCases, id: \.self) { value in Text(value.rawValue).tag(value) }
          }.pickerStyle(.segmented).labelsHidden().frame(width: 237)
        }
      }
      if !model.errorMessage.isEmpty {
        Text(model.errorMessage).foregroundStyle(.orange).font(.callout)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(QuotaSource.allCases) { source in provider(source) }
          Text("Primary limits only. Check Codex or Antigravity on the dashboard. Claude Code uses your local status line. Current readings expire after 15 minutes or at reset.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          if model.settings.history {
            Text("Bars show the highest percentage seen in each interval, including the current partial hour. Gaps mean no reading. Peaks do not measure tokens or spending. Account switches share this profile’s history.")
              .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      Divider()
      Toggle("Keep 30 days of quota peaks in this profile", isOn: Binding(
        get: { model.settings.history },
        set: { enabled in
          if enabled { model.change { $0.history = true } }
          else { confirmDisable = true }
        }))
      .disabled(model.needsClear)
      if model.needsClear {
        Button("Retry clearing saved peaks") { model.clearSaved() }
      }
      Text("Only provider, window, percentage and timing are saved. Turning this off clears the saved peaks.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .padding(20)
    .alert("Stop recording and clear saved peaks?", isPresented: $confirmDisable) {
      Button("Clear and stop", role: .destructive) { model.change { $0.history = false } }
      Button("Cancel", role: .cancel) {}
    } message: { Text("Only this profile’s quota history is affected.") }
  }
}

// Borderless status panels have no title bar. Reserve a native drag surface
// instead of relying on clicks passing through SwiftUI button hit testing.
private struct QuotaHandle: NSViewRepresentable {
  final class Handle: NSView {
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  }
  func makeNSView(context: Context) -> Handle { Handle() }
  func updateNSView(_ view: Handle, context: Context) {}
}

private struct QuotaPill: View {
  @ObservedObject var model: QuotaModel

  var body: some View {
    HStack(spacing: 11) {
      Image(systemName: "circle.grid.2x2.fill").foregroundStyle(.secondary)
        .frame(width: 18, height: 30).overlay(QuotaHandle()).help("Drag to move")
      Button(action: QuotaDashboard.show) {
        HStack(spacing: 12) {
          Text(model.settings.limit == .week ? "7d" : "5h").foregroundStyle(.secondary)
          ForEach(QuotaSource.allCases) { source in
            let value = model.latest(source).map { quotaValue($0.percent) } ?? "—"
            HStack(spacing: 5) {
              Circle().fill(source.color).frame(width: 7, height: 7)
              Text(source.title)
              Text(value).monospacedDigit().bold()
            }
          }
        }
      }.help("Open AI usage · A dash means no current reading")
      Button {
        model.change { $0.pill = false }
        QuotaDashboard.syncPill()
      } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
        .accessibilityLabel("Hide floating pill")
    }
    .font(.system(size: 11, weight: .medium)).buttonStyle(.plain)
    .padding(.horizontal, 12).frame(height: 36)
    .background(.regularMaterial, in: Capsule())
    .overlay(Capsule().strokeBorder(.secondary.opacity(0.3)))
    .fixedSize()
  }
}

// All file reads are bounded and local. The timer never resolves provider tools.
@MainActor
enum QuotaDashboard {
  private static var model: QuotaModel?
  private static var window: NSWindow?
  private static var pill: NSPanel?
  private static var timer: Timer?
  private static var expiry: Timer?

  private static func scheduleExpiry() {
    expiry?.invalidate()
    guard let model else { return }
    let now = Date()
    let deadlines = model.current.values.flatMap { $0 }.map {
      min($0.at.addingTimeInterval(900), $0.reset ?? .distantFuture)
    }
    guard let next = deadlines.filter({ $0 > now }).min() else { return }
    let wake = Timer(fire: next, interval: 0, repeats: false) { _ in
      Task { @MainActor in
        model.advanceClock()
        scheduleExpiry()
      }
    }
    RunLoop.main.add(wake, forMode: .common)
    expiry = wake
  }

  // Return only recorded weekly peaks, never inferred provider activity.
  static func peaks(from: Date, to: Date) -> [Int: [String: Double]]? {
    guard let model else { return nil }
    return model.timelinePeaks(from: from, to: to)
  }

  static func start() {
    guard model == nil else { return }
    let state = QuotaModel(liveState)
    model = state
    state.tick()
    syncPill()
    scheduleExpiry()
    let poll = Timer(timeInterval: 60, repeats: true) { _ in
      Task { @MainActor in
        guard let model, model.settings.history || model.settings.pill || window?.isVisible == true else { return }
        model.tick()
        scheduleExpiry()
      }
    }
    RunLoop.main.add(poll, forMode: .common)
    timer = poll
  }

  static func record(_ provider: QuotaSource, _ usage: CodexUsage) {
    model?.record(provider, usage)
    scheduleExpiry()
  }

  static func failed(_ provider: QuotaSource) {
    model?.invalidate(provider)
  }

  static func show() {
    guard let model else { return }
    model.tick()
    scheduleExpiry()
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 590, height: 690),
          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
      panel.title = profileName.map { "AI usage · \($0)" } ?? "AI usage · Ops Local"
      panel.isReleasedWhenClosed = false
      panel.isRestorable = false
      let host = NSHostingView(rootView: QuotaPanel(model: model))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width: 540, height: 460)
      panel.setContentSize(NSSize(width: 590, height: 690))
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  fileprivate static func syncPill() {
    guard let model, model.settings.pill else {
      pill?.orderOut(nil)
      return
    }
    model.tick()
    scheduleExpiry()
    if pill == nil {
      let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 960, height: 720)
      let panel = NSPanel(contentRect: NSRect(x: frame.maxX - 458, y: frame.maxY - 56, width: 440, height: 36),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      panel.level = .floating
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      panel.isRestorable = false
      panel.isOpaque = false
      panel.backgroundColor = .clear
      panel.hidesOnDeactivate = false
      panel.isMovableByWindowBackground = true
      panel.title = "Ops Local quota"
      let host = NSHostingView(rootView: QuotaPill(model: model))
      host.sizingOptions = []
      panel.contentView = host
      pill = panel
    }
    pill?.orderFrontRegardless()
  }

  #if OPS_TEST
  static func test() {
    do { try testHistory() } catch { fatalError("Quota dashboard fixture failed") }
  }

  private static func testHistory() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fs = FileManager.default
    try fs.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fs.removeItem(at: folder) }
    let file = folder.appendingPathComponent("quota-history.json")
    let current = QuotaModel(folder)
    let date = Date().addingTimeInterval(-5)
    func usage(_ pct: Double, offset: Double = 0, label: String = "Weekly limit") -> CodexUsage {
      let at = date.addingTimeInterval(offset)
      return CodexUsage(windows: [CodexWindow(label: label, usedPercent: pct,
        resetsAt: at.addingTimeInterval(30), windowMinutes: 10080)], observedAt: at, resetCredits: 44)
    }
    current.record(.codex, usage(0), at: date)
    precondition(current.latest(.codex)?.percent == 0)
    precondition(!fs.fileExists(atPath: file.path) && !current.settings.pill)
    precondition(current.timelinePeaks(from: date, to: date.addingTimeInterval(1)) == nil)
    current.change { $0.history = true }
    current.record(.codex, usage(55), at: date)
    current.record(.codex, usage(30), at: date)
    precondition(current.history.rows.count == 1 && current.history.rows[0].percent == 55)
    let peaks = current.timelinePeaks(from: date, to: date.addingTimeInterval(1))
    precondition(peaks?[Int(date.timeIntervalSince1970) / 60]?["Codex"] == 55)
    precondition(current.timelinePeaks(from: date.addingTimeInterval(-1), to: date)?.isEmpty == true)
    current.record(.gemini, usage(85, label: "Claude & GPT · Weekly"), at: date)
    current.record(.codex, usage(95, label: "private-identifier"), at: date)
    precondition(current.history.rows.count == 1)
    current.record(.codex, usage(45), at: date)
    current.invalidate(.codex)
    precondition(current.latest(.codex) == nil && current.failed.contains(.codex))
    current.record(.codex, usage(99, offset: -100), at: date)
    precondition(current.latest(.codex) == nil)
    current.record(.codex, usage(101), at: date)
    precondition(current.latest(.codex) == nil)
    let stored = try Data(contentsOf: file)
    precondition(!String(decoding: stored, as: UTF8.self).contains("private-identifier"))
    let restored = QuotaModel(folder)
    precondition(restored.settings.history && restored.history.rows.count == 1)
    precondition(restored.latest(.codex) == nil)
    let older = date.addingTimeInterval(-25 * 3600)
    var history = QuotaHistory()
    history.update(Observation.read(.codex, usage: usage(0, offset: -25 * 3600), now: older), now: older)
    history.update(Observation.read(.codex, usage: usage(5), now: date), now: date)
    for range in QuotaPeriod.allCases {
      let points = history.peaks(.codex, limit: .week, period: range, now: date)
      precondition(points.count == range.bins)
      precondition(points.compactMap { $0 } == (range == .day ? [5] : [0, 5]))
      precondition(history.peaks(.codex, limit: .short, period: range, now: date).allSatisfy { $0 == nil })
    }
    history.update([], now: date.addingTimeInterval(721 * 3600))
    precondition(history.rows.isEmpty)
    let other = QuotaModel(folder.appendingPathComponent("another-profile"))
    precondition(!other.settings.history && other.history.rows.isEmpty)
    for source in QuotaSource.allCases {
      let label = source == .gemini ? "Gemini · Weekly" : "Weekly limit"
      current.record(source, usage(99.99, label: label), at: date)
      precondition(current.latest(source)?.percent == 99.99)
    }
    let pillView = NSHostingView(rootView: QuotaPill(model: current))
    precondition(pillView.fittingSize.width <= 440 && pillView.fittingSize.height <= 36)
    let attributes = try fs.attributesOfItem(atPath: file.path)
    precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let host = NSHostingView(rootView: QuotaPanel(model: restored))
    host.sizingOptions = []
    host.frame = NSRect(x: 0, y: 0, width: 540, height: 540)
    host.layoutSubtreeIfNeeded()
    restored.change { $0.history = false }
    precondition(!fs.fileExists(atPath: file.path) && restored.history.rows.isEmpty)
    try Data("bad".utf8).write(to: file, options: .atomic)
    current.change { $0.history = true }
    let malformed = QuotaModel(folder)
    precondition(!malformed.errorMessage.isEmpty && malformed.history.rows.isEmpty)
    let unchanged = try Data(contentsOf: file)
    precondition(unchanged == Data("bad".utf8))
    try fs.removeItem(at: file)
    try fs.createDirectory(at: file, withIntermediateDirectories: false)
    malformed.change { $0.history = false }
    precondition(malformed.needsClear && !malformed.settings.history)
    let stopped = QuotaModel(folder)
    precondition(!stopped.settings.history && stopped.needsClear)
    try fs.removeItem(at: file)
    stopped.clearSaved()
    precondition(!stopped.needsClear && stopped.history.rows.isEmpty)
    // A broken preference destination cannot silently re-enable writes.
    stopped.change { $0.history = true }
    stopped.record(.codex, usage(24), at: date)
    let beforeStop = try Data(contentsOf: file)
    let config = folder.appendingPathComponent("quota-display.json")
    try fs.removeItem(at: config)
    try fs.createDirectory(at: config, withIntermediateDirectories: false)
    stopped.change { $0.history = false }
    precondition(stopped.needsClear && !stopped.settings.history && stopped.history.rows.isEmpty)
    stopped.record(.codex, usage(92), at: date)
    stopped.change { $0.history = true }
    let afterStop = try Data(contentsOf: file)
    precondition(beforeStop == afterStop && !stopped.settings.history)
    try fs.removeItem(at: config)
    stopped.clearSaved()
    precondition(!stopped.needsClear && !fs.fileExists(atPath: file.path))
    precondition(!QuotaModel(folder).settings.history)
    print("AI usage passed opt-in, numeric-only storage, primary limits, peaks, expiry, failure, gaps, clearing and 30-day retention checks.")
  }
  #endif
}
