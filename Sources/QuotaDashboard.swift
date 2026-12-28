import AppKit
import SwiftUI

// Store only fixed provider keys, limit durations and numeric observations.
// The native menu and history never initiate CLI calls.
enum QuotaSource: String, CaseIterable, Codable, Identifiable {
  case codex, claude, gemini, duet
  var id: String { rawValue }
  var title: String {
    switch self {
    case .codex: return "Codex"
    case .claude: return "Claude"
    case .gemini: return "Gemini"
    case .duet: return "Duet"
    }
  }
  var color: Color {
    switch self {
    case .codex: return .blue
    case .claude: return .orange
    case .gemini: return .purple
    case .duet: return .teal
    }
  }
}

private enum Limit: Int, Codable, CaseIterable {
  case short = 300, day = 1440, week = 10080, thirtyDays = 43200
  var title: String {
    switch self { case .short: return "5-hour"; case .day: return "Daily"; case .week: return "Weekly"; case .thirtyDays: return "30-day" }
  }
  var abbreviation: String {
    switch self { case .short: return "5h"; case .day: return "1d"; case .week: return "7d"; case .thirtyDays: return "30d" }
  }
}

private struct Observation: Codable, Equatable {
  let provider: QuotaSource
  let limit: Limit
  let at: Date
  let percent: Double
  let reset: Date?

  var expires: Date { min(at.addingTimeInterval(900), reset ?? .distantFuture) }
  func current(_ now: Date) -> Bool {
    at <= now && now < expires
  }

  static func read(_ provider: QuotaSource, usage: CodexUsage, now: Date) -> [Self] {
    guard usage.observedAt <= now else { return [] }
    return Limit.allCases.compactMap { limit in
      guard provider != .duet || limit == .week else { return nil }
      let expected = provider == .gemini
        ? "Gemini · " + limit.title
        : limit.title + " limit"
      let windows = usage.windows.filter { window in
        let extra = (limit == .day || limit == .thirtyDays) && window.label == "\(limit.rawValue)-minute limit"
        return window.windowMinutes == limit.rawValue && (window.label == expected || extra)
      }
      guard windows.count == 1, let window = windows.first,
        (0...100).contains(window.usedPercent),
        window.resetsAt.map({ (0...253402300799).contains($0.timeIntervalSince1970) }) ?? true else { return nil }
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
  static let maxRows = QuotaSource.allCases.count * Limit.allCases.count * 720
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

private enum PillMode: String, Codable, CaseIterable {
  case icons = "Icons", compact = "Compact", expanded = "Expanded"
  var cellWidth: CGFloat {
    switch self { case .icons: return 30; case .compact: return 89; case .expanded: return 139 }
  }
  var height: CGFloat { self == .expanded ? 56 : 36 }
}

private enum PillTheme: String, Codable, CaseIterable {
  case system = "System", light = "Light", dark = "Dark"
  var appearance: NSAppearance? {
    switch self {
    case .system: return nil
    case .light: return NSAppearance(named: .aqua)
    case .dark: return NSAppearance(named: .darkAqua)
    }
  }
}

private enum PillInk: String, Codable, CaseIterable {
  case blue = "Blue", violet = "Violet", orange = "Orange", pink = "Pink", green = "Green", teal = "Teal"
  var color: Color {
    switch self {
    case .blue: return .blue
    case .violet: return .purple
    case .orange: return .orange
    case .pink: return .pink
    case .green: return .green
    case .teal: return .teal
    }
  }
}

// Small symbols and thin arcs need stronger contrast than the default
// light appearance accent colors. Keep each selected hue in both schemes.
private extension PillInk {
  func gaugeColor(_ scheme: ColorScheme) -> Color {
    let pair: (light: Int, dark: Int)
    switch self {
    case .blue: pair = (0x0057B7, 0x70BCFF)
    case .violet: pair = (0x7232AC, 0xC79AFF)
    case .orange: pair = (0x9C4700, 0xFFAF57)
    case .pink: pair = (0xAC1759, 0xFF88B5)
    case .green: pair = (0x14682F, 0x69DD87)
    case .teal: pair = (0x006364, 0x53D7D8)
    }
    let rgb = scheme == .dark ? pair.dark : pair.light
    return Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                 blue: Double(rgb & 255) / 255)
  }
}

private extension QuotaSource {
  var symbol: String {
    switch self {
    case .codex: return "terminal.fill"
    case .claude: return "sun.max.fill"
    case .gemini: return "sparkles"
    case .duet: return "bubble.left.and.bubble.right.fill"
    }
  }
  var caption: String {
    switch self {
    case .claude: return "Claude Code"
    case .gemini: return "Gemini via Antigravity"
    case .duet: return "Claude Duet"
    case .codex: return "Codex"
    }
  }
  var defaultInk: PillInk {
    switch self {
    case .codex: return .blue
    case .claude: return .orange
    case .gemini: return .violet
    case .duet: return .teal
    }
  }
}

// Appearance only. Never export visibility, collection, warning settings,
// observed readings, placement or profile-specific window choices.
struct PortablePill: Codable, Equatable {
  let mode, theme: String
  let opacity: Int
  let remaining: Bool
  let colors: [String: String]

  var valid: Bool {
    PillMode(rawValue: mode) != nil && PillTheme(rawValue: theme) != nil
      && (60...100).contains(opacity)
      && colors.allSatisfy { QuotaSource(rawValue: $0.key) != nil && PillInk(rawValue: $0.value) != nil }
  }
}

private struct PillDesign: Codable, Equatable {
  var portable: PortablePill {
    PortablePill(mode: mode.rawValue, theme: theme.rawValue, opacity: opacity,
                 remaining: remaining, colors: colors.mapValues(\.rawValue))
  }
  var showLocal = false
  var order: [QuotaSource] = [.codex, .claude, .gemini]
  var mode = PillMode.compact
  var theme = PillTheme.system
  var colors: [String: PillInk] = [:]
  var windows: [String: Limit] = [:]
  var highest = Set<QuotaSource>()
  // Durations are positive. Reserve -1 for the shared default and 0 for automatic selection.
  func selection(for source: QuotaSource) -> Int {
    highest.contains(source) ? 0 : windows[source.rawValue]?.rawValue ?? -1
  }
  mutating func select(_ minutes: Int, for source: QuotaSource) {
    highest.remove(source)
    if minutes == 0 { highest.insert(source) }
    windows[source.rawValue] = Limit(rawValue: minutes)
  }
  var remaining = false
  var floating = true
  var opacity = 95
  var warning = 80
  var origin: CGPoint?
  init() {}

  private enum CodingKeys: String, CodingKey {
    case order, mode, theme, colors, windows, highest, showLocal, remaining, floating, opacity, warning, origin
  }

  // Migrate missing appearance fields while still rejecting corrupt values.
  // A profile's history and pill opt-ins are decoded separately and never inferred.
  init(from decoder: Decoder) throws {
    let box = try decoder.container(keyedBy: CodingKeys.self)
    if box.contains(.showLocal) { showLocal = try box.decode(Bool.self, forKey: .showLocal) }
    if box.contains(.order) { order = try box.decode([QuotaSource].self, forKey: .order) }
    if box.contains(.mode) { mode = try box.decode(PillMode.self, forKey: .mode) }
    if box.contains(.theme) { theme = try box.decode(PillTheme.self, forKey: .theme) }
    if box.contains(.colors) { colors = try box.decode([String:PillInk].self, forKey: .colors) }
    highest = try box.decodeIfPresent(Set<QuotaSource>.self, forKey: .highest) ?? []
    if box.contains(.windows) { windows = try box.decode([String:Limit].self, forKey: .windows) }
    if box.contains(.remaining) { remaining = try box.decode(Bool.self, forKey: .remaining) }
    if box.contains(.floating) { floating = try box.decode(Bool.self, forKey: .floating) }
    if box.contains(.opacity) { opacity = try box.decode(Int.self, forKey: .opacity) }
    if box.contains(.warning) { warning = try box.decode(Int.self, forKey: .warning) }
    origin = try box.decodeIfPresent(CGPoint.self, forKey: .origin)
  }

  var valid: Bool {
    (showLocal || !order.isEmpty) && Set(order).count == order.count && (60...100).contains(opacity)
      && (1...100).contains(warning) && colors.keys.allSatisfy { QuotaSource(rawValue: $0) != nil }
      && windows.allSatisfy { key, limit in
        guard let source = QuotaSource(rawValue: key) else { return false }
        return !highest.contains(source) && (source != .duet || limit == .week)
      }
      && (origin.map { $0.x.isFinite && $0.y.isFinite && abs($0.x) < 100000 && abs($0.y) < 100000 } ?? true)
  }
  func ink(_ source: QuotaSource) -> PillInk { colors[source.rawValue] ?? source.defaultInk }
  var localWidth: CGFloat {
    switch mode { case .icons: return 32; case .compact: return 160; case .expanded: return 185 }
  }
  var size: NSSize {
    let base: CGFloat = order.isEmpty ? 74 : 104
    let local = showLocal ? localWidth + 4 : 0
    return NSSize(width: base + local + CGFloat(order.count) * (mode.cellWidth + 4), height: mode.height)
  }
  func frame(visible: [CGRect]) -> CGRect {
    let fitting = visible.filter { $0.width >= size.width && $0.height >= size.height }
    let options = fitting.isEmpty ? visible : fitting
    let preferred = options.first ?? CGRect(x: 0, y: 0, width: 960, height: 720)
    let point = origin ?? CGPoint(x: preferred.maxX - size.width - 16, y: preferred.maxY - size.height - 16)
    // A drag across a display boundary can leave the origin on the old
    // display or in a Dock inset. Keep the display containing most of the pill.
    let desired = CGRect(origin: point, size: size)
    var screen = preferred
    var largest: CGFloat = 0
    for candidate in options {
      let overlap = candidate.intersection(desired)
      if !overlap.isNull && overlap.width * overlap.height > largest {
        largest = overlap.width * overlap.height
        screen = candidate
      }
    }
    let bounded = CGPoint(x: max(screen.minX, min(screen.maxX - size.width, point.x)),
                          y: max(screen.minY, min(screen.maxY - size.height, point.y)))
    return CGRect(origin: bounded, size: size)
  }
}

private extension Observation {
  func countdown(_ now: Date) -> String {
    guard let reset else { return "Reset unknown" }
    guard reset > now else { return "Reset due" }
    if percent == 0 && limit == .short && abs(reset.timeIntervalSince(at) - 18000) < 120 {
      return "Rolling reset"
    }
    let minutes = Int(min(1000000, ceil(reset.timeIntervalSince(now) / 60)))
    if minutes < 60 { return "\(minutes)m to reset" }
    if minutes >= 1440 { return "\(minutes / 1440)d \((minutes % 1440) / 60)h to reset" }
    return "\(minutes / 60)h \(minutes % 60)m to reset"
  }

  // A linear weekly pace uses one current observation with an explicit
  // reset and at least 24 hours elapsed. Never add quota percentages.
  func pace(_ now: Date) -> String? {
    guard limit == .week, provider != .duet, current(now), let reset, percent > 0, percent < 100 else { return nil }
    let window = Double(limit.rawValue) * 60
    let elapsed = window - reset.timeIntervalSince(at)
    guard elapsed >= 86400, elapsed < window else { return nil }
    let projected = percent * window / elapsed
    if projected == 100 { return "At this pace you may reach the limit at reset." }
    if projected > 100 { return "At this pace you may run out before reset." }
    return "At this pace · about \(quotaValue(projected)) used by reset."
  }
}

private extension QuotaModel {
  var style: PillDesign { settings.design ?? PillDesign() }
  var limits: [Limit] {
    Limit.allCases.filter { value in
      value == .short || value == .week || value == settings.limit ||
      current.values.contains { points in points.contains { $0.limit == value } } ||
      history.rows.contains { $0.limit == value }
    }
  }
  func limit(for source: QuotaSource) -> Limit {
    if style.highest.contains(source) {
      // Compare used percentages only. The left/used display toggle does
      // not change the chosen window. Preserve its identity after expiry.
      let points = current[source] ?? []
      if let winner = points.filter({ $0.current(now) }).max(by: { $0.percent < $1.percent }) {
        return winner.limit
      }
      if let last = points.max(by: {
        $0.expires == $1.expires ? $0.percent < $1.percent : $0.expires < $1.expires
      }) { return last.limit }
    }
    return style.windows[source.rawValue] ?? settings.limit
  }
  func awaitingWindow(_ source: QuotaSource) -> Bool {
    style.highest.contains(source) && current[source]?.isEmpty != false
  }
  func windowLabel(_ source: QuotaSource, abbreviated: Bool = false) -> String {
    if awaitingWindow(source) { return abbreviated ? "Auto" : "Highest active usage" }
    return abbreviated ? limit(for: source).abbreviation : limit(for: source).title
  }
  var sharedPillLimit: Limit? {
    guard let first = style.order.first else { return nil }
    let common = limit(for: first)
    return style.order.allSatisfy { !awaitingWindow($0) && limit(for: $0) == common } ? common : nil
  }
  func choices(for source: QuotaSource) -> [Limit] {
    if source == .duet { return [.week] }
    return Limit.allCases.filter { limit in
      limit == .short || limit == .week || style.windows[source.rawValue] == limit ||
      current[source]?.contains(where: { $0.limit == limit }) == true ||
      history.rows.contains { $0.provider == source && $0.limit == limit }
    }
  }
  var sources: [QuotaSource] {
    style.order + QuotaSource.allCases.filter {
      !style.order.contains($0) && ($0 != .duet || failed.contains($0) || current[$0] != nil || history.rows.contains { $0.provider == .duet })
    }
  }
  func configure(_ update: (inout PillDesign) -> Void) {
    var next = style
    update(&next)
    guard next.valid, next != style else { return }
    change { $0.design = next }
    QuotaDashboard.syncPill()
  }
  func unavailable(_ source: QuotaSource) -> String {
    if disconnected.contains(source) { return "Disconnected" }
    if failed.contains(source) { return "Check failed" }
    if clockError.contains(source) { return "Check clock" }
    if let old = current[source]?.first(where: { $0.limit == limit(for: source) }) {
      if let reset = old.reset, reset <= now { return "Reset due" }
      return old.at > now ? "Check clock" : "Stale"
    }
    if source == .duet && !style.highest.contains(source) && limit(for: source) != .week { return "Weekly only" }
    return current[source] == nil ? "No reading" : "Unavailable"
  }
  func currentInk(_ source: QuotaSource) -> PillInk? {
    latest(source) == nil ? nil : style.ink(source)
  }
  func pillSummary(_ source: QuotaSource) -> String {
    let window = windowLabel(source)
    guard let reading = latest(source) else { return window + ", " + unavailable(source) }
    let value = style.remaining ? quotaValue(100 - reading.percent) + " left" : quotaValue(reading.percent) + " used"
    let warning = reading.percent >= Double(style.warning) ? ", usage warning" : ""
    var spoken = window + ", " + value + warning + ", " + reading.countdown(now)
    spoken += ", read " + reading.at.formatted(date: .abbreviated, time: .shortened)
    if let pace = reading.pace(now) { spoken += ". " + pace }
    return spoken
  }
  func details(_ source: QuotaSource) -> String {
    var result = [source.caption, windowLabel(source)]
    if let reading = latest(source) {
      result.append("\(quotaValue(reading.percent)) used · \(quotaValue(100 - reading.percent)) left")
      result.append(reading.countdown(now))
      if let pace = reading.pace(now) { result.append(pace) }
      if reading.percent >= Double(style.warning) { result.append("Usage warning") }
      result.append("Read \(reading.at.formatted(date: .abbreviated, time: .shortened))")
    } else { result.append(unavailable(source)) }
    return result.joined(separator: "\n")
  }
}


private struct QuotaSettings: Codable {
  var design: PillDesign?
  var history = false
  var pill = false
  var limit: Limit = .week
}

private func privateQuotaFile<T: Decodable>(_ type: T.Type, at url: URL, maxBytes: Int,
                                            snapshot: (Data) -> Void = { _ in }) throws -> T? {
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
  let decoded = try JSONDecoder().decode(type, from: bytes)
  snapshot(bytes)
  return decoded
}

@MainActor
private final class QuotaModel: ObservableObject {
  private let file: URL
  private let config: URL
  private var readable = true
  private var savedConfig: Data?
  @Published private(set) var unsavedHide = false
  private var healthy = true
  @Published private(set) var history = QuotaHistory()
  @Published private(set) var settings = QuotaSettings()
  @Published private(set) var current = [QuotaSource: [Observation]]()
  @Published private(set) var failed = Set<QuotaSource>()
  @Published private(set) var clockError = Set<QuotaSource>()
  @Published private(set) var disconnected = Set<QuotaSource>()
  @Published var focus: QuotaSource?
  @Published private(set) var focusRequest = 0
  func reveal(_ source: QuotaSource) {
    focus = source
    focusRequest += 1
  }
  @Published var period: QuotaPeriod = .week
  @Published private(set) var now = Date()
  @Published private(set) var errorMessage = ""

  init(_ profile: URL) {
    file = profile.appendingPathComponent("quota-history.json")
    config = profile.appendingPathComponent("quota-display.json")
    do {
      settings = try privateQuotaFile(QuotaSettings.self, at: config, maxBytes: 4096) {
        savedConfig = $0
      } ?? QuotaSettings()
      if settings.design?.valid == false {
        settings = QuotaSettings()
        throw CocoaError(.fileReadCorruptFile)
      }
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
      let stored = try privateQuotaFile([Observation].self, at: file, maxBytes: 2_097_152) ?? []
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

  private func saveConfig(_ next: QuotaSettings) throws {
    let data = try JSONEncoder().encode(next)
    try data.write(to: config, options: .atomic)
    savedConfig = data
    unsavedHide = false
  }

  var portablePill: PortablePill? {
    guard readable, !needsClear, !unsavedHide else { return nil }
    var bytes: Data?
    do {
      _ = try privateQuotaFile(QuotaSettings.self, at: config, maxBytes: 4096) { bytes = $0 }
    } catch { return nil }
    return bytes == savedConfig ? style.portable : nil
  }

  func applyPortablePill(_ next: PortablePill, replacing expected: PortablePill) -> Bool {
    guard next.valid, portablePill == expected, let mode = PillMode(rawValue: next.mode),
      let theme = PillTheme(rawValue: next.theme) else { return false }
    configure { design in
      design.mode = mode
      design.theme = theme
      design.opacity = next.opacity
      design.remaining = next.remaining
      design.colors = next.colors.compactMapValues(PillInk.init(rawValue:))
    }
    return style.portable == next
  }

  func change(_ modify: (inout QuotaSettings) -> Void) {
    guard readable else { return }
    var next = settings
    modify(&next)
    guard !next.history || !needsClear else { return }
    // Hiding a floating display must succeed even on a read-only profile.
    if settings.pill && !next.pill {
      settings.pill = false
      unsavedHide = true
    }
    // Stop in memory first. A failed preferences write must not allow new
    // observations to be saved after the user explicitly stopped recording.
    if settings.history && !next.history {
      settings = next
      clearSaved()
      return
    }
    do {
      try saveConfig(next)
      now = Date()
      let starting = !settings.history && next.history
      settings = next
      if healthy && !needsClear { errorMessage = "" }
      if starting { recordHistory(current.values.flatMap { $0 }) }
    } catch {
      if !unsavedHide || next.pill { errorMessage = "Couldn’t update quota settings. Check the profile folder." }
    }
  }

  @Published private(set) var needsClear = false
  // An orphaned file discovered on launch is not permission to delete it.
  private var requestedClear = false

  func retryPendingOptOut() -> Bool {
    guard requestedClear, needsClear else { return false }
    clearSaved()
    return needsClear
  }

  func clearSaved() {
    guard !settings.history else { return }
    requestedClear = true
    history = QuotaHistory()
    // Drop timeline snapshots immediately, even if the disk operation fails.
    NotificationCenter.default.post(name: Notification.Name("opsLocalQuotaHistoryCleared"), object: nil)
    do {
      try saveConfig(settings)
    } catch {
      healthy = false
      needsClear = true
      errorMessage = "Recording paused for this session. Couldn’t save the off setting or clear saved peaks. Retry before quitting."
      return
    }
    needsClear = unlink(file.path) != 0 && errno != ENOENT
    requestedClear = needsClear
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
    if usage.observedAt > now { clockError.insert(source) }
    else { clockError.remove(source) }
    current[source] = points
    failed.remove(source)
    disconnected.remove(source)
    recordHistory(points)
  }

  func invalidate(_ source: QuotaSource, disconnected disabled: Bool = false) {
    now = Date()
    clockError.remove(source)
    current[source] = nil
    if disabled {
      failed.remove(source)
      disconnected.insert(source)
    } else {
      disconnected.remove(source)
      failed.insert(source)
    }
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

  private var lastHomeReadings = [String]()
  func homeReadings(at date: Date) -> [String] {
    QuotaSource.allCases.flatMap { source in
      (current[source] ?? []).filter { $0.current(date) }.map {
        source.title + " · " + $0.limit.abbreviation + " · " + quotaValue(100 - $0.percent) + " left"
      }
    }
  }
  func notifyIfChanged(at date: Date) {
    let next = homeReadings(at: date)
    guard next != lastHomeReadings else { return }
    lastHomeReadings = next
    NotificationCenter.default.post(name: QuotaDashboard.readingsChanged, object: nil)
  }

  func advanceClock() { now = Date() }

  func tick() {
    now = Date()
    recordHistory([])
  }

  func latest(_ source: QuotaSource) -> Observation? {
    current[source]?.first { $0.limit == limit(for: source) && $0.current(now) }
  }
}

private func quotaValue(_ percent: Double) -> String {
  if percent > 0 && percent < 0.1 { return "<0.1%" }
  if percent < 100 && percent > 99.9 { return ">99.9%" }
  // Do not round across a whole-percent warning boundary in either display mode.
  let integer = percent.rounded()
  if percent != integer && (percent * 10).rounded() == integer * 10 {
    return (percent < integer ? "<" : ">") + String(Int(integer)) + "%"
  }
  return String(format: percent.rounded() == percent ? "%.0f%%" : "%.1f%%", percent)
}

private struct QuotaChart: View {
  let limit: Limit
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
        let detail = source.caption + " · " + limit.title + " peak · " + stamp(i) + " · " + caption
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

private struct PillHideWarning: View {
  @ObservedObject var model: QuotaModel
  var body: some View {
    if model.unsavedHide {
      HStack {
        Text("The pill is hidden for now. Saving failed, so it may reappear next launch.")
          .fixedSize(horizontal: false, vertical: true)
        Button("Retry saving") { model.change { $0.pill = false } }
      }.font(.callout)
    }
  }
}

private struct QuotaPanel: View {
  @ObservedObject var model: QuotaModel
  @State private var confirmDisable = false

  private func provider(_ source: QuotaSource) -> some View {
    let limit = model.limit(for: source)
    let values = model.history.peaks(source, limit: limit, period: model.period, now: model.now)
    let present = values.compactMap { $0 }
    return VStack(alignment: .leading, spacing: 7) {
      HStack {
        Circle().fill(model.currentInk(source)?.color ?? Color.secondary).frame(width: 9, height: 9).accessibilityHidden(true)
        Text(source.caption).font(.headline)
        Text(model.windowLabel(source, abbreviated: true)).font(.caption).foregroundStyle(.secondary)
          .accessibilityLabel(model.windowLabel(source) + " limit")
        Spacer()
        if let point = model.latest(source) {
          if point.percent >= Double(model.style.warning) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Usage warning")
          }
          Text(quotaValue(point.percent) + " used").bold().monospacedDigit()
          Text(point.at.formatted(date: .omitted, time: .shortened))
            .font(.callout).foregroundStyle(.secondary)
        } else {
          Text(model.unavailable(source))
            .font(.callout).foregroundStyle(.secondary)
        }
      }
      if let point = model.latest(source) {
        Text(quotaValue(100 - point.percent) + " left · " + point.countdown(model.now))
          .font(.callout).monospacedDigit()
        if let reset = point.reset {
          Text("Reported reset " + reset.formatted(date: .abbreviated, time: .shortened))
            .font(.caption).foregroundStyle(.secondary)
        }
        if let pace = point.pace(model.now) {
          Text(pace).font(.caption).foregroundStyle(.secondary)
            .help("Estimate assumes the observed weekly rate continues. No usage is predicted for rolling windows.")
        }
      }
      if model.settings.history && !model.awaitingWindow(source) {
        if let peak = present.max() {
          QuotaChart(limit: limit, source: source, values: values, now: model.now, period: model.period)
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
        Button("Pill settings…") { QuotaDashboard.showPillSettings() }
        Toggle("Floating pill", isOn: Binding(get: { model.settings.pill }, set: { enabled in
          model.change { $0.pill = enabled }
          QuotaDashboard.syncPill()
        })).toggleStyle(.switch)
      }
      HStack {
        Picker("Default limit", selection: Binding(get: { model.settings.limit }, set: { choice in
          model.change { $0.limit = choice }
        })) {
          ForEach(model.limits, id: \.self) { value in Text(value.title).tag(value) }
        }.pickerStyle(.menu).frame(width: 200)
        Spacer()
        if model.settings.history {
          Picker("Period", selection: $model.period) {
            ForEach(QuotaPeriod.allCases, id: \.self) { value in Text(value.rawValue).tag(value) }
          }.pickerStyle(.segmented).labelsHidden().frame(width: 237)
        }
      }
      PillHideWarning(model: model)
      if !model.errorMessage.isEmpty {
        Text(model.errorMessage).foregroundStyle(.orange).font(.callout)
      }
      ScrollViewReader { reader in
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            ForEach(model.sources) { source in
              provider(source).id(source)
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(
                  model.focus == source ? (model.currentInk(source)?.color ?? Color.secondary) : .clear, lineWidth: 1.5))
            }
          Button("Background collection…") { BackgroundCollection.shared.show() }
          Text("Only reported limits appear. Weekly pace estimates assume a constant rate. Current readings expire after 15 minutes or at reset.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          if model.settings.history {
            Text("Bars show the highest percentage seen in each interval, including the current partial hour. Gaps mean no reading. Peaks do not measure tokens or spending. Account switches share this profile’s history.")
              .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
          }
        }
        .onChange(of: model.focusRequest, initial: true) { _, _ in
          if let source = model.focus { reader.scrollTo(source, anchor: .center) }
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
    private var offset = CGPoint.zero
    override func mouseDown(with event: NSEvent) {
      offset = event.locationInWindow
    }
    override func mouseDragged(with event: NSEvent) {
      let cursor = NSEvent.mouseLocation
      window?.setFrameOrigin(CGPoint(x: cursor.x - offset.x, y: cursor.y - offset.y))
    }
    override func mouseUp(with event: NSEvent) {
      QuotaDashboard.savePillPosition()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  }
  func makeNSView(context: Context) -> Handle { Handle() }
  func updateNSView(_ view: Handle, context: Context) {}
}

private struct GaugeButton: View {
  @ObservedObject var model: QuotaModel
  let source: QuotaSource
  let preview: Bool
  @State private var hover = false
  private var reading: Observation? { model.latest(source) }
  private var warning: Bool { (reading?.percent ?? -1) >= Double(model.style.warning) }
  @Environment(\.colorScheme) private var scheme
  private var ink: Color { model.currentInk(source)?.gaugeColor(scheme) ?? Color.primary }
  private var alertInk: Color {
    scheme == .dark ? Color(red: 1, green: 0.52, blue: 0.5) : Color(red: 0.7, green: 0.05, blue: 0.08)
  }
  private var fraction: Double? {
    guard let reading else { return nil }
    return model.style.remaining ? 100 - reading.percent : reading.percent
  }

  private var gauge: some View {
    ZStack {
      Circle().stroke(reading == nil ? Color.primary.opacity(0.65) : ink.opacity(0.23),
                      style: StrokeStyle(lineWidth: 2, dash: reading == nil ? [2, 3] : []))
      if let fraction {
        Circle().trim(from: 0, to: fraction / 100)
          .stroke(warning ? alertInk : ink, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
          .rotationEffect(.degrees(-90))
      }
      Image(systemName: source.symbol)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(ink)
    }
    .frame(width: 24, height: 24)
    .overlay(alignment: .topTrailing) {
      if warning {
        Image(systemName: "exclamationmark.circle.fill")
          .symbolRenderingMode(.palette).foregroundStyle(scheme == .dark ? Color.black : Color.white, alertInk)
          .font(.system(size: 12)).offset(x: 4, y: -3)
      }
    }
  }

  var body: some View {
    let mode = model.style.mode
    let value = fraction.map(quotaValue)
    let details = model.details(source)
    let window = model.windowLabel(source, abbreviated: true)
    return Button {
      if !preview { QuotaDashboard.showSource(source) }
    } label: {
      HStack(spacing: 6) {
        gauge
        if mode != .icons {
          VStack(alignment: .leading, spacing: 1) {
            if mode == .expanded {
              Text(source.title + " · " + window).font(.system(size: 11, weight: .semibold))
            } else if model.sharedPillLimit == nil {
              Text(window).font(.system(size: 10, weight: .semibold))
            }
            if let value {
              Text(value).font(.system(size: 13, weight: .bold)).monospacedDigit()
            } else {
              let status = model.unavailable(source)
              let compact = model.disconnected.contains(source) ? "Off" : model.failed.contains(source) ? "Failed" : status
              Text(mode == .compact ? compact : status)
                .font(.system(size: mode == .expanded ? 12 : 11, weight: .medium))
            }
            if mode == .expanded, let reading {
              Text(reading.countdown(model.now)).font(.system(size: 11, weight: .medium)).monospacedDigit()
            }
          }.frame(maxWidth: .infinity, alignment: .leading).lineLimit(1).minimumScaleFactor(0.75)
        }
      }
      .padding(.horizontal, 3)
      .frame(width: mode.cellWidth, height: mode.height - 8)
      .background(hover ? ink.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 10))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(source.caption)
    .accessibilityValue(model.pillSummary(source))
    .accessibilityHint("Open this provider in AI usage")
    .help(details)
    .onHover { hover = $0 }
  }
}

// This is a presentation of the existing, explicitly enabled Ask AI counter.
// Keep it outside QuotaSource so it cannot acquire quota windows or history.
private struct LocalActivityButton: View {
  @ObservedObject var usage: LocalModelUsage
  let mode: PillMode
  let preview: Bool

  var body: some View {
    let total = usage.totals(from: .distantPast, to: .distantFuture)
    let summary = total ?? "Counting off"
    let detail = "Local model · This run\n" + summary + "\nOpen Ask AI and choose Local model to control counting."
    // Preserve the counter's own formatted numbers and incomplete-coverage
    // label. Never infer missing tokens or interpret a text field as a count.
    let parts = summary.components(separatedBy: " · ")
    let counts = parts[0] == "Token totals unavailable" ? "Unavailable" : parts.prefix(2).joined(separator: " · ")
      .replacingOccurrences(of: " input tokens", with: " in")
      .replacingOccurrences(of: " output", with: " out")
    let coverage = parts.dropFirst(parts[0] == "Token totals unavailable" ? 1 : 2).joined(separator: " · ")
      .replacingOccurrences(of: " replies counted", with: " replies")
      .replacingOccurrences(of: "Older counts omitted", with: "partial")
    return Button {
      if !preview { AIWindow.show() }
    } label: {
      HStack(spacing: 6) {
        Divider().frame(height: mode.height - 16)
        Image(systemName: total == nil ? "cpu" : "cpu.fill")
          .font(.system(size: 15, weight: .medium))
        if mode != .icons {
          VStack(alignment: .leading, spacing: 0) {
            let caption = mode == .compact && !coverage.isEmpty ? "Local · " + coverage : "Local tokens · This run"
            Text(caption).font(.system(size: 10, weight: .medium)).minimumScaleFactor(0.85)
            ViewThatFits(in: .horizontal) {
              Text(counts).fixedSize()
              Text("See token details")
            }.font(.system(size: 12, weight: .semibold)).monospacedDigit()
            if mode == .expanded && !coverage.isEmpty {
              Text(coverage).font(.system(size: 11)).monospacedDigit()
            }
          }.lineLimit(1)
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
    }.buttonStyle(.plain)
      .accessibilityLabel("Local model, this run")
      .accessibilityValue(summary)
      .accessibilityHint("Open Ask AI to manage local token counting")
      .help(detail)
  }
}

private struct QuotaPill: View {
  var local = LocalModelUsage.shared
  @ObservedObject var model: QuotaModel
  var preview = false
  @Environment(\.accessibilityReduceTransparency) private var opaque
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    let size = model.style.size
    return HStack(spacing: 4) {
      Image(systemName: "circle.grid.2x2.fill").accessibilityLabel("Move floating pill")
        .frame(width: 14, height: 28).overlay(QuotaHandle()).help("Drag to move")
      if !model.style.order.isEmpty {
        VStack(spacing: 0) {
          Text(model.sharedPillLimit?.abbreviation ?? "%").bold()
            .help("Hover over a provider to see its limit and reset.")
          Text(model.style.remaining ? "left" : "used")
        }.font(.system(size: 10, weight: .medium)).frame(width: 26)
        .accessibilityHidden(true)
      }
      ForEach(model.style.order) { source in
        GaugeButton(model: model, source: source, preview: preview)
      }
      if model.style.showLocal {
        LocalActivityButton(usage: local, mode: model.style.mode, preview: preview)
          .frame(width: model.style.localWidth, height: model.style.mode.height - 8)
      }
      Button(action: QuotaDashboard.showPillSettings) {
        Image(systemName: "slider.horizontal.3").frame(width: 18, height: 28)
      }.accessibilityLabel("Pill settings").help("Pill settings")
      Button {
        model.change { $0.pill = false }
        QuotaDashboard.syncPill()
        if model.unsavedHide { QuotaDashboard.showPillSettings() }
      } label: { Image(systemName: "xmark.circle.fill").frame(width: 16, height: 28) }
        .accessibilityLabel("Hide floating pill").help("Hide floating pill")
    }
    .font(.system(size: 12, weight: .medium)).buttonStyle(.plain)
    .frame(width: size.width, height: size.height)
    .background {
      if opaque || contrast == .increased {
        Capsule().fill(Color(nsColor: .windowBackgroundColor))
      } else {
        Capsule().fill(.thickMaterial).opacity(Double(model.style.opacity) / 100)
      }
    }
    .overlay(Capsule().strokeBorder(.secondary.opacity(0.25)))
  }
}


private struct PillOptions: View {
  @ObservedObject var model: QuotaModel
  private var style: PillDesign { model.style }

  private func binding<T>(_ key: WritableKeyPath<PillDesign,T>) -> Binding<T> {
    Binding(get: { style[keyPath: key] }, set: { value in model.configure { $0[keyPath: key] = value } })
  }

  private func selection(_ source: QuotaSource) -> some View {
    let index = style.order.firstIndex(of: source)
    return HStack(spacing: 6) {
      Toggle(isOn: Binding(get: { index != nil }, set: { enabled in
        model.configure { design in
          if enabled { design.order.append(source) }
          else { design.order.removeAll { $0 == source } }
        }
      })) {
        Label {
          Text(source.title)
        } icon: {
          Image(systemName: source.symbol).foregroundStyle(style.ink(source).color)
        }
      }.disabled(index != nil && style.order.count == 1 && !style.showLocal)
        .help(source.caption).accessibilityLabel(source.caption)
      Spacer()
      Picker("Limit", selection: Binding(get: { style.selection(for: source) }, set: { choice in
        model.configure { $0.select(choice, for: source) }
      })) {
        Text("Default").tag(-1)
        Text("Highest").tag(0)
        ForEach(model.choices(for: source), id: \.self) { limit in
          Text(limit.title).tag(limit.rawValue)
        }
      }.labelsHidden().frame(width: 98).accessibilityLabel(source.caption + " limit")
      Picker("Color", selection: Binding(get: { style.ink(source) }, set: { ink in
        model.configure { $0.colors[source.rawValue] = ink }
      })) {
        ForEach(PillInk.allCases, id: \.self) { ink in
          Text(ink.rawValue).tag(ink)
        }
      }.labelsHidden().frame(width: 100).accessibilityLabel(source.caption + " color")
      ForEach([-1, 1], id: \.self) { step in
        Button {
          model.configure { design in
            guard let i = design.order.firstIndex(of: source), design.order.indices.contains(i + step) else { return }
            design.order.swapAt(i, i + step)
          }
        } label: { Image(systemName: step < 0 ? "chevron.up" : "chevron.down") }
          .disabled(index == nil || !style.order.indices.contains((index ?? -1) + step))
          .accessibilityLabel("Move \(source.caption) \(step < 0 ? "up" : "down")")
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Floating pill").font(.title.bold())
        Spacer()
        Toggle("Show pill", isOn: Binding(get: { model.settings.pill }, set: { enabled in
          model.change { $0.pill = enabled }
          QuotaDashboard.syncPill()
        })).toggleStyle(.switch)
      }
      PillHideWarning(model: model)
      GeometryReader { proxy in
        QuotaPill(model: model, preview: true)
          .scaleEffect(min(1, proxy.size.width / style.size.width))
          .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
          .allowsHitTesting(false).accessibilityHidden(true)
          .colorScheme(style.theme == .light ? .light : style.theme == .dark ? .dark : scheme)
      }.frame(height: 80).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 15))
      Picker("Layout", selection: binding(\.mode)) {
        ForEach(PillMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
      }.pickerStyle(.segmented)
      HStack {
        Picker("Show", selection: binding(\.remaining)) {
          Text("Used").tag(false)
          Text("Left").tag(true)
        }.pickerStyle(.segmented).frame(maxWidth: 210)
        Spacer()
        Picker("Default limit", selection: Binding(get: { model.settings.limit }, set: { next in
          model.change { $0.limit = next }
        })) {
          ForEach(model.limits, id: \.self) { limit in Text(limit.title).tag(limit) }
        }.frame(width: 200)
      }
      Divider()
      HStack {
        Text("Providers in display order").font(.headline)
        Spacer()
        Button("Use default for all") {
          model.configure { $0.windows.removeAll(); $0.highest.removeAll() }
        }.disabled(style.windows.isEmpty && style.highest.isEmpty)
      }
      ForEach(style.order + QuotaSource.allCases.filter { !style.order.contains($0) }) { source in
        selection(source)
      }
      HStack {
        Toggle("Show local model activity", isOn: binding(\.showLocal))
          .disabled(style.order.isEmpty)
        Spacer()
        Button("Ask AI…") { AIWindow.show() }
      }
      if style.order.isEmpty {
        Text("Select a provider above before turning off local activity, or turn off Show pill to hide everything.")
          .font(.callout).fixedSize(horizontal: false, vertical: true)
      }
      Text("To count tokens for this run, choose Local model in Ask AI and enable counting. Hover for reported totals. Local counts stay out of quota history.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Text("Checkboxes control pill visibility. Highest selects the active limit with the most usage by percentage in both the pill and AI usage. Duet reports weekly only. Set up readings in Connections or Background collection.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      Picker("Appearance", selection: binding(\.theme)) {
        ForEach(PillTheme.allCases, id: \.self) { theme in Text(theme.rawValue).tag(theme) }
      }.pickerStyle(.segmented)
      HStack {
        Text("Background opacity")
        Slider(value: Binding(get: { Double(style.opacity) }, set: { n in model.configure { $0.opacity = Int(n) } }),
               in: 60...100, step: 5).accessibilityLabel("Background opacity")
        Text("\(style.opacity)%").monospacedDigit().frame(width: 40, alignment: .trailing)
      }
      HStack {
        Stepper("Warn at \(style.warning)% used", value: binding(\.warning), in: 1...100)
          .monospacedDigit()
        Spacer()
        Toggle("Keep on top", isOn: binding(\.floating))
      }
      if !model.errorMessage.isEmpty { Text(model.errorMessage).foregroundStyle(.orange) }
      HStack {
        Button("Reset position") { QuotaDashboard.resetPosition() }
        Button("Background collection…") { BackgroundCollection.shared.show() }
        Spacer()
        Button("Done") { QuotaDashboard.closePillSettings() }.keyboardShortcut(.defaultAction)
      }
    }.padding(20)
  }
  @Environment(\.colorScheme) private var scheme
}


// All file reads are bounded and local. The timer never resolves provider tools.
@MainActor
enum QuotaDashboard {
  private static var model: QuotaModel?

  static var portablePill: PortablePill? { model?.portablePill }
  static func applyPortablePill(_ next: PortablePill, replacing expected: PortablePill) -> Bool {
    model?.applyPortablePill(next, replacing: expected) ?? false
  }

  static func retryPendingOptOut() -> Bool { model?.retryPendingOptOut() ?? false }
  private static var window: NSWindow?
  private static var pill: NSPanel?
  private static var timer: Timer?
  private static var wakeObserver: NSObjectProtocol?
  private static var expiry: Timer?

  static let readingsChanged = Notification.Name("opsLocalQuotaReadingsChanged")

  private static func scheduleExpiry() {
    guard let model else { return }
    let now = Date()
    defer { model.notifyIfChanged(at: now) }
    // A reset can pass between recording a reading and scheduling a wake.
    // In that case refresh now instead of leaving a stale gauge until the next poll.
    let readings = model.current.values.flatMap { $0 }
    if readings.contains(where: { $0.current(model.now) != $0.current(now) }) { model.advanceClock() }
    // After a reading goes stale, its label must still change at reset.
    let deadlines = readings.map { $0.expires } + readings.compactMap { $0.reset }
    let next = deadlines.filter { $0 > now }.min()
    if let expiry, expiry.isValid, expiry.fireDate == next { return }
    expiry?.invalidate()
    expiry = nil
    guard let next else { return }
    let wake = Timer(fire: next, interval: 0, repeats: false) { _ in
      Task { @MainActor in
        model.advanceClock()
        scheduleExpiry()
      }
    }
    RunLoop.main.add(wake, forMode: .common)
    expiry = wake
  }

  static func homeReadings(at date: Date) -> [String] {
    model?.homeReadings(at: date) ?? []
  }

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
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { _ in
      Task { @MainActor in
        model?.tick()
        scheduleExpiry()
      }
    }
    let poll = Timer(timeInterval: 60, repeats: true) { _ in
      Task { @MainActor in
        guard let model, model.settings.history || model.settings.pill || window?.isVisible == true || preferences?.isVisible == true else { return }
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
    scheduleExpiry()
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
    if window?.isMiniaturized == true { window?.deminiaturize(nil) }
    window?.makeKeyAndOrderFront(nil)
  }

  private static var preferences: NSWindow?
  private static var screens: NSObjectProtocol?

  static func disconnected(_ provider: QuotaSource) {
    model?.invalidate(provider, disconnected: true)
    scheduleExpiry()
  }

  fileprivate static func showSource(_ source: QuotaSource) {
    show()
    model?.reveal(source)
  }

  static func showPillSettings() {
    guard let model else { return }
    model.tick()
    scheduleExpiry()
    if preferences == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 675),
        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
      panel.isRestorable = false
      panel.isReleasedWhenClosed = false
      panel.title = profileName.map { "Floating pill · \($0)" } ?? "Floating pill · Ops Local"
      let host = NSHostingView(rootView: ScrollView { PillOptions(model: model) })
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width: 505, height: 440)
      panel.setContentSize(NSSize(width: 560, height: 666))
      panel.center()
      preferences = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    preferences?.makeKeyAndOrderFront(nil)
  }

  fileprivate static func closePillSettings() { preferences?.close() }

  fileprivate static func savePillPosition() {
    guard let pill, let model, pill.isVisible else { return }
    var proposed = model.style
    proposed.origin = pill.frame.origin
    let origin = proposed.frame(visible: NSScreen.screens.map(\.visibleFrame)).origin
    if origin == model.style.origin { syncPill() }
    else { model.configure { $0.origin = origin } }
  }

  fileprivate static func resetPosition() {
    guard let model else { return }
    model.configure { $0.origin = nil }
    syncPill()
  }

  fileprivate static func syncPill() {
    guard let model, model.settings.pill else {
      pill?.orderOut(nil)
      return
    }
    model.advanceClock()
    scheduleExpiry()
    let presentation = model.style
    let frame = presentation.frame(visible: NSScreen.screens.map(\.visibleFrame))
    if pill == nil {
      let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      panel.isRestorable = false
      panel.isOpaque = false
      panel.backgroundColor = .clear
      panel.hidesOnDeactivate = false
      panel.acceptsMouseMovedEvents = true
      panel.title = "Ops Local quota"
      let host = NSHostingView(rootView: QuotaPill(model: model))
      host.sizingOptions = []
      panel.contentView = host
      pill = panel
      screens = NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
      ) { _ in Task { @MainActor in syncPill() } }
    }
    guard let panel = pill else { return }
    panel.level = presentation.floating ? .floating : .normal
    panel.appearance = presentation.theme.appearance
    if panel.frame != frame { panel.setFrame(frame, display: true) }
    if !panel.isVisible { panel.orderFrontRegardless() }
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
    try Data("retained".utf8).write(to: file)
    precondition(!stopped.retryPendingOptOut() && stopped.needsClear && fs.fileExists(atPath: file.path))
    stopped.clearSaved()
    precondition(!stopped.needsClear && stopped.history.rows.isEmpty)
    // A broken preference destination cannot silently re-enable writes.
    stopped.change { $0.history = true }
    stopped.record(.codex, usage(24), at: date)
    let beforeStop = try Data(contentsOf: file)
    let config = folder.appendingPathComponent("quota-display.json")
    try fs.removeItem(at: config)
    try fs.createDirectory(at: config, withIntermediateDirectories: false)
    let cleared = DispatchSemaphore(value: 0)
    let observer = NotificationCenter.default.addObserver(
      forName: Notification.Name("opsLocalQuotaHistoryCleared"), object: nil, queue: nil
    ) { _ in cleared.signal() }
    defer { NotificationCenter.default.removeObserver(observer) }
    stopped.change { $0.history = false }
    precondition(cleared.wait(timeout: .now()) == .success)
    precondition(stopped.needsClear && !stopped.settings.history && stopped.history.rows.isEmpty)
    stopped.record(.codex, usage(92), at: date)
    stopped.change { $0.history = true }
    let afterStop = try Data(contentsOf: file)
    precondition(beforeStop == afterStop && !stopped.settings.history)
    precondition(stopped.retryPendingOptOut())
    try fs.removeItem(at: config)
    precondition(!stopped.retryPendingOptOut())
    precondition(!stopped.needsClear && !fs.fileExists(atPath: file.path))
    precondition(!QuotaModel(folder).settings.history)
    let trial = folder.appendingPathComponent("pill-fixture")
    try fs.createDirectory(at: trial, withIntermediateDirectories: true)
    let pref = trial.appendingPathComponent("quota-display.json")
    let legacy = #"{"history":false,"pill":true,"limit":10080}"#
    let partial = #"{"history":false,"pill":true,"limit":10080,"design":{"mode":"Icons","order":["duet"]}}"#
    try Data(partial.utf8).write(to: pref)
    let migrated = QuotaModel(trial)
    precondition(migrated.style.windows.isEmpty && migrated.limit(for: .duet) == .week)
    precondition(migrated.style.order == [.duet] && migrated.style.mode == .icons)
    precondition(!migrated.settings.history && migrated.style.warning == 80)
    let broken = Data(partial.replacingOccurrences(of: "Icons", with: "unsupported").utf8)
    try broken.write(to: pref, options: .atomic)
    let invalid = QuotaModel(trial)
    invalid.change { $0.history = true }
    let preserved = try Data(contentsOf: pref)
    precondition(!invalid.settings.history && !invalid.settings.pill && !invalid.errorMessage.isEmpty && preserved == broken)
    try Data(legacy.utf8).write(to: pref, options: .atomic)
    let demo = QuotaModel(trial)
    precondition(demo.settings.pill && demo.style.order == [.codex, .claude, .gemini])
    precondition(demo.limits == [.short, .week])
    demo.configure { $0.order = [] }
    demo.configure { $0.order = [.codex, .codex] }
    demo.configure { $0.warning = 110 }
    demo.configure { $0.windows["unknown"] = .week }
    demo.configure { $0.windows["duet"] = .short }
    precondition(demo.style == PillDesign())
    demo.configure { style in
      style.order = [.claude, .codex, .gemini, .duet]
      style.warning = 85
      style.origin = CGPoint(x: 1400, y: 1120)
      style.colors["gemini"] = .green
      style.floating = false
    }
    let saved = QuotaModel(trial)
    precondition(saved.style == demo.style)
    let screen = CGRect(x: -1500, y: 10, width: 1500, height: 880)
    precondition(screen.contains(demo.style.frame(visible: [screen])))
    let now = Date()
    var between = demo.style
    between.origin = CGPoint(x: -10, y: 50)
    let right = CGRect(x: 0, y: 0, width: 1000, height: 880)
    precondition(right.contains(between.frame(visible: [screen, right])))
    between.origin = CGPoint(x: 8, y: 7)
    precondition(screen.contains(between.frame(visible: [CGRect(x: 0, y: 0, width: 120, height: 60), screen])))
    demo.reveal(.gemini)
    let request = demo.focusRequest
    demo.reveal(.gemini)
    precondition(demo.focusRequest > request && demo.focus == .gemini)
    precondition(demo.currentInk(.gemini) == nil)
    let green = CodexUsage(windows: [CodexWindow(label: "Gemini · Weekly", usedPercent: 0,
      resetsAt: now.addingTimeInterval(3), windowMinutes: 10080)], observedAt: now, resetCredits: nil)
    demo.record(.gemini, green, at: now)
    precondition(demo.currentInk(.gemini) == .green)
    demo.record(.gemini, green, at: now.addingTimeInterval(3))
    precondition(demo.currentInk(.gemini) == nil && demo.unavailable(.gemini) == "Reset due")
    demo.invalidate(.gemini)
    precondition(demo.currentInk(.gemini) == nil && !demo.details(.gemini).contains("%"))
    precondition(quotaValue(79.99) == "<80%" && quotaValue(80) == "80%" && quotaValue(80.01) == ">80%")
    precondition(quotaValue(100 - 79.99) == ">20%" && quotaValue(100 - 80.01) == "<20%")
    func forecast(_ value: Double) -> String? {
      Observation(provider: .claude, limit: .week, at: now, percent: value,
                  reset: now.addingTimeInterval(302400)).pace(now)
    }
    precondition(forecast(49.95)?.contains("by reset") == true)
    precondition(forecast(50)?.contains("at reset") == true)
    precondition(forecast(50.05)?.contains("before reset") == true)
    let plain = Observation(provider: .codex, limit: .week, at: now, percent: 0, reset: nil)
    precondition(!plain.current(now.addingTimeInterval(-1)) && plain.current(now.addingTimeInterval(899.9)))
    precondition(!plain.current(now.addingTimeInterval(900)))
    let weekly = Observation(provider: .codex, limit: .week, at: now, percent: 67, reset: now.addingTimeInterval(3 * 86400))
    precondition(weekly.pace(now)?.contains("run out") == true)
    precondition(weekly.pace(now.addingTimeInterval(901)) == nil)
    let early = Observation(provider: .codex, limit: .week, at: now, percent: 12, reset: now.addingTimeInterval(7 * 86400 - 300))
    precondition(early.pace(now) == nil)
    let extra = CodexUsage(windows: [CodexWindow(label: "1440-minute limit", usedPercent: 5,
      resetsAt: nil, windowMinutes: 1440)], observedAt: now, resetCredits: nil)
    demo.record(.codex, extra, at: now)
    precondition(demo.limits == [.short, .day, .week])
    demo.record(.duet, extra, at: now)
    precondition(demo.current[.duet]?.isEmpty == true)
    demo.invalidate(.duet, disconnected: true)
    precondition(demo.unavailable(.duet) == "Disconnected")
    demo.record(.claude, usage(10), at: date.addingTimeInterval(31))
    precondition(demo.latest(.claude) == nil && demo.unavailable(.claude) == "Reset due")
    demo.record(.claude, CodexUsage(windows: [CodexWindow(label: "Weekly limit", usedPercent: 55,
      resetsAt: now.addingTimeInterval(1000), windowMinutes: 10080)],
      observedAt: now.addingTimeInterval(-900), resetCredits: nil), at: now)
    precondition(demo.latest(.claude) == nil && demo.unavailable(.claude) == "Stale")
    demo.invalidate(.codex)
    precondition(demo.unavailable(.codex) == "Check failed")
    for (source, amount) in zip(QuotaSource.allCases, [48.5, 92, 15, 0]) {
      let label = source == .gemini ? "Gemini · Weekly" : "Weekly limit"
      demo.record(source, CodexUsage(windows: [CodexWindow(label: label, usedPercent: amount,
        resetsAt: now.addingTimeInterval(3.5 * 86400), windowMinutes: 10080)], observedAt: now, resetCredits: nil), at: now)
    }
    demo.configure { $0.windows = ["codex": .day, "duet": .week] }
    precondition(demo.sharedPillLimit == nil && demo.latest(.codex) == nil)
    precondition(demo.unavailable(.codex) == "Unavailable" && !demo.details(.codex).contains("%"))
    let mixed = QuotaModel(trial)
    precondition(mixed.style == demo.style && mixed.choices(for: .codex).contains(.day))
    precondition(mixed.choices(for: .duet) == [.week] && !mixed.choices(for: .claude).contains(.day))
    mixed.change { $0.limit = .short }
    precondition(mixed.limit(for: .codex) == .day && mixed.limit(for: .duet) == .week)
    precondition(mixed.limit(for: .claude) == .short)
    mixed.record(.codex, extra, at: now)
    precondition(mixed.latest(.codex)?.percent == 5 && mixed.details(.codex).contains("Daily"))
    mixed.record(.codex, extra, at: now.addingTimeInterval(900))
    precondition(mixed.pillSummary(.codex) == "Daily, Stale")
    precondition(mixed.unavailable(.codex) == "Stale" && !mixed.details(.codex).contains("%"))
    mixed.record(.codex, extra, at: now.addingTimeInterval(-1))
    precondition(mixed.latest(.codex) == nil && mixed.unavailable(.codex) == "Check clock")
    mixed.record(.codex, extra, at: now)
    precondition(mixed.latest(.codex)?.percent == 5 && mixed.clockError.isEmpty)
    mixed.configure { $0.order = [.codex] }
    precondition(mixed.sharedPillLimit == .day)
    mixed.configure { $0.windows.removeAll() }
    precondition(QuotaModel(trial).sharedPillLimit == .short && mixed.latest(.codex) == nil)
    mixed.configure { $0.select(0, for: .codex); $0.remaining = true }
    let auto = QuotaModel(trial)
    precondition(auto.style.selection(for: .codex) == 0 && auto.sharedPillLimit == nil)
    let both = CodexUsage(windows: [
      CodexWindow(label: "5-hour limit", usedPercent: 85, resetsAt: now.addingTimeInterval(10), windowMinutes: 300),
      CodexWindow(label: "Weekly limit", usedPercent: 22, resetsAt: nil, windowMinutes: 10080)
    ], observedAt: now, resetCredits: nil)
    let changed = DispatchSemaphore(value: 0)
    let token = NotificationCenter.default.addObserver(forName: readingsChanged, object: nil, queue: nil) { _ in changed.signal() }
    defer { NotificationCenter.default.removeObserver(token) }
    auto.record(.codex, both, at: now)
    precondition(auto.sharedPillLimit == .short && auto.pillSummary(.codex).contains("15% left, usage warning"))
    auto.notifyIfChanged(at: now)
    precondition(changed.wait(timeout: .now()) == .success)
    auto.configure { $0.opacity = 75 }
    auto.notifyIfChanged(at: now.addingTimeInterval(2))
    precondition(changed.wait(timeout: .now()) == .timedOut)
    auto.record(.codex, both, at: now.addingTimeInterval(10))
    precondition(auto.sharedPillLimit == .week && auto.latest(.codex)?.percent == 22)
    auto.notifyIfChanged(at: now.addingTimeInterval(10))
    precondition(changed.wait(timeout: .now()) == .success)
    auto.notifyIfChanged(at: now.addingTimeInterval(900))
    precondition(changed.wait(timeout: .now()) == .success)
    let tied = CodexUsage(windows: [
      CodexWindow(label: "5-hour limit", usedPercent: 40, resetsAt: nil, windowMinutes: 300),
      CodexWindow(label: "Weekly limit", usedPercent: 60, resetsAt: nil, windowMinutes: 10080)
    ], observedAt: now, resetCredits: nil)
    auto.record(.codex, tied, at: now.addingTimeInterval(900))
    precondition(auto.pillSummary(.codex) == "Weekly, Stale")
    auto.configure { $0.select(300, for: .codex) }
    precondition(auto.style.highest.isEmpty && auto.style.selection(for: .codex) == 300)
    demo.record(.codex, extra, at: now)
    precondition(demo.pillSummary(.claude).contains("92% used, usage warning"))
    precondition(demo.pillSummary(.duet).contains("0% used"))
    demo.configure { $0.remaining = true }
    precondition(demo.pillSummary(.claude).contains("8% left, usage warning"))
    precondition(demo.pillSummary(.codex).hasPrefix("Daily, 95% left, Reset unknown"))
    demo.configure { $0.remaining = false }
    for mode in PillMode.allCases {
      demo.configure { $0.mode = mode }
      let expected = demo.style.size
      precondition(expected.width < 690)
      let view = NSHostingView(rootView: QuotaPill(model: demo))
      precondition(view.fittingSize == expected)
      for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        view.appearance = NSAppearance(named: appearance)
        view.frame = CGRect(origin: .zero, size: expected)
        view.layoutSubtreeIfNeeded()
        guard let pixels = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError("No pill rendering") }
        view.cacheDisplay(in: view.bounds, to: pixels)
        precondition(pixels.pixelsWide >= Int(expected.width))
      }
    }
    let local = LocalModelUsage()
    precondition(!migrated.style.showLocal && !demo.style.showLocal)
    demo.configure { $0.showLocal = true; $0.order = [] }
    precondition(!local.enabled && QuotaModel(trial).style.showLocal)
    demo.configure { $0.showLocal = false }
    precondition(demo.style.showLocal)
    local.setEnabled(true)
    local.record(LocalChat.Tokens(input: 4321, output: 87), session: local.session)
    local.record(nil, session: local.session)
    precondition(local.totals(from: .distantPast, to: .distantFuture)?.contains("1/2 replies counted") == true)
    for mode in PillMode.allCases {
      demo.configure { $0.mode = mode }
      let view = NSHostingView(rootView: QuotaPill(local: local, model: demo))
      precondition(view.fittingSize == demo.style.size)
      for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        view.appearance = NSAppearance(named: appearance)
        view.frame = CGRect(origin: .zero, size: demo.style.size)
        view.layoutSubtreeIfNeeded()
        guard let output = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError() }
        view.cacheDisplay(in: view.bounds, to: output)
      }
    }
    local.setEnabled(false)
    precondition(local.totals(from: .distantPast, to: .distantFuture) == nil)
    precondition(!fs.fileExists(atPath: trial.appendingPathComponent("quota-history.json").path))
    let data = try Data(contentsOf: pref)
    precondition(!String(decoding: data, as: UTF8.self).contains("4321"))
    demo.configure { $0.order = [.codex]; $0.showLocal = false }
    precondition(!demo.style.showLocal && demo.style.order == [.codex])
    demo.configure { $0.showLocal = true; $0.order = [] }
    precondition(demo.settings.pill)
    try fs.removeItem(at: pref)
    try fs.createDirectory(at: pref, withIntermediateDirectories: false)
    demo.change { $0.pill = false }
    precondition(!demo.settings.pill && demo.unsavedHide && demo.portablePill == nil)
    try fs.removeItem(at: pref)
    demo.change { $0.pill = false }
    precondition(!demo.unsavedHide && !QuotaModel(trial).settings.pill)
    let original = demo.portablePill!
    let imported = PortablePill(mode: "Compact", theme: "Light", opacity: 65, remaining: true, colors: ["codex":"Pink"])
    precondition(demo.applyPortablePill(imported, replacing: original))
    precondition(demo.portablePill == imported && demo.style.showLocal && demo.style.order.isEmpty)
    precondition(!demo.applyPortablePill(original, replacing: original))
    precondition(demo.applyPortablePill(original, replacing: imported))
    precondition(!PortablePill(mode: "Compact", theme: "Light", opacity: 65, remaining: false, colors: ["other":"Pink"]).valid)
    let fresh = try Data(contentsOf: pref)
    try Data("{}".utf8).write(to: pref, options: .atomic)
    precondition(!demo.applyPortablePill(imported, replacing: original))
    try fresh.write(to: pref, options: .atomic)
    precondition(demo.portablePill == original)
    print("Local indicator visibility, isolated counting, layout, no quota persistence and portable appearance checks passed.")
    demo.invalidate(.claude)
    demo.invalidate(.duet, disconnected: true)
    demo.record(.codex, extra, at: now.addingTimeInterval(900))
    precondition(demo.pillSummary(.claude) == "Weekly, Check failed")
    precondition(demo.pillSummary(.duet) == "Weekly, Disconnected")
    precondition(demo.pillSummary(.codex) == "Daily, Stale")
    precondition(demo.pillSummary(.gemini) == "Weekly, Stale")
    print("Pill accessibility summaries, migration, per-provider windows, clock skew, placement, state labels, weekly pace, selection, order, colors and 3 modes in both appearances passed.")

    print("AI usage passed opt-in, numeric-only storage, primary limits, peaks, expiry, failure, gaps, clearing and 30-day retention checks.")
  }
  #endif
}
