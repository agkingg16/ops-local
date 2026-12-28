import AppKit
import SwiftUI

// Only thresholds are persisted. The live state never retains the sampler's
// process list or any other values from outside these five readings.
private enum AlertMetric: String, Codable, CaseIterable {
  case cpu, ram = "ram_pct", disk = "disk_used", battery, temperature = "cpu_temp_c"

  var title: String {
    switch self {
    case .cpu: return "CPU usage"
    case .ram: return "Memory in use"
    case .disk: return "SSD used"
    case .battery: return "Battery level"
    case .temperature: return "CPU temperature"
    }
  }

  var range: ClosedRange<Int> {
    switch self {
    case .battery: return 5...95
    case .temperature: return 40...110
    default: return 5...100
    }
  }

  var initial: Int {
    switch self {
    case .battery: return 20
    case .ram: return 85
    default: return 90
    }
  }

  var unit: String { self == .temperature ? " °C" : "%" }
  var direction: String { self == .battery ? "at or below" : "at or above" }

  func reading(_ row: Fields, now: TimeInterval) -> AlertInput {
    func valid(_ key: String) -> Double? {
      guard let n = row[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
        n.doubleValue.isFinite else { return nil }
      return n.doubleValue
    }
    guard let at = valid("at"), at > 0, (0..<10).contains(now - at) else { return .stale }
    guard let value = valid(rawValue) else { return .missing }
    if self == .temperature {
      guard (0...150).contains(value), value > 0 else { return .missing }
      guard let sensor = valid("sensors_at"), (0..<15).contains(now - sensor),
        sensor <= at else { return .stale }
      return .sample(value, sensor)
    }
    guard (0...100).contains(value) else { return .missing }
    if self == .battery {
      guard let battery = row["power"] as? BatteryReading, let source = battery.source
      else { return .missing }
      if source == .adapter { return .external }
      guard battery.charging == false else { return .missing }
    }
    return .sample(value, at)
  }
}

private enum AlertInput: Equatable {
  case missing, stale, external, sample(Double, TimeInterval)
}

private struct AlertRule: Codable, Equatable {
  var enabled: Bool
  var limit: Int
}

private struct AlertState {
  static let hold: TimeInterval = 10
  static let cooldown: TimeInterval = 300
  var last: TimeInterval?
  var started: TimeInterval?
  var lastNotice: TimeInterval?
  var active = false
  var reading: AlertInput = .missing

  // Editing a threshold starts a new confirmation period. Preserve the
  // per-meter cooldown to avoid repeating a banner after changing settings.
  func reconfigured() -> Self {
    Self(lastNotice: lastNotice, reading: reading)
  }

  mutating func observe(_ input: AlertInput, metric: AlertMetric, rule: AlertRule) -> Bool {
    reading = input
    guard rule.enabled, case let .sample(amount, time) = input else {
      started = nil
      last = nil
      if !rule.enabled || input == .external { active = false }
      return false
    }
    // A gap cannot count toward the ten seconds. Losing a measurement
    // cannot prove recovery either. Repeated sensor values use sensor time.
    if let last {
      if time == last { return false }
      if time < last || time - last >= 10 { started = nil }
    }
    last = time
    if let lastNotice, time < lastNotice { self.lastNotice = nil }
    let distance = (amount - Double(rule.limit)) * (metric == .battery ? -1 : 1)
    if active {
      if distance <= -3 { active = false }
      return false
    }
    guard distance >= 0 else { started = nil; return false }
    let start = started ?? time
    started = start
    guard time - start >= Self.hold else { return false }
    if let lastNotice, time - lastNotice < Self.cooldown { return false }
    lastNotice = time
    started = nil
    active = true
    return true
  }

  func status(_ metric: AlertMetric, rule: AlertRule, now: TimeInterval) -> String {
    switch reading {
    case .missing: return "Reading unavailable"
    case .stale: return "Reading delayed"
    case .external: return "Paused on external power"
    case let .sample(value, time):
      guard (0..<(metric == .temperature ? 15.0 : 10.0)).contains(now - time)
      else { return "Reading delayed" }
      let amount = String(format: "%.1f", value) + metric.unit
      if !rule.enabled { return amount + " · Off" }
      if active { return amount + " · Alert active" }
      if let lastNotice, time - lastNotice < Self.cooldown {
        return amount + " · Cooling down"
      }
      return amount + (started != nil ? " · Confirming" : " · Monitoring")
    }
  }
}

private struct AlertSettings {
  let file: URL
  var rules: [String: AlertRule] = [:]
  var unreadable = false

  init(directory: URL) {
    file = directory.appendingPathComponent("alerts.json")
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return }
    unreadable = true
    guard fd >= 0 else { return }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      info.st_uid == geteuid(), info.st_mode & 0o077 == 0, (1...4096).contains(info.st_size),
      let bytes = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 4096),
      bytes.count == info.st_size,
      let stored = try? JSONDecoder().decode([String: AlertRule].self, from: bytes),
      stored.allSatisfy({ key, rule in AlertMetric(rawValue: key)?.range.contains(rule.limit) == true })
    else { return }
    rules = stored
    unreadable = false
  }

  subscript(metric: AlertMetric) -> AlertRule {
    rules[metric.rawValue] ?? AlertRule(enabled: false, limit: metric.initial)
  }

  mutating func save(_ changes: [String: AlertRule]) throws {
    guard changes.allSatisfy({ key, rule in AlertMetric(rawValue: key)?.range.contains(rule.limit) == true })
    else { throw CocoaError(.fileWriteUnknown) }
    // Storage is a private, locked profile; main sets umask 077.
    try JSONEncoder().encode(changes).write(to: file, options: .atomic)
    rules = changes
    unreadable = false
  }
}

@MainActor
final class HardwareAlerts: ObservableObject {
  static let shared = HardwareAlerts()
  @Published fileprivate var settings = AlertSettings(directory: liveState)
  @Published fileprivate var states: [AlertMetric: AlertState] = [:]
  @Published fileprivate var failed = false
  private var window: NSWindow?
  private var banner: NSPanel?

  private init() {}

  func update(_ row: Fields) {
    let now = Date().timeIntervalSince1970
    var next = states
    var notices = [String]()
    for metric in AlertMetric.allCases {
      let rule = settings[metric]
      let input = metric.reading(row, now: now)
      if next[metric, default: AlertState()].observe(input, metric: metric, rule: rule),
        case let .sample(value, _) = input {
        notices.append(metric.title + " · " + String(format: "%.1f", value) + metric.unit)
      }
    }
    states = next
    if !notices.isEmpty { notify(notices) }
  }

  fileprivate func change(_ metric: AlertMetric, _ rule: AlertRule) {
    var changes = settings.rules
    changes[metric.rawValue] = rule
    do {
      try settings.save(changes)
      states[metric] = states[metric, default: AlertState()].reconfigured()
      failed = false
      banner?.orderOut(nil)
    } catch { failed = true }
  }

  fileprivate func disableAll() {
    var changes = settings.rules
    for key in changes.keys { changes[key]?.enabled = false }
    do {
      try settings.save(changes)
      states = states.mapValues { $0.reconfigured() }
      failed = false
      banner?.orderOut(nil)
    } catch { failed = true }
  }

  func show() {
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 565, height: 480),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
      panel.title = profileName.map { "Hardware alerts · \($0)" } ?? "Hardware alerts · Ops Local"
      panel.isRestorable = false
      panel.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: AlertPreferences(model: self))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width: 505, height: 390)
      panel.setContentSize(NSSize(width: 565, height: 480))
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  private func notify(_ notices: [String]) {
    guard let frame = NSScreen.main?.visibleFrame else { return }
    banner?.orderOut(nil)
    let size = NSSize(width: 350, height: 55 + CGFloat(notices.count) * 20)
    let rect = NSRect(x: frame.maxX - size.width - 16, y: frame.maxY - size.height - 16,
                      width: size.width, height: size.height)
    let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    let host = NSHostingView(rootView:
      VStack(alignment: .leading, spacing: 4) {
        Label("Ops Local · Hardware alert", systemImage: "bell.fill").font(.headline)
        ForEach(notices, id: \.self) { text in Text(text).monospacedDigit() }
      }
      .padding(14).frame(width: size.width, height: size.height, alignment: .leading)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    )
    host.sizingOptions = []
    panel.contentView = host
    panel.ignoresMouseEvents = true
    banner = panel
    panel.orderFrontRegardless()
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak panel] in
      panel?.orderOut(nil)
      if self?.banner === panel { self?.banner = nil }
    }
  }
}

private struct AlertPreferences: View {
  @ObservedObject var model: HardwareAlerts
  @State private var reset = false

  private func row(_ metric: AlertMetric) -> some View {
    let rule = model.settings[metric]
    let state = model.states[metric] ?? AlertState()
    return HStack(spacing: 12) {
      Toggle(metric.title, isOn: Binding(get: { rule.enabled }, set: { enabled in
        model.change(metric, AlertRule(enabled: enabled, limit: rule.limit))
      })).toggleStyle(.checkbox)
      Spacer()
      Text(metric.direction).font(.callout).foregroundStyle(.secondary)
      Stepper(value: Binding(get: { rule.limit }, set: { limit in
        model.change(metric, AlertRule(enabled: rule.enabled, limit: limit))
      }), in: metric.range) {
        Text("\(rule.limit)\(metric.unit)").monospacedDigit()
      }.fixedSize().accessibilityLabel("\(metric.title) threshold")
    }.padding(.bottom, 20).overlay(alignment: .bottomLeading) {
      TimelineView(.periodic(from: .now, by: 2)) { time in
        Text(state.status(metric, rule: rule, now: time.date.timeIntervalSince1970))
          .font(.callout).foregroundStyle(state.active ? Color.orange : Color.secondary)
          .padding(.leading, 20)
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Hardware alerts").font(.title2.bold())
      Text("Only enabled meters show a ten-second banner on this Mac. Alerts run while Ops Local is open, even for meters hidden from the menu bar.")
        .fixedSize(horizontal: false, vertical: true)
      if model.settings.unreadable {
        Text("Couldn’t read alerts.json. All alerts are off.").foregroundStyle(.orange)
        Button("Reset alert settings…") { reset = true }
          .alert("Reset alert settings?", isPresented: $reset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) { model.disableAll() }
          } message: { Text("This replaces the unreadable settings for this profile.") }
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 9) {
          ForEach(AlertMetric.allCases, id: \.rawValue) { metric in
            Divider()
            row(metric)
          }
        }.padding(.trailing, 6)
      }.disabled(model.settings.unreadable)
      Text("The threshold must hold for 10 seconds. Each alert waits for recovery by 3 points or 3 °C and at least 5 minutes before repeating. Low battery only applies on battery power.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        if model.failed { Text("Couldn’t save. Previous limits still apply.").foregroundStyle(.orange) }
        Spacer()
        Button("Turn all off") { model.disableAll() }
          .disabled(!model.settings.rules.values.contains(where: \.enabled))
      }
    }.padding(20)
  }
}

#if OPS_TEST
extension HardwareAlerts {
  nonisolated static func check() {
    let enabled = AlertRule(enabled: true, limit: 90)
    let off = AlertRule(enabled: false, limit: 90)
    var state = AlertState()
    for time in stride(from: 10, through: 25, by: 5) {
      precondition(!state.observe(.sample(100, Double(time)), metric: .cpu, rule: off))
    }
    func high(_ value: Double, _ at: Double) -> Bool {
      state.observe(.sample(value, at), metric: .cpu, rule: enabled)
    }
    precondition(!high(90, 30) && !high(95, 35) && !high(95, 35))
    precondition(!high(99, 46)) // long gap resets the hold
    precondition(!high(98, 51) && high(90, 56))
    var edited = state.reconfigured()
    precondition(!edited.active && edited.started == nil && edited.lastNotice == 56)
    let lower = AlertRule(enabled: true, limit: 80)
    for at in [60.0, 65, 70] {
      precondition(!edited.observe(.sample(89, at), metric: .cpu, rule: lower))
    }
    precondition(edited.status(.cpu, rule: lower, now: 70).contains("Cooling down"))
    precondition(!high(89, 58) && state.active)
    precondition(!high(87, 60) && !state.active)
    precondition(!high(91, 62) && !high(91, 67) && !high(91, 72))
    precondition(!high(99, 346) && !high(99, 351) && high(99, 356))
    precondition(!high(99, 700)) // no recovery
    precondition(state.status(.cpu, rule: enabled, now: 710).contains("delayed"))
    precondition(!state.observe(.missing, metric: .cpu, rule: enabled))
    precondition(state.status(.cpu, rule: enabled, now: 711).contains("unavailable"))
    precondition(AlertMetric.cpu.reading(["cpu": 0, "at": 100], now: 101) == .sample(0, 100))
    precondition(AlertMetric.cpu.reading(["cpu": true, "at": 100], now: 101) == .missing)
    precondition(AlertMetric.cpu.reading(["cpu": 92, "at": 100], now: 110) == .stale)
    precondition(AlertMetric.ram.reading(["ram_pct": 105, "at": 100], now: 101) == .missing)
    precondition(AlertMetric.temperature.reading(
      ["cpu_temp_c": 95, "at": 100, "sensors_at": 85], now: 100) == .stale)
    precondition(AlertMetric.battery.reading(["battery": 5, "at": 100], now: 101) == .missing)
    var battery = AlertState()
    for time in [10.0, 15.0, 20.0] {
      let fired = battery.observe(.sample(20, time), metric: .battery, rule: AlertRule(enabled: true, limit: 20))
      precondition(fired == (time == 20))
    }
    precondition(!battery.observe(.external, metric: .battery, rule: enabled) && !battery.active)
    let files = FileManager.default
    let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: dir) }
    do {
      try files.createDirectory(at: dir, withIntermediateDirectories: false)
      var settings = AlertSettings(directory: dir)
      precondition(!settings.unreadable && !AlertMetric.allCases.contains { settings[$0].enabled })
      try settings.save(["cpu": enabled])
      let saved = AlertSettings(directory: dir)
      precondition(!saved.unreadable && saved[.cpu] == enabled && !saved[.disk].enabled)
      precondition(!AlertSettings(directory: dir.appendingPathComponent("other"))[.cpu].enabled)
      precondition((try? settings.save(["cpu": AlertRule(enabled: true, limit: 999)])) == nil)
      try Data("invalid".utf8).write(to: settings.file)
      precondition(AlertSettings(directory: dir).unreadable)
    } catch { fatalError("Hardware alert storage check failed.") }
    print("Hardware alert thresholds, recovery, cooldown, missing samples and private profile settings passed.")
  }
}
#endif
