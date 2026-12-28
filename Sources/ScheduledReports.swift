import AppKit
import SwiftUI

private enum ReportCycle: String, Codable, CaseIterable, Sendable {
  case daily = "Daily", weekly = "Weekly"
  var limit: Int { self == .daily ? 30 : 12 }
}

// Half-open local calendar periods. A day can have 23 or 25 hours.
// Retain the zone so a trip does not relabel the saved period.
private struct ReportPeriod: Codable, Hashable, Sendable {
  let cycle: ReportCycle
  let start: Int
  let end: Int
  let zone: String
  var minutes: Int { (end - start) / 60 }
  var title: String {
    let formatter = DateFormatter()
    formatter.timeZone = TimeZone(identifier: zone)
    formatter.dateStyle = .medium
    let first = formatter.string(from: Date(timeIntervalSince1970: Double(start)))
    if cycle == .daily { return first }
    return first + " – " + formatter.string(from: Date(timeIntervalSince1970: Double(end - 1)))
  }

  var previous: Self? {
    guard let zone = TimeZone(identifier: zone) else { return nil }
    let prior = Self.last(cycle, at: Date(timeIntervalSince1970: Double(start)), zone: zone)
    return prior?.end == start ? prior : nil
  }

  static func last(_ cycle: ReportCycle, at now: Date, zone: TimeZone = .current) -> Self? {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    calendar.firstWeekday = 2
    let unit: Calendar.Component = cycle == .daily ? .day : .weekOfYear
    guard let end = calendar.dateInterval(of: unit, for: now)?.start,
          let start = calendar.dateInterval(of: unit, for: end.addingTimeInterval(-1))?.start,
          start < end, end <= now, start.timeIntervalSince1970 >= 0 else { return nil }
    return Self(cycle: cycle, start: Int(start.timeIntervalSince1970), end: Int(end.timeIntervalSince1970),
                zone: zone.identifier)
  }
}

private enum ReportMetric: String, CaseIterable, Codable, Sendable {
  case cpu, ram = "ram_adjusted", disk = "disk_available", gpu, download, upload
  case battery, temperature = "cpu_temp_c", fan = "fan1_rpm"
  var label: String {
    switch self {
    case .cpu: return "CPU usage"
    case .ram: return "Memory in use"
    case .disk: return "SSD available"
    case .gpu: return "GPU activity"
    case .download: return "Network received"
    case .upload: return "Network sent"
    case .battery: return "Battery level"
    case .temperature: return "CPU temperature"
    case .fan: return "Fan 1"
    }
  }
  var unit: String {
    switch self {
    case .cpu, .gpu, .battery: return "%"
    case .ram, .disk: return "GiB"
    case .download, .upload: return "MiB/s"
    case .temperature: return "°C"
    case .fan: return "rpm"
    }
  }
}

private struct MetricRollup: Codable, Sendable, Identifiable {
  let id: ReportMetric
  var count = 0
  var mean: Double?
  var low: Double?
  var peak: Double?

  mutating func add(_ x: Double) {
    guard x.isFinite, x >= 0 else { return }
    count += 1
    mean = (mean ?? 0) + (x - (mean ?? 0)) / Double(count)
    low = min(low ?? x, x)
    peak = max(peak ?? x, x)
  }

  var valid: Bool {
    if count == 0 { return mean == nil && low == nil && peak == nil }
    guard count > 0, let low, let mean, let peak else { return false }
    return low >= 0 && low <= mean && mean <= peak && peak.isFinite
  }
}

private struct ReportGit: Codable, Sendable {
  let selected: Int
  let unavailable: Int
  let commits: Int?
  var title: String {
    guard selected > 0 else {
      return unavailable > 0 ? "Git selection unreadable. Hardware totals are still available." : "No Git repositories selected."
    }
    guard let commits else { return "Git total unavailable · \(unavailable) of \(selected) repositories unavailable." }
    return "Git · \(commits) \(commits == 1 ? "commit" : "commits") across \(selected) \(selected == 1 ? "repository" : "repositories")"
  }
}

private struct LocalDigest: Codable, Sendable, Identifiable {
  let id: ReportPeriod
  let samples: Int
  let metrics: [MetricRollup]
  var git: ReportGit?

  static func compute(_ period: ReportPeriod, history: History) throws -> Self {
    var stats = ReportMetric.allCases.map { MetricRollup(id: $0) }
    try Task.checkCancellation()
    let rows = try history.rows(from: period.start, through: period.end - 1, keys: stats.map { $0.id.rawValue })
    for row in rows {
      try Task.checkCancellation()
      for i in stats.indices {
        if let value = row[stats[i].id.rawValue] as? Double { stats[i].add(value) }
      }
    }
    return Self(id: period, samples: rows.count, metrics: stats)
  }

  var valid: Bool {
    guard (0...253402300799).contains(id.start), (1...253402300799).contains(id.end),
          let zone = TimeZone(identifier: id.zone),
          ReportPeriod.last(id.cycle, at: Date(timeIntervalSince1970: Double(id.end)), zone: zone) == id,
          (0...id.minutes).contains(samples), metrics.map(\.id) == ReportMetric.allCases,
          metrics.allSatisfy({ $0.valid && $0.count <= samples }) else { return false }
    if let git {
      guard git.selected >= 0, git.unavailable >= 0, git.unavailable <= max(1, git.selected) else { return false }
      if let n = git.commits { return n >= 0 && git.selected > 0 && git.unavailable == 0 }
    }
    return true
  }
}

// Compare hardware only. Equal repository counts do not establish identical selections.
private enum MeanChange: Equatable {
  case missingCurrent, missingPrevious, sparse, uneven, delta(Double)

  init(_ current: MetricRollup, minutes: Int, previous: MetricRollup, priorMinutes: Int) {
    guard let mean = current.mean, current.count > 0 else { self = .missingCurrent; return }
    guard let prior = previous.mean, previous.count > 0 else { self = .missingPrevious; return }
    // Compare each sensor against its own calendar length, including DST.
    guard current.count * 5 >= minutes * 4, previous.count * 5 >= priorMinutes * 4 else {
      self = .sparse
      return
    }
    // Cross-multiply so exactly ten percentage points qualifies without rounding.
    let difference = abs(current.count * priorMinutes - previous.count * minutes)
    guard difference * 10 <= minutes * priorMinutes else {
      self = .uneven
      return
    }
    self = .delta(mean - prior)
  }

  func label(for metric: ReportMetric) -> String {
    switch self {
    case .missingCurrent: return "No readings"
    case .missingPrevious: return "No prior readings"
    case .sparse: return "Low coverage"
    case .uneven: return "Uneven coverage"
    case .delta(let difference):
      if difference == 0 { return "Same mean" }
      let amount = abs(difference).formatted(.number.precision(.significantDigits(1...3)))
      let units = metric.unit == "%" ? "percentage points" : metric.unit
      return "\(difference > 0 ? "+" : "−")\(amount) \(units)"
    }
  }
}

private struct DigestStore: Codable {
  var automatic = Set<ReportCycle>()
  var includeGit = false
  var items: [LocalDigest] = []
  static let maxBytes = 512 * 1024

  // Preserve saved snapshots across clock rollbacks and time-zone changes.
  // A full cycle can only evict a snapshot for a strictly newer period.
  func accepts(_ period: ReportPeriod) -> Bool {
    let saved = items.filter { $0.id.cycle == period.cycle }
    guard !saved.contains(where: { $0.id == period }) else { return false }
    return saved.count < period.cycle.limit || saved.allSatisfy { $0.id.end < period.end }
  }

  func due(at date: Date, zone: TimeZone = .current) -> [ReportPeriod] {
    ReportCycle.allCases.compactMap { cycle in
      guard automatic.contains(cycle), let id = ReportPeriod.last(cycle, at: date, zone: zone),
            accepts(id) else { return nil }
      return id
    }
  }

  func pausedCycles(at date: Date, zone: TimeZone = .current) -> [ReportCycle] {
    ReportCycle.allCases.filter { cycle in
      guard automatic.contains(cycle), let id = ReportPeriod.last(cycle, at: date, zone: zone),
            !items.contains(where: { $0.id == id }) else { return false }
      return !accepts(id)
    }
  }

  static func hasActivity(_ digest: LocalDigest) -> Bool {
    digest.samples > 0 || (digest.git?.commits ?? 0) > 0
  }

  mutating func add(_ digest: LocalDigest) {
    guard Self.hasActivity(digest), accepts(digest.id) else { return }
    let cycle = digest.id.cycle
    let saved = items.indices.filter { items[$0].id.cycle == cycle }
    if saved.count == cycle.limit,
       let oldest = saved.min(by: { items[$0].id.end < items[$1].id.end }) {
      items.remove(at: oldest)
    }
    items.insert(digest, at: 0)
  }

  static func read(_ url: URL) throws -> Self {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return Self() }
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(fd) }
    var meta = stat()
    guard fstat(fd, &meta) == 0, meta.st_mode & S_IFMT == S_IFREG, meta.st_mode & 0o077 == 0,
          meta.st_uid == geteuid(), meta.st_nlink == 1, (1...maxBytes).contains(Int(meta.st_size)),
          let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: maxBytes),
          data.count == meta.st_size else { throw CocoaError(.fileReadCorruptFile) }
    let store = try JSONDecoder().decode(Self.self, from: data)
    guard ReportCycle.allCases.allSatisfy({ cycle in store.items.filter { $0.id.cycle == cycle }.count <= cycle.limit }),
          Set(store.items.map(\.id)).count == store.items.count,
          store.items.allSatisfy(\.valid) else { throw CocoaError(.fileReadCorruptFile) }
    return store
  }

  func save(_ url: URL) throws {
    let data = try JSONEncoder().encode(self)
    guard data.count <= Self.maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
    try data.write(to: url, options: .atomic) // App-wide umask is 077.
  }
}

// Remember only confirmed empty periods, never failures. Hardware can be backfilled
// by an import. Git may also gain older commits without a selection change.
private struct EmptyPeriods {
  private var entries: [ReportCycle: (period: ReportPeriod, retry: ContinuousClock.Instant?)] = [:]

  mutating func record(_ digest: LocalDigest, now: ContinuousClock.Instant = .now) {
    guard !DigestStore.hasActivity(digest), (digest.git?.unavailable ?? 0) == 0 else { return }
    if let git = digest.git, git.selected > 0, git.commits == nil { return }
    let retry = (digest.git?.selected ?? 0) > 0 ? now + .seconds(3600) : nil
    entries[digest.id.cycle] = (digest.id, retry)
  }

  func shouldCheck(_ period: ReportPeriod, now: ContinuousClock.Instant = .now) -> Bool {
    guard let entry = entries[period.cycle], entry.period == period else { return true }
    return entry.retry.map { now >= $0 } ?? false
  }
}

@MainActor
private final class DigestModel: ObservableObject {
  private let file: URL
  private let history: History
  @Published private(set) var store = DigestStore()
  @Published private(set) var errorText = ""
  @Published private(set) var preview: LocalDigest?
  private var previewBaseline: LocalDigest?
  private var previewPending = false
  private var emptyPeriods = EmptyPeriods()
  @Published private(set) var pausedCycles: [ReportCycle] = []

  func baseline(for report: LocalDigest) -> LocalDigest? {
    guard let prior = report.id.previous else { return nil }
    if preview != nil { return previewBaseline?.id == prior ? previewBaseline : nil }
    return store.items.first { $0.id == prior }
  }
  @Published private(set) var busy = false
  @Published var selected: ReportPeriod?
  @Published private(set) var blocked = false
  @Published private(set) var needsRetry = false
  private var worker: Task<Void, Never>?
  private var generation = 0

  init(directory: URL, history: History = .shared) {
    self.history = history
    file = directory.appendingPathComponent("reports.json")
    do { store = try DigestStore.read(file) }
    catch {
      blocked = true
      errorText = "Couldn’t read reports.json. Scheduling is paused and the file was left untouched."
    }
  }

  var shown: LocalDigest? {
    preview ?? store.items.first { $0.id == selected } ?? store.items.first
  }

  @discardableResult
  func change(_ edit: (inout DigestStore) -> Void) -> Bool {
    guard !blocked else { return false }
    var copy = store
    edit(&copy)
    do {
      try copy.save(file)
      store = copy
      errorText = ""
      return true
    } catch {
      errorText = "Couldn’t save reports. Check free space and profile permissions. Previous settings remain active."
      return false
    }
  }

  // Revocation is immediate even when the profile becomes unwritable.
  // Never turn a failed request to enable collection into a later opt-in.
  func configure(_ edit: (inout DigestStore) -> Void) {
    guard !blocked || needsRetry else { return }
    var next = store
    edit(&next)
    if needsRetry && (!next.automatic.isSubset(of: store.automatic) || (next.includeGit && !store.includeGit)) {
      return
    }
    invalidate()
    if persistSettings(next) { check() }
  }

  func clear() {
    guard !blocked || needsRetry else { return }
    invalidate()
    selected = nil
    store = DigestStore()
    _ = persistSettings(store)
  }

  func retryStop() {
    guard needsRetry else { return }
    _ = persistSettings(store)
  }

  private func persistSettings(_ next: DigestStore) -> Bool {
    do {
      try next.save(file)
      store = next
      pausedCycles = next.pausedCycles(at: Date())
      blocked = false
      needsRetry = false
      errorText = ""
      return true
    } catch {
      store.automatic.formIntersection(next.automatic)
      store.includeGit = store.includeGit && next.includeGit
      blocked = true
      needsRetry = true
      errorText = "Reports are paused for this session. Couldn’t save changes. Retry before quitting or previous settings may resume."
      return false
    }
  }

  func imported(_ source: History) {
    guard source === history else { return }
    invalidate()
    check()
  }

  func invalidate() {
    emptyPeriods = EmptyPeriods()
    generation &+= 1
    worker?.cancel()
    worker = nil
    previewPending = false
    busy = false
    preview = nil
    previewBaseline = nil
  }

  private var preparingQuit = false

  func prepareToQuit() {
    preparingQuit = true
    if busy { invalidate() }
    retryStop()
  }

  func cancelQuit() {
    preparingQuit = false
    check()
  }

  func check(preview cycle: ReportCycle? = nil) {
    guard !ScheduledReports.clearing, !preparingQuit, !busy, !blocked else { return }
    let now = Date()
    if let prior = preview, ReportPeriod.last(prior.id.cycle, at: now) != prior.id {
      preview = nil
      previewBaseline = nil
    }
    let paused = store.pausedCycles(at: now)
    if paused != pausedCycles { pausedCycles = paused }
    let periods: [ReportPeriod]
    if let cycle {
      guard let last = ReportPeriod.last(cycle, at: now) else {
        errorText = "Check the system clock and time zone."
        return
      }
      periods = [last]
    } else {
      periods = store.due(at: now).filter { emptyPeriods.shouldCheck($0) }
    }
    guard !periods.isEmpty else { return }
    let token = generation
    let selection = store.includeGit ? GitReadGate.shared.permit() : nil
    guard selection?.active != false else { return }
    let history = self.history
    busy = true
    previewPending = cycle != nil
    if previewPending { preview = nil; previewBaseline = nil }
    worker = Task {
      defer {
        if token == generation { busy = false; previewPending = false; worker = nil }
      }
      for period in periods {
        guard token == generation else { return }
        do {
          // Previews compare current history. Saved snapshots only use adjacent
          // saved reports, so reopening one never reads or retains more history.
          let prior = cycle == nil ? nil : period.previous
          let compute = Task.detached(priority: .utility) {
            let digest = try LocalDigest.compute(period, history: history)
            let baseline = prior.flatMap { try? LocalDigest.compute($0, history: history) }
            return (digest, baseline)
          }
          var (report, baseline) = try await withTaskCancellationHandler {
            try await compute.value
          } onCancel: { compute.cancel() }
          guard token == generation else { return }
          if let selection {
            let counts = await GitActivity.counts(
              from: Date(timeIntervalSince1970: Double(period.start)),
              to: Date(timeIntervalSince1970: Double(period.end)), permit: selection)
            report.git = ReportGit(selected: counts.repositories, unavailable: counts.unavailable,
                                   commits: counts.complete && counts.repositories > 0 ? counts.total : nil)
          }
          guard token == generation else { return }
          // The local calendar can change while history or Git is being read.
          guard ReportPeriod.last(period.cycle, at: Date()) == period else { continue }
          guard try publish(report, previewOnly: cycle != nil, selection: selection, baseline: baseline) else { return }
        } catch {
          if token == generation { errorText = "Couldn’t build a report from local history. Automatic reports retry in five minutes." }
          return
        }
      }
    }
  }

  // The scan can finish before Forget but resume on the main actor afterward.
  // Recheck its original permit without suspending before preview or storage.
  func publish(_ report: LocalDigest, previewOnly: Bool, selection: GitReadGate.Permit?,
               baseline: LocalDigest? = nil) throws -> Bool {
    guard report.valid else { throw CocoaError(.fileReadCorruptFile) }
    if report.git != nil {
      guard store.includeGit, selection?.active == true else { return false }
    }
    if !previewOnly {
      guard DigestStore.hasActivity(report) else {
        emptyPeriods.record(report)
        return true
      }
      guard store.accepts(report.id) else { return true }
      return change { $0.add(report) }
    }
    previewBaseline = baseline
    preview = report
    selected = nil
    errorText = ""
    return true
  }

  func open(_ period: ReportPeriod) {
    // A pending preview must not take over this selection. Leave a
    // background automatic save running when browsing saved reports.
    if previewPending { invalidate() }
    preview = nil
    previewBaseline = nil
    selected = period
  }
}

private struct DigestView: View {
  @ObservedObject var model: DigestModel
  @State private var confirmClear = false

  private func format(_ value: Double?) -> String {
    value.map { $0.formatted(.number.precision(.significantDigits(1...4))) } ?? "—"
  }

  @ViewBuilder private func comparison(_ report: LocalDigest) -> some View {
    Divider()
    let period = report.id.cycle == .daily ? "day" : "week"
    Text("Mean changes from the previous \(period)").font(.headline)
    if let prior = model.baseline(for: report) {
      Text("\(prior.id.title) · \(prior.samples.formatted()) of \(prior.id.minutes.formatted()) minute slots recorded")
        .font(.callout)
      if prior.samples == 0 {
        Text("No hardware samples in the previous \(period).").foregroundStyle(.secondary)
      } else {
        Text("Each metric needs readings in at least 80% of minutes in both periods. A coverage gap over 10 percentage points hides the change. Missing minutes are excluded.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 7) {
          GridRow {
            Text("Metric").gridColumnAlignment(.leading)
            Text("Prior readings")
            Text("Prior mean")
            Text("Change")
          }.font(.callout.bold())
          ForEach(report.metrics) { current in
            if let previous = prior.metrics.first(where: { $0.id == current.id }) {
              let change = MeanChange(current, minutes: report.id.minutes, previous: previous,
                                      priorMinutes: prior.id.minutes)
              GridRow {
                Text(current.id.label)
                Text(previous.count.formatted())
                Text(previous.mean == nil ? "—" : format(previous.mean) + " " + previous.id.unit)
                Text(change.label(for: current.id))
              }.monospacedDigit().accessibilityElement(children: .combine)
            }
          }
        }
      }
    } else {
      Text(model.preview == nil
        ? "No saved report for the immediately preceding \(period) in this time zone."
        : "The previous \(period)’s history is unavailable.")
        .foregroundStyle(.secondary)
    }
  }

  private func content(_ report: LocalDigest) -> some View {
    VStack(alignment: .leading, spacing: 11) {
      HStack {
        Text(report.id.title).font(.title2.bold())
        Spacer()
        if report.id.zone == TimeZone.current.identifier && report.id.end <= Int(Date().timeIntervalSince1970) {
          Button("Open in Timeline") {
            ActivityTimeline.show(ending: Date(timeIntervalSince1970: Double(report.id.end - 1)),
                                  days: report.id.cycle == .daily ? 1 : 7)
          }.help("Inspect this period with currently available data and selected repositories.")
        }
      }
      Text("\(report.id.cycle.rawValue) · \(report.id.zone) · \(model.preview == nil ? "Saved snapshot" : "Unsaved preview")")
        .foregroundStyle(.secondary)
      if let git = report.git {
        Label(git.title, systemImage: "chevron.left.forwardslash.chevron.right")
        Text("Git reflects the repositories selected when this report was generated.")
          .font(.caption).foregroundStyle(.secondary)
      }
      if report.samples == 0 {
        Label("No hardware readings saved for this period.", systemImage: "clock")
          .foregroundStyle(.secondary)
      } else {
        Text("\(report.samples.formatted()) of \(report.id.minutes.formatted()) minute slots recorded. Missing values are excluded.")
          .font(.callout)
        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 8) {
          GridRow {
            Text("Metric").gridColumnAlignment(.leading)
            Text("Unit").gridColumnAlignment(.leading)
            Text("Readings")
            Text("Low")
            Text("Mean")
            Text("Peak")
          }.font(.headline)
          ForEach(report.metrics) { metric in
            Divider()
            GridRow {
              Text(metric.id.label)
              Text(metric.id.unit)
              Text(metric.count.formatted())
              Text(format(metric.low))
              Text(format(metric.mean))
              Text(format(metric.peak))
            }.monospacedDigit()
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
        comparison(report)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Reports").font(.largeTitle.bold())
        Spacer()
        if model.busy { ProgressView().controlSize(.small) }
        Button("Preview yesterday") { model.check(preview: .daily) }
          .disabled(model.busy || model.blocked)
        Button("Preview last week") { model.check(preview: .weekly) }
          .disabled(model.busy || model.blocked)
      }
      GroupBox {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 18) {
            Text("Save automatically").font(.headline)
            ForEach(ReportCycle.allCases, id: \.self) { cycle in
              Toggle(cycle.rawValue, isOn: Binding(
                get: { model.store.automatic.contains(cycle) },
                set: { enabled in
                  model.configure { settings in
                    if enabled { settings.automatic.insert(cycle) }
                    else { settings.automatic.remove(cycle) }
                  }
                }))
                .disabled(model.needsRetry && !model.store.automatic.contains(cycle))
            }
            Spacer()
            Toggle("Include Git totals", isOn: Binding(get: { model.store.includeGit },
                set: { value in model.configure { $0.includeGit = value } }))
              .disabled(model.needsRetry && !model.store.includeGit)
          }
          Text("Ops Local saves the last completed day or Monday–Sunday week with hardware readings or Git commits. It checks only the most recent period while open.")
          Text("This profile keeps 30 daily and 12 weekly reports. Nothing is sent. Previews aren’t saved.")
        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(5)
      }.disabled(model.blocked && !model.needsRetry)
      if !model.pausedCycles.isEmpty {
        let cycles = model.pausedCycles.map(\.rawValue).joined(separator: ", ")
        Text("\(cycles) saving paused to preserve newer reports. Check the clock and time zone. Saving resumes for a newer period.")
          .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
      }
      if !model.errorText.isEmpty {
        HStack {
          Text(model.errorText).foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
          if model.needsRetry { Button("Retry saving") { model.retryStop() } }
        }
      }
      HStack {
        Menu("Saved reports (\(model.store.items.count))") {
          ForEach(model.store.items) { report in
            Button("\(report.id.cycle.rawValue) · \(report.id.title) · \(report.id.zone)") {
              model.open(report.id)
            }
          }
        }.fixedSize().disabled(model.store.items.isEmpty)
        Spacer()
        Button("Clear reports…", role: .destructive) { confirmClear = true }
          .disabled((model.blocked && !model.needsRetry) || (model.store.items.isEmpty && model.store.automatic.isEmpty && !model.store.includeGit && model.preview == nil))
      }
      Divider()
      ScrollView {
        if let report = model.shown {
          content(report)
        } else {
          Text(model.busy ? "Preparing a local report…" : "Preview a report or choose an automatic schedule.")
            .foregroundStyle(.secondary).padding(.top, 36)
        }
      }
    }
    .padding(20)
    .alert("Clear all saved reports and stop scheduling?", isPresented: $confirmClear) {
      Button("Clear and stop", role: .destructive) { model.clear() }
      Button("Cancel", role: .cancel) {}
    } message: { Text("This removes this profile’s reports and resets report settings. Original hardware history and repositories remain untouched.") }
  }
}

@MainActor
enum ScheduledReports {
  private static var model: DigestModel?
  private static var window: NSWindow?
  private static var timer: Timer?
  private static var selectionObserver: NSObjectProtocol?
  private static var changeObservers: [NSObjectProtocol] = []

  private static func observeChanges(_ state: DigestModel) -> [NSObjectProtocol] {
    let imported = Notification.Name("opsLocalHardwareImported")
    let names: [Notification.Name] = [imported, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange, .NSCalendarDayChanged]
    return names.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
        if name == imported {
          guard let source = note.object as? History else { return }
          MainActor.assumeIsolated { state.imported(source) }
        } else {
          MainActor.assumeIsolated {
            state.invalidate()
            state.check()
          }
        }
      }
    }
  }

  fileprivate static var clearing = false
  static func beginClear() {
    clearing = true
    model?.invalidate()
  }

  static func endClear() {
    model?.invalidate()
    clearing = false
  }

  private static func observeSelection(_ state: DigestModel) -> NSObjectProtocol {
    NotificationCenter.default.addObserver(
      forName: Notification.Name("opsLocalGitSelectionChanged"), object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        guard state.store.includeGit else { return }
        state.invalidate()
        state.check()
      }
    }
  }

  static func start() {
    guard model == nil else { return }
    let state = DigestModel(directory: liveState)
    model = state
    selectionObserver = observeSelection(state)
    changeObservers = observeChanges(state)
    let poll = Timer(timeInterval: 300, repeats: true) { _ in
      Task { @MainActor in state.check() }
    }
    poll.tolerance = 20
    timer = poll
    RunLoop.main.add(poll, forMode: .common)
    state.check()
  }

  static func show() {
    start()
    guard let model else { return }
    model.check()
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 730),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
      panel.title = profileName.map { "Reports · \($0)" } ?? "Reports · Ops Local"
      panel.isRestorable = false
      panel.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: DigestView(model: model))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width: 680, height: 465)
      panel.setContentSize(NSSize(width: 760, height: 730))
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  #if OPS_TEST
  static func test() {
    do { try fixtures() } catch { fatalError("Local report fixture failed: \(error)") }
  }

  private static func fixtures() throws {
    let iso = ISO8601DateFormatter()
    let zone = TimeZone(identifier: "America/New_York")!
    let monday = iso.date(from: "2026-03-09T04:00:00Z")!
    let day = ReportPeriod.last(.daily, at: monday, zone: zone)!
    let week = ReportPeriod.last(.weekly, at: monday, zone: zone)!
    precondition(day.minutes == 23 * 60 && week.minutes == 167 * 60)
    precondition(week.end == day.end && day.end == Int(monday.timeIntervalSince1970))
    let autumn = iso.date(from: "2026-11-02T05:00:00Z")!
    precondition(ReportPeriod.last(.daily, at: autumn, zone: zone)?.minutes == 25 * 60)
    precondition(ReportPeriod.last(.weekly, at: monday.addingTimeInterval(100), zone: zone) == week)
    let priorDay = day.previous!
    precondition(priorDay.end == day.start && priorDay.minutes == 1440)
    precondition(week.previous!.end == week.start && week.previous!.minutes == 10080)
    func change(_ count: Int, _ prior: Int, _ mean: Double = 12) -> MeanChange {
      MeanChange(MetricRollup(id: .cpu, count: count, mean: count == 0 ? nil : mean), minutes: day.minutes,
                 previous: MetricRollup(id: .cpu, count: prior, mean: prior == 0 ? nil : 10), priorMinutes: priorDay.minutes)
    }
    let weekly = MeanChange(MetricRollup(id: .ram, count: week.minutes, mean: 8.5), minutes: week.minutes,
                            previous: MetricRollup(id: .ram, count: 10080, mean: 9), priorMinutes: 10080)
    precondition(weekly == .delta(-0.5))
    precondition(change(1104, 1152) == .delta(2))
    precondition(change(1103, 1152) == .sparse && change(1104, 1151) == .sparse)
    precondition(change(1380, 1296, 0) == .delta(-10) && change(1380, 1295) == .uneven)
    precondition(change(0, 1440) == .missingCurrent && change(1380, 0) == .missingPrevious)
    precondition(change(1380, 1440, 10).label(for: .cpu) == "Same mean")
    precondition(change(1380, 1440).label(for: .cpu).contains("percentage points"))
    precondition(change(1380, 1440).label(for: .ram).hasSuffix("GiB"))
    let fs = FileManager.default
    let directory = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fs.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fs.removeItem(at: directory) }
    let profile = DigestModel(directory: directory)
    precondition(profile.store.due(at: monday).isEmpty && !profile.store.includeGit)
    let history = History(directory: directory, clock: { day.end + 360 })
    let empty = try LocalDigest.compute(day, history: history)
    precondition(empty.samples == 0 && empty.valid && empty.metrics.allSatisfy { $0.mean == nil })
    for item in [(day.start - 61, 44), (day.start, 0), (day.end - 60, 80), (day.end, 67)] {
      precondition(history.record(["at": item.0, "cpu": item.1, "private": "secret-fixture"]))
    }
    let digest = try LocalDigest.compute(day, history: history)
    precondition(digest.samples == 2 && digest.metrics.first?.mean == 40 && digest.metrics.first?.low == 0)
    precondition(digest.valid && digest.metrics.last?.mean == nil)
    var store = DigestStore()
    store.automatic = [.daily, .weekly]
    precondition(store.due(at: monday, zone: zone) == [day, week])
    var cache = EmptyPeriods()
    let instant = ContinuousClock.now
    cache.record(empty, now: instant)
    precondition(!cache.shouldCheck(day, now: instant + .seconds(7200)))
    precondition(cache.shouldCheck(week) && cache.shouldCheck(priorDay))
    var gitEmpty = empty
    gitEmpty.git = ReportGit(selected: 1, unavailable: 0, commits: 0)
    cache.record(gitEmpty, now: instant)
    precondition(!cache.shouldCheck(day, now: instant + .seconds(3599)))
    precondition(cache.shouldCheck(day, now: instant + .seconds(3600)))
    cache = EmptyPeriods()
    gitEmpty.git = ReportGit(selected: 1, unavailable: 1, commits: nil)
    cache.record(gitEmpty, now: instant)
    precondition(cache.shouldCheck(day, now: instant))
    store.add(empty)
    precondition(store.items.isEmpty && store.due(at: monday, zone: zone) == [day, week])
    store.add(digest)
    store.add(digest)
    precondition(store.items.count == 1 && store.due(at: monday, zone: zone) == [week])
    precondition(store.due(at: autumn, zone: zone).count == 2)
    for i in 1...96 {
      let instant = monday.addingTimeInterval(Double(i) * 86400)
      for period in store.due(at: instant, zone: zone) {
        store.add(LocalDigest(id: period, samples: digest.samples, metrics: digest.metrics))
      }
    }
    precondition(store.items.count == 42)
    let retained = store.items.map(\.id)
    precondition(store.due(at: monday, zone: zone).isEmpty)
    precondition(store.pausedCycles(at: monday, zone: zone) == [.daily, .weekly])
    precondition(store.pausedCycles(at: autumn, zone: zone).isEmpty)
    store.add(digest)
    store.add(LocalDigest(id: week, samples: digest.samples, metrics: digest.metrics))
    for period in store.due(at: autumn, zone: zone) {
      store.add(LocalDigest(id: period, samples: 0, metrics: empty.metrics))
    }
    precondition(store.items.map(\.id) == retained)
    var gitOnly = empty
    gitOnly.git = ReportGit(selected: 1, unavailable: 0, commits: 1)
    var gitStore = DigestStore()
    gitStore.add(gitOnly)
    precondition(gitStore.items.count == 1)
    let path = directory.appendingPathComponent("reports.json")
    try store.save(path)
    let read = try DigestStore.read(path)
    precondition(read.items.count == 42 && read.automatic.count == 2)
    var withGit = digest
    withGit.git = ReportGit(selected: 0, unavailable: 1, commits: nil)
    precondition(withGit.valid && withGit.git!.title.contains("unreadable"))
    withGit.git = ReportGit(selected: 1, unavailable: 1, commits: 0)
    precondition(!withGit.valid)
    withGit.git = ReportGit(selected: 1, unavailable: 0, commits: 0)
    precondition(withGit.valid && withGit.git!.title.contains("0 commits"))
    let bytes = try Data(contentsOf: path)
    precondition(!String(decoding: bytes, as: UTF8.self).contains("secret-fixture"))
    let attributes = try fs.attributesOfItem(atPath: path.path)
    precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    // Use a separate, non-full set to exercise out-of-order adjacent reports.
    try DigestStore(automatic: [.daily, .weekly]).save(path)
    let second = DigestModel(directory: directory)
    // Existing files retain their schema and settings. Do not bridge missing days.
    let adjacent = try LocalDigest.compute(priorDay, history: history)
    let skipped = LocalDigest(id: priorDay.previous!, samples: digest.samples, metrics: digest.metrics)
    let otherZone = ReportPeriod.last(.daily, at: Date(timeIntervalSince1970: Double(day.start)),
                                      zone: TimeZone(identifier: "America/Toronto")!)!
    precondition(otherZone.start == priorDay.start && otherZone.end == day.start && otherZone != priorDay)
    let elsewhere = try LocalDigest.compute(otherZone, history: history)
    precondition(second.change { $0.add(skipped); $0.add(elsewhere); $0.add(digest) })
    second.open(day)
    precondition(second.baseline(for: digest) == nil)
    precondition(second.change { $0.add(adjacent) })
    precondition(second.baseline(for: digest)?.metrics.first?.mean == 44)
    precondition(second.store.automatic == [.daily, .weekly] && !second.store.includeGit)
    let view = NSHostingView(rootView: DigestView(model: second))
    view.sizingOptions = []
    view.frame = NSRect(x: 0, y: 0, width: 680, height: 465)
    view.layoutSubtreeIfNeeded()
    second.clear()
    let cleared = try DigestStore.read(path)
    precondition(cleared.items.isEmpty && cleared.automatic.isEmpty)
    // Simulate a finished scan whose main-actor continuation runs after
    // revocation, including the case where a new selection is active again.
    let gate = GitReadGate()
    let completed = gate.permit()
    second.configure { $0.includeGit = true }
    let observer = observeSelection(second)
    let shown = try second.publish(withGit, previewOnly: true, selection: completed)
    precondition(shown && second.preview != nil)
    gate.pause()
    NotificationCenter.default.post(name: Notification.Name("opsLocalGitSelectionChanged"), object: nil)
    precondition(second.preview == nil)
    NotificationCenter.default.removeObserver(observer)
    gate.resume()
    let before = try Data(contentsOf: path)
    for previewOnly in [false, true] {
      let accepted = try second.publish(withGit, previewOnly: previewOnly, selection: completed)
      precondition(!accepted && second.preview == nil && second.store.items.isEmpty)
    }
    let after = try Data(contentsOf: path)
    precondition(before == after)
    let savedCurrent = try second.publish(withGit, previewOnly: false, selection: gate.permit())
    precondition(savedCurrent && second.store.items.count == 1)
    second.clear()

    let failed = DigestModel(directory: directory.appendingPathComponent("not-present"))
    failed.configure { $0.includeGit = true }
    precondition(failed.blocked && !failed.busy && !failed.store.includeGit)

    precondition(failed.needsRetry)
    try fs.createDirectory(at: directory.appendingPathComponent("not-present"), withIntermediateDirectories: false)
    failed.retryStop()
    precondition(!failed.needsRetry && !failed.store.includeGit && !failed.blocked)

    // Preserve existing reports on pause. A failed Clear must stay empty
    // in memory, then persist the deletion on retry.
    let saved = directory.appendingPathComponent("saved-report")
    for clearAll in [false, true] {
      var existing = DigestStore(automatic: [.daily], includeGit: true)
      existing.add(digest)
      try existing.save(path)
      let pending = DigestModel(directory: directory, history: history)
      pending.check(preview: .daily)
      precondition(pending.busy)
      try fs.moveItem(at: path, to: saved)
      try fs.createDirectory(at: path, withIntermediateDirectories: false)
      if clearAll { pending.clear() }
      else {
        pending.configure { $0.includeGit = false }
        pending.configure { $0.automatic.remove(.daily) }
      }
      precondition(pending.blocked && pending.needsRetry && !pending.busy)
      precondition(pending.store.automatic.isEmpty && !pending.store.includeGit)
      precondition(pending.store.items.count == (clearAll ? 0 : 1))
      try fs.removeItem(at: path)
      try fs.moveItem(at: saved, to: path)
      pending.check()
      pending.configure { $0.includeGit = true }
      precondition(!pending.busy && !pending.store.includeGit && pending.needsRetry)
      pending.retryStop()
      let restored = try DigestStore.read(path)
      precondition(!pending.blocked && !pending.needsRetry && !pending.busy)
      precondition(restored.automatic.isEmpty && !restored.includeGit && restored.items.count == (clearAll ? 0 : 1))
    }

    // An empty scheduled period is not reread on every poll. New records
    // in this profile invalidate both the negative result and a pending preview.
    let missing = directory.appendingPathComponent("backfill")
    try fs.createDirectory(at: missing, withIntermediateDirectories: false)
    let backfill = History(directory: missing)
    let reports = DigestModel(directory: missing, history: backfill)
    let observers = observeChanges(reports)
    defer { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
    let yesterday = ReportPeriod.last(.daily, at: Date())!
    let blank = try LocalDigest.compute(yesterday, history: backfill)
    precondition(reports.change { $0.automatic = [.daily] })
    let skippedEmpty = try reports.publish(blank, previewOnly: false, selection: nil)
    precondition(skippedEmpty)
    reports.check()
    precondition(!reports.busy && reports.store.items.isEmpty)
    reports.check(preview: .daily)
    precondition(reports.busy)
    let imported = Notification.Name("opsLocalHardwareImported")
    NotificationCenter.default.post(name: imported, object: history)
    precondition(reports.busy)
    precondition(backfill.record(["at": yesterday.start + 60, "cpu": 3]))
    NotificationCenter.default.post(name: imported, object: backfill)
    let deadline = Date().addingTimeInterval(10)
    while reports.busy && Date() < deadline {
      _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    precondition(!reports.busy && reports.preview == nil && reports.store.items.first?.samples == 1)
    let visible = try reports.publish(blank, previewOnly: true, selection: nil)
    precondition(visible && reports.preview != nil)
    NotificationCenter.default.post(name: imported, object: backfill)
    precondition(reports.preview == nil && reports.store.items.count == 1)
    let previous = try LocalDigest.compute(yesterday.previous!, history: backfill)
    let obsolete = try reports.publish(previous, previewOnly: true, selection: nil)
    precondition(obsolete)
    reports.check()
    precondition(reports.preview == nil && !reports.busy)

    let recent = History(directory: directory)
    for cycle in ReportCycle.allCases {
      let period = ReportPeriod.last(cycle, at: Date())!
      precondition(recent.record(["at": period.start + 60, "cpu": 5]))
    }
    let live = DigestModel(directory: directory, history: recent)
    func waitForCheck() {
      let deadline = Date().addingTimeInterval(10)
      while live.busy && Date() < deadline {
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
      }
      precondition(!live.busy && live.errorText.isEmpty)
    }
    live.check(preview: .daily)
    waitForCheck()
    precondition(live.preview != nil && live.store.items.isEmpty)
    precondition(live.baseline(for: live.preview!)?.id == live.preview!.id.previous)
    live.configure { $0.automatic = [.daily, .weekly] }
    precondition(live.busy)
    waitForCheck()
    precondition(live.store.items.count == 2)
    let savedWeek = live.store.items.first { $0.id.cycle == .weekly }!.id
    live.check(preview: .daily)
    precondition(live.busy)
    live.open(savedWeek)
    precondition(!live.busy && live.preview == nil && live.shown?.id == savedWeek)
    live.check()
    precondition(!live.busy && live.store.items.count == 2)
    live.clear()
    live.configure { $0.automatic = [.daily] }
    live.prepareToQuit()
    live.check()
    precondition(!live.busy && live.store.items.isEmpty)
    live.cancelQuit()
    precondition(live.busy)
    live.clear()
    precondition(live.store.items.isEmpty && !live.busy)
    try Data("invalid".utf8).write(to: path)
    let invalid = DigestModel(directory: directory)
    precondition(invalid.blocked && !invalid.change { $0.includeGit = true })
    let untouched = try Data(contentsOf: path)
    precondition(untouched == Data("invalid".utf8))
    print("Daily and weekly reports passed DST, adjacent comparisons, coverage thresholds, duplicates, catch-up, retention, clear and malformed state tests.")
  }
  #endif
}

extension ScheduledReports {
  @MainActor static func retryPendingOptOut() -> Bool {
    model?.prepareToQuit()
    return model?.needsRetry == true
  }

  static func cancelQuit() { model?.cancelQuit() }
}
