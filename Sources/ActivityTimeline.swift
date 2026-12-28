import AppKit
import SwiftUI

// Partition actual elapsed time within local calendar days. Closed-open
// boundaries keep adjacent minutes distinct even when the clock rolls back.
private struct TimelineInterval: Identifiable, Sendable {
  let start: Int
  let end: Int
  var activityEnd: Int?
  var id: Int { start }
  var slots: Int { (end - 1) / 60 - start / 60 + 1 }
  var samples = 0
  var cpu = Reading()
  var memory = Reading()
  var gpu = Reading()
  var commits: Int?
  var quotas: [String: Double] = [:]
  var appTime: (seconds: Int, apps: Int)?
  var workflows: (passed: Int, failed: Int, unknown: Int)?
  var hasData: Bool {
    samples > 0 || (commits ?? 0) > 0 || !quotas.isEmpty || appTime != nil || workflows != nil
  }

  mutating func updateActivity(
    apps: (Date, Date) -> (seconds: Int, apps: Int)?,
    runs: (Date, Date) -> (passed: Int, failed: Int, unknown: Int)?
  ) {
    let from = Date(timeIntervalSince1970: Double(start))
    let to = Date(timeIntervalSince1970: Double(activityEnd ?? end))
    appTime = apps(from, to)
    workflows = runs(from, to)
  }

  var appLabel: String? {
    guard let appTime else { return nil }
    let duration = Duration.seconds(appTime.seconds).formatted(.units(allowed: [.hours, .minutes, .seconds]))
    return "Estimated \(duration) in \(appTime.apps) " + (appTime.apps == 1 ? "app" : "apps")
  }

  var workflowLabel: String? {
    guard let workflows else { return nil }
    // Unknown includes undated rejected files. Never count them as runs in this interval.
    let counts = "\(workflows.passed) passed · \(workflows.failed) failed"
    return workflows.unknown > 0 ? counts + " · incomplete results" : counts
  }

  struct Reading: Sendable {
    var count = 0
    private(set) var mean: Double?
    private(set) var peak: Double?

    mutating func add(_ raw: Any?, limit: Double) {
      guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            (0...limit).contains(number.doubleValue) else { return }
      let value = number.doubleValue
      count += 1
      let old = mean ?? 0
      mean = old + (value - old) / Double(count)
      peak = max(peak ?? 0, value)
    }
  }

  static func periods(ending date: Date, days: Int, now: Date, calendar: Calendar) -> [Self] {
    // Some local days begin at 01:00. Adding days to that wall time would
    // include the next day's first hour and drop the start of the week.
    guard [1, 7].contains(days),
          let last = calendar.dateInterval(of: .day, for: min(date, now)) else { return [] }
    var first = last.start
    for _ in 1..<days {
      first = calendar.startOfDay(for: first.addingTimeInterval(-1))
    }
    var lower = Int(first.timeIntervalSince1970)
    let upper = min(Int(last.end.timeIntervalSince1970), Int(now.timeIntervalSince1970) + 1)
    var result: [Self] = []
    while lower < upper {
      let next: Int
      if days == 1 {
        next = lower + 3600
      } else {
        guard let interval = calendar.dateInterval(of: .day, for: Date(timeIntervalSince1970: Double(lower)))
        else { return [] }
        next = Int(interval.end.timeIntervalSince1970)
      }
      guard next > lower, result.count < 30 else { return [] }
      result.append(Self(start: lower, end: min(next, upper)))
      lower = next
    }
    return result
  }

  static func hardware(_ periods: [Self], from history: History) throws -> [Self] {
    guard let first = periods.first, let last = periods.last else { return [] }
    let rows = try history.rows(from: first.start, through: last.end - 1, keys: ["cpu", "gpu", "ram_adjusted"])
    var result = periods
    var index = 0
    // SQLite returns at most one row per minute, oldest first.
    for row in rows {
      guard let at = row["at"] as? Int else { continue }
      while index < result.count && at >= result[index].end { index += 1 }
      guard index < result.count, at >= result[index].start else { continue }
      result[index].samples += 1
      result[index].cpu.add(row["cpu"], limit: 100)
      result[index].gpu.add(row["gpu"], limit: 100)
      result[index].memory.add(row["ram_adjusted"], limit: Double.greatestFiniteMagnitude)
    }
    return result
  }

  mutating func merge(git: [Int: Int]?, peaks: [Int: [String: Double]]?) {
    commits = git == nil ? nil : 0
    quotas = [:]
    for minute in (start / 60)...((end - 1) / 60) {
      if let count = git?[minute], count > 0 { commits? += count }
      if let readings = peaks?[minute] {
        for (name, value) in readings where (0...100).contains(value) {
          quotas[name] = max(quotas[name] ?? 0, value)
        }
      }
    }
  }

  func label(days: Int) -> String {
    let date = Date(timeIntervalSince1970: Double(start))
    if days == 7 { return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) }
    return date.formatted(.dateTime.hour().minute().timeZone(.specificName(.short)))
  }
}

private func timelineValue(_ value: Double?, _ unit: String) -> String {
  guard let value else { return "—" }
  return value.formatted(.number.precision(.fractionLength(1))) + unit
}

private struct TimelineRow: View {
  let item: TimelineInterval
  let days: Int
  let hardwareFailed: Bool
  let gitStatus: String
  let quotaUnavailable: Bool
  @State private var expanded = false

  private var peaks: String {
    if quotaUnavailable { return "History off or unavailable" }
    if item.quotas.isEmpty { return "No saved observation" }
    return item.quotas.keys.sorted().map {
      $0 + " " + timelineValue(item.quotas[$0], "%")
    }.joined(separator: " · ")
  }

  private var coverage: String {
    hardwareFailed ? "Unavailable" : "\(item.samples)/\(item.slots)"
  }

  private var readings: String {
    let hardware = "Minutes \(coverage), peak CPU \(timelineValue(item.cpu.peak, "%")), mean memory \(timelineValue(item.memory.mean, " GiB")), peak GPU \(timelineValue(item.gpu.peak, "%"))"
    let git = item.commits.map { "\($0) commits" } ?? gitStatus
    return [hardware, git, peaks, item.appLabel, item.workflowLabel.map { "Workflows " + $0 }]
      .compactMap { $0 }.joined(separator: ", ")
  }

  var body: some View {
    DisclosureGroup(isExpanded: $expanded) {
      VStack(alignment: .leading, spacing: 5) {
        Text("\(Date(timeIntervalSince1970: Double(item.start)).formatted(date: .abbreviated, time: .standard)) – \(Date(timeIntervalSince1970: Double(item.end - 1)).formatted(date: .abbreviated, time: .standard))")
          .font(.callout.weight(.semibold))
        if hardwareFailed {
          Text("Hardware history unavailable.")
        } else if item.samples == 0 {
          Text("No hardware samples in this interval.")
        } else {
          Text("CPU mean \(timelineValue(item.cpu.mean, "%")) · \(item.cpu.count) CPU, \(item.memory.count) memory and \(item.gpu.count) GPU readings")
        }
        Text(item.commits.map { "Git · \($0) " + ($0 == 1 ? "commit" : "commits") } ?? gitStatus)
        Text("Weekly quota peaks · " + peaks)
        if let end = item.activityEnd, end > item.end {
          Text("App and workflow activity through \(Date(timeIntervalSince1970: Double(end - 1)).formatted(date: .abbreviated, time: .standard))")
        }
        Text("App activity · " + (item.appLabel ?? "Off or no saved time"))
        Text("Workflow results · " + (item.workflowLabel ?? "No confirmed runs or source unavailable"))
      }
      .font(.callout).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 8).textSelection(.enabled)
    } label: {
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 2) {
          Text(item.label(days: days)).fontWeight(.medium)
          if let apps = item.appLabel { Text(apps).font(.caption).foregroundStyle(.secondary) }
          if let runs = item.workflowLabel { Text(runs).font(.caption).foregroundStyle(.secondary) }
        }
        Spacer(minLength: 0)
        Text(coverage).frame(width: 99, alignment: .trailing)
        Text(timelineValue(item.cpu.peak, "%")).frame(width: 78, alignment: .trailing)
        Text(timelineValue(item.memory.mean, " GiB")).frame(width: 100, alignment: .trailing)
        Text(timelineValue(item.gpu.peak, "%")).frame(width: 78, alignment: .trailing)
        Text(item.commits.map(String.init) ?? "—").frame(width: 70, alignment: .trailing)
        Image(systemName: item.quotas.isEmpty ? "minus" : "chart.bar.fill")
          .foregroundStyle(item.quotas.isEmpty ? Color.secondary : Color.accentColor)
          .frame(width: 50)
      }
      .monospacedDigit().contentShape(Rectangle())
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(item.label(days: days))
      .accessibilityValue(readings)
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
    .background(expanded ? Color.accentColor.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 8))
  }
}

// One read of each authorized in-memory index per range, independent of
// interval visibility and Git completion. Never retain session or model IDs.
private struct TimelineSessions {
  var lines: [String] = []
  var coverage: String?
  var range: Range<Date>?

  var intervalLabel: String? {
    guard let range else { return nil }
    let style = Date.FormatStyle.dateTime.year().month().day().hour().minute().second().timeZone(.specificName(.short))
    return "From " + range.lowerBound.formatted(style) + " until " + range.upperBound.formatted(style) + " (exclusive)"
  }

  static func line(_ value: UsageMetadataSummary) -> String {
    let prefix = value.provider + " · "
    if let status = value.status { return prefix + status }
    guard value.updated != nil else { return prefix + "Waiting for a scan" }
    var parts = [value.provider]
    if value.events == 0 {
      parts.append("No matching events")
    } else {
      parts.append(value.events == 1 ? "1 event" : "\(value.events.formatted()) events")
      if value.sessions > 0 {
        let unit = value.sessions == 1 ? "session" : "sessions"
        parts.append("\(value.sessions.formatted()) identified \(unit)")
      } else { parts.append("Session count unavailable") }
      if value.incomplete < value.events { parts.append("\(value.tokens.formatted()) tokens") }
      if let cost = value.estimate, cost.isFinite, cost >= 0, (1...value.events).contains(value.priced) {
        let amount = cost > 0 && cost < 0.01 ? "<$0.01" : cost.formatted(.currency(code: "USD"))
        parts.append("\(amount) est. (\(value.priced)/\(value.events) priced)")
      }
      if value.incomplete > 0 {
        parts.append(value.incomplete == 1 ? "1 missing token count" : "\(value.incomplete.formatted()) missing token counts")
      }
    }
    if value.partial || value.incomplete > 0 || value.unidentifiedEvents > 0 { parts.append("Partial") }
    return parts.joined(separator: " · ")
  }

  mutating func read(_ intervals: [TimelineInterval], now: Date,
                     usage: (Date, Date) -> [UsageMetadataSummary], gemini: (Date, Date) -> String?) {
    self = Self()
    guard let first = intervals.first, let last = intervals.last else { return }
    let from = Date(timeIntervalSince1970: Double(first.start))
    let to = Date(timeIntervalSince1970: Double(last.end))
    let cutoff = Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970 - 30 * 86400))
    guard to > cutoff else {
      coverage = "Outside the last 30 days"
      return
    }
    let lower = max(from, cutoff)
    range = lower..<to
    lines = usage(lower, to).map(Self.line)
    if let summary = gemini(lower, to) { lines.append(summary) }
    if lines.isEmpty { coverage = "No enabled session sources" }
    else if lower > from { coverage = "Partial range · last 30 days only" }
  }
}

private struct TimelineSnapshot {
  var rows: [TimelineInterval]
  let hardwareFailed: Bool
  var gitStatus: String
  var quotaUnavailable: Bool
  let at: Date
  var sessions = TimelineSessions()

  // Redraws, Git completion and collapsed disclosures never walk the session indexes.
  var sessionRequest: UUID?

  mutating func invalidateSessions(expanded: Bool) {
    sessions = TimelineSessions()
    sessionRequest = expanded ? UUID() : nil
  }

  mutating func updateSessions(_ request: UUID, now: Date, days: Int, calendar: Calendar,
                               usage: (Date, Date) -> [UsageMetadataSummary], gemini: (Date, Date) -> String?) {
    guard sessionRequest == request, let end = rows.last?.end else { return }
    // The hardware snapshot may predate a completed scan. Keep its selected
    // calendar date but include newly observed events through the current second.
    let day = Date(timeIntervalSince1970: Double(end - 1))
    let periods = TimelineInterval.periods(ending: day, days: days, now: now, calendar: calendar)
    sessions.read(periods, now: now, usage: usage, gemini: gemini)
  }

  mutating func clearQuota() {
    quotaUnavailable = true
    for i in rows.indices { rows[i].quotas.removeAll() }
  }

  // Keep an open bucket current without re-reading Git or hardware on every
  // workflow notification. A new bucket requires a fresh hardware snapshot.
  mutating func advanceActivity(ending: Date, days: Int, now: Date, calendar: Calendar) -> Bool {
    let current = TimelineInterval.periods(ending: ending, days: days, now: now, calendar: calendar)
    guard let last = current.last, let old = rows.last, (old.activityEnd ?? old.end) <= last.end,
          rows.map(\.start) == current.map(\.start) else { return false }
    rows[rows.count - 1].activityEnd = last.end
    return true
  }

  @MainActor mutating func updateActivity() {
    for i in rows.indices {
      rows[i].updateActivity(apps: AppActivity.summary, runs: WorkflowResults.summary)
    }
  }

  mutating func finishGit(_ git: GitActivityCounts, peaks: [Int: [String: Double]]?) {
    gitStatus = Self.gitLabel(git)
    quotaUnavailable = peaks == nil
    for i in rows.indices {
      rows[i].merge(git: git.complete ? git.perMinute : nil, peaks: peaks)
    }
  }

  static func gitLabel(_ git: GitActivityCounts) -> String {
    if git.unavailable > 0 { return "Git · Incomplete read. Check Git activity." }
    guard git.complete else { return "Git · No repositories selected" }
    let commits = git.total == 1 ? "1 commit" : "\(git.total) commits"
    return "Git · \(commits) in \(git.repositories) " + (git.repositories == 1 ? "repository" : "repositories")
  }
}

private struct TimelineViewContent: View {
  @State private var date = Date()
  @State private var followsToday = true
  @State private var days = 1
  @State private var hideGaps = false
  @State private var sessionsExpanded = false
  @State private var snapshot: TimelineSnapshot?
  @State private var refreshID = UUID()
  @State private var failed = false

  init(ending: Date, days: Int) {
    let selection = min(Date(), ending)
    _date = State(initialValue: selection)
    _followsToday = State(initialValue: Calendar.current.isDateInToday(selection))
    _days = State(initialValue: days == 7 ? 7 : 1)
  }

  private func refresh() {
    snapshot = nil
    failed = false
    refreshID = UUID()
  }

  private func select(_ chosen: Date) {
    date = min(chosen, Date())
    followsToday = Calendar.current.isDateInToday(date)
    refresh()
  }

  private func calendarChanged() {
    date = followsToday ? Date() : min(date, Date())
    refresh()
  }

  private func move(_ amount: Int) {
    guard let next = Calendar.current.date(byAdding: .day, value: amount, to: date) else { return }
    select(max(next, Date(timeIntervalSince1970: 14 * 86400)))
  }

  @MainActor private func load() async {
    let token = refreshID
    let at = Date()
    let intervals = TimelineInterval.periods(ending: date, days: days, now: at, calendar: .current)
    guard let first = intervals.first, let last = intervals.last else { failed = true; return }
    let from = Date(timeIntervalSince1970: Double(first.start))
    let to = Date(timeIntervalSince1970: Double(last.end))
    let measurements = await Task.detached(priority: .utility) {
      try? TimelineInterval.hardware(intervals, from: .shared)
    }.value
    guard token == refreshID, !Task.isCancelled else { return }
    // Keep hardware usable during a slow or unavailable local repository read.
    let quota = QuotaDashboard.peaks(from: from, to: to)
    var rows = measurements ?? intervals
    for i in rows.indices { rows[i].merge(git: nil, peaks: quota) }
    var report = TimelineSnapshot(rows: rows, hardwareFailed: measurements == nil,
                                  gitStatus: "Checking local Git activity…", quotaUnavailable: quota == nil, at: at)
    // A workflow result may arrive while hardware loads, before there is
    // a snapshot to receive the notification.
    guard report.advanceActivity(ending: date, days: days, now: Date(), calendar: .current) else {
      refresh()
      return
    }
    report.updateActivity()
    report.invalidateSessions(expanded: sessionsExpanded)
    snapshot = report
    try? await Task.sleep(nanoseconds: 200_000_000)
    guard token == refreshID, !Task.isCancelled else { return }
    let git = await GitActivity.counts(from: from, to: to)
    guard token == refreshID, !Task.isCancelled else { return }
    // Start from the current snapshot so revocations during the Git read stick.
    snapshot?.finishGit(git, peaks: QuotaDashboard.peaks(from: from, to: to))
  }

  private var controls: some View {
    HStack(spacing: 10) {
      Picker("Timeline range", selection: Binding(get: { days }, set: { days = $0; refresh() })) {
        Text("1 day").tag(1)
        Text("7 days").tag(7)
      }.pickerStyle(.segmented).labelsHidden().frame(width: 150)
      Spacer()
      Button { move(-days) } label: {
        Label("Previous period", systemImage: "chevron.left")
      }.labelStyle(.iconOnly).disabled(date.timeIntervalSince1970 <= 14 * 86400)
      DatePicker("Ending", selection: Binding(get: { date }, set: select),
        in: Date(timeIntervalSince1970: 14 * 86400)...Date(), displayedComponents: .date)
      Button { move(days) } label: {
        Label("Next period", systemImage: "chevron.right")
      }.labelStyle(.iconOnly).disabled(Calendar.current.isDateInToday(date))
      Button("Today") { select(Date()) }
      Button(action: refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
        .labelStyle(.iconOnly).keyboardShortcut("r")
    }
  }

  @ViewBuilder private func table(_ report: TimelineSnapshot) -> some View {
    let rows = report.rows.filter { !hideGaps || $0.hasData }
    let count = report.rows.reduce(0) { $0 + $1.samples }
    DisclosureGroup(isExpanded: Binding(get: { sessionsExpanded }, set: { open in
      sessionsExpanded = open
      snapshot?.invalidateSessions(expanded: open)
    })) {
      VStack(alignment: .leading, spacing: 4) {
        if let interval = report.sessions.intervalLabel {
          Text(interval).foregroundStyle(.secondary).font(.caption)
        } else if report.sessions.coverage == nil {
          Text("Updating session totals…").foregroundStyle(.secondary)
        }
        ForEach(report.sessions.lines, id: \.self) { line in
          Text(line).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          Button("Session activity…") { UsageMetadata.show() }
          Button("Gemini CLI sessions…") { GeminiSessions.show() }
          Spacer()
          Text("From local scans · independent of interval filters").foregroundStyle(.secondary)
        }
      }.padding(.top, 4).font(.callout).privacySensitive()
    } label: {
      HStack {
        Text(days == 1 ? "AI sessions · selected day" : "AI sessions · selected 7 days").fontWeight(.medium)
        if let coverage = report.sessions.coverage { Text(coverage).foregroundStyle(.secondary) }
      }
    }
    .task(id: report.sessionRequest) {
      guard let request = report.sessionRequest else { return }
      // A single source change can post several synchronous notifications.
      // Drop old results immediately, then read the latest authorized state once.
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      while !Task.isCancelled && sessionsExpanded && snapshot?.sessionRequest == request {
        snapshot?.updateSessions(request, now: Date(), days: days, calendar: .current,
                                 usage: UsageMetadata.overview(from:to:), gemini: GeminiSessions.summary)
        guard snapshot?.sessions.lines.isEmpty == false else { return }
        // Recheck freshness even if an enabled collector fails to notify.
        do { try await Task.sleep(for: .seconds(60)) } catch { return }
      }
    }
    HStack {
      Text(report.hardwareFailed ? "Hardware history unavailable" : "\(count.formatted()) saved hardware " + (count == 1 ? "sample" : "samples"))
        .foregroundStyle(report.hardwareFailed ? Color.orange : Color.primary)
      Spacer()
      Text(report.gitStatus)
    }.font(.callout.weight(.medium))
    HStack(spacing: 8) {
      Text(days == 1 ? "Local hour" : "Local day")
      Spacer(minLength: 0)
      Text("Minutes").frame(width: 99, alignment: .trailing)
        .help("Saved hardware samples / minute slots")
      Text("CPU peak").frame(width: 78, alignment: .trailing)
      Text("RAM mean").frame(width: 100, alignment: .trailing)
      Text("GPU peak").frame(width: 78, alignment: .trailing)
      Text("Commits").frame(width: 70, alignment: .trailing)
      Text("Quota").frame(width: 50)
    }
    .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
    .padding(.leading, 30).padding(.trailing, 10)
    Divider()
    if rows.isEmpty {
      ContentUnavailableView("No recorded intervals", systemImage: "clock",
        description: Text("Show gaps or choose an earlier date to inspect this profile’s history."))
    } else {
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(rows.reversed()) { item in
            TimelineRow(item: item, days: days, hardwareFailed: report.hardwareFailed,
                        gitStatus: report.gitStatus, quotaUnavailable: report.quotaUnavailable)
            Divider()
          }
        }
      }.id(refreshID)
    }
    HStack {
      Toggle("Hide empty intervals", isOn: $hideGaps).toggleStyle(.checkbox)
      Spacer()
      Text("Hardware snapshot · \(report.at.formatted(date: .abbreviated, time: .standard))")
        .foregroundStyle(.secondary)
    }.font(.callout)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Timeline").font(.largeTitle.bold())
        Spacer()
        Button("App activity…") { AppActivity.show() }
        Button("Workflow results…") { WorkflowResults.show() }
        Button("Git activity…") { GitActivity.show() }
        Button("Reports…") { ScheduledReports.show() }
      }
      controls
      if let snapshot {
        table(snapshot)
      } else if failed {
        ContentUnavailableView("Couldn’t load this period", systemImage: "exclamationmark.triangle",
          description: Text("Choose another date or refresh."))
      } else {
        ProgressView("Reading local history…").frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      Text("Expand for details and gaps. Minutes show hardware samples out of possible slots. Quota marks show hourly peaks of weekly limits. App estimates use the latest totals by hour start. Workflows use finish times. Shared timing does not establish cause.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .padding(21)
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalQuotaHistoryCleared"))) { _ in
      snapshot?.clearQuota()
    }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalSessionsChanged"))) { _ in
      if sessionsExpanded { snapshot?.invalidateSessions(expanded: true) }
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
      calendarChanged()
    }
    .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in calendarChanged() }
    .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in calendarChanged() }
    .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in calendarChanged() }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalHardwareImported"))
      .receive(on: RunLoop.main)) { _ in refresh() }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalActivityChanged"))) { _ in
      guard var current = snapshot else { return }
      guard current.advanceActivity(ending: date, days: days, now: Date(), calendar: .current) else {
        refresh()
        return
      }
      current.updateActivity()
      snapshot = current
    }
    .task(id: refreshID) {
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      await load()
    }
  }
}

@MainActor
enum ActivityTimeline {
  private static var window: NSWindow?
  private final class CloseHandler: NSObject, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
      // Release the hosting view and cancel its freshness task on close.
      (notification.object as? NSWindow)?.contentView = nil
    }
  }
  private static let closeHandler = CloseHandler()

  static func historyCleared() {
    window?.close()
    window = nil
  }

  static func show(ending: Date = Date(), days: Int = 1) {
    let panel = window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 855, height: 690),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    panel.title = profileName.map { "Timeline · \($0)" } ?? "Timeline · Ops Local"
    panel.isRestorable = false
    panel.isReleasedWhenClosed = false
    panel.delegate = closeHandler
    let host = NSHostingView(rootView: TimelineViewContent(ending: ending, days: days))
    host.sizingOptions = []
    let size = panel.contentLayoutRect.size
    panel.contentView = host
    panel.contentMinSize = NSSize(width: 770, height: 480)
    panel.setContentSize(size)
    if window == nil { panel.center() }
    window = panel
    NSApp.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
  }

  #if OPS_TEST
  static func test() {
    do { try fixtures() } catch { fatalError("Timeline fixture failed: \(error)") }
  }

  private static func fixtures() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    func day(_ month: Int, _ day: Int) -> Date {
      calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
    }
    let now = day(11, 2)
    let spring = TimelineInterval.periods(ending: day(3, 8), days: 1, now: now, calendar: calendar)
    let fall = TimelineInterval.periods(ending: day(11, 1), days: 1, now: now, calendar: calendar)
    precondition(spring.count == 23 && fall.count == 25)
    let week = TimelineInterval.periods(ending: day(11, 1), days: 7, now: now, calendar: calendar)
    precondition(week.count == 7 && week.last?.slots == 1500)
    precondition(zip(week, week.dropFirst()).allSatisfy { $0.end == $1.start })
    let start = fall[0].start
    let partial = TimelineInterval.periods(ending: now, days: 1,
      now: Date(timeIntervalSince1970: Double(start + 3600)), calendar: calendar)
    precondition(partial.count == 2 && partial[0].slots == 60 && partial[1].slots == 1)
    var sessions = TimelineSessions()
    var usageReads = 0, geminiReads = 0
    let enabled = UsageMetadataSummary(provider: "Example", events: 2, sessions: 1, tokens: 0,
                                       incomplete: 1, updated: now)
    sessions.read(week, now: now, usage: { from, to in
      usageReads += 1
      precondition(from == day(10, 26) && to == now)
      return [enabled]
    }, gemini: { from, to in
      geminiReads += 1
      precondition(from == day(10, 26) && to == now)
      return "Gemini CLI · Scan stale"
    })
    precondition(usageReads == 1 && geminiReads == 1 && sessions.lines.count == 2)
    precondition(sessions.lines[0].contains("0 tokens") && sessions.lines[0].contains("Partial"))
    precondition(sessions.lines[1].contains("Scan stale"))
    var priced = enabled
    priced.priced = 1
    priced.estimate = 0.0003
    precondition(TimelineSessions.line(priced).contains("<$0.01 est. (1/2 priced)"))
    precondition(!TimelineSessions.line(enabled).contains("priced"))
    var incomplete = enabled
    incomplete.incomplete = 2
    precondition(!TimelineSessions.line(incomplete).contains("0 tokens"))
    incomplete.status = "Scan stale"
    precondition(TimelineSessions.line(incomplete) == "Example · Scan stale")
    sessions.read(week, now: now, usage: { _, _ in [] }, gemini: { _, _ in nil })
    precondition(sessions.lines.isEmpty && sessions.coverage == "No enabled session sources")
    sessions.read(fall, now: now, usage: { from, to in
      precondition(to.timeIntervalSince(from) == 25 * 3600)
      return [UsageMetadataSummary(provider: "Example", updated: now)]
    }, gemini: { _, _ in nil })
    precondition(sessions.lines.first?.contains("No matching events") == true)
    sessions.read(week, now: now.addingTimeInterval(28 * 86400), usage: { from, to in
      precondition(to.timeIntervalSince(from) == 2 * 86400)
      return [enabled]
    }, gemini: { _, _ in nil })
    precondition(sessions.coverage?.contains("Partial range") == true)
    sessions.read(spring, now: now, usage: { _, _ in fatalError() }, gemini: { _, _ in fatalError() })
    precondition(sessions.lines.isEmpty && sessions.coverage?.contains("Outside") == true)
    // Repeated local hours must not share either source. Revocation clears both.
    var activity = Array(fall[1...3])
    let boundary = Date(timeIntervalSince1970: Double(activity[1].start))
    for i in activity.indices {
      activity[i].updateActivity(apps: { from, to in
        from <= boundary && boundary < to ? (45, 1) : nil
      }, runs: { from, to in
        let finish = boundary.addingTimeInterval(-1)
        return from <= finish && finish < to ? (0, 1, 4) : nil
      })
    }
    precondition(activity.map(\.hasData) == [true, true, false])
    precondition(activity[0].appLabel == nil && activity[0].workflowLabel == "0 passed · 1 failed · incomplete results")
    precondition(activity[1].workflowLabel == nil && activity[1].appTime?.seconds == 45)
    precondition(activity[1].appLabel?.hasSuffix("1 app") == true)
    var daily = week.last!
    daily.updateActivity(apps: { _, _ in (3601, 2) }, runs: { _, _ in (1, 0, 0) })
    precondition(daily.appLabel?.hasSuffix("2 apps") == true && daily.workflowLabel == "1 passed · 0 failed")
    daily.updateActivity(apps: { _, _ in nil }, runs: { _, _ in nil })
    precondition(!daily.hasData && daily.appLabel == nil && daily.workflowLabel == nil)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let history = History(directory: root, clock: { Int(now.timeIntervalSince1970) })
    precondition(history.record(["at": start - 1, "cpu": 77]))
    precondition(history.record(["at": start, "cpu": 0, "gpu": 0, "ram_adjusted": 8]))
    precondition(history.record(["at": start + 60, "cpu": 40, "ram_adjusted": 10]))
    precondition(history.record(["at": start + 3600, "cpu": 90]))
    precondition(history.record(["at": Int(now.timeIntervalSince1970), "cpu": 99]))
    var rows = try TimelineInterval.hardware(fall, from: history)
    precondition(rows[0].cpu.mean == 20 && rows[0].cpu.peak == 40)
    precondition(rows[0].memory.mean == 9 && rows[0].gpu.peak == 0 && rows[0].gpu.count == 1)
    precondition(rows[1].samples == 1 && rows[1].cpu.peak == 90 && rows[1].gpu.peak == nil)
    precondition(rows.last?.samples == 0 && !rows[2].hasData)
    let first = start / 60
    let git = [first - 1: 99, first: 1, first + 59: 2, first + 60: 3]
    let peaks = [first: ["Codex": 0.0], first + 60: ["Codex": 74.0]]
    rows[0].merge(git: git, peaks: peaks)
    rows[1].merge(git: git, peaks: peaks)
    precondition(rows[0].commits == 3 && rows[0].quotas["Codex"] == 0)
    precondition(rows[1].commits == 3 && rows[1].quotas["Codex"] == 74)
    var published = TimelineSnapshot(rows: rows, hardwareFailed: false, gitStatus: "Git", quotaUnavailable: false, at: now)
    // Opening, a burst of notifications and immediate collapse must leave
    // no readable stale request. Only the last ticket may run either reader.
    var rolling = TimelineSnapshot(rows: partial, hardwareFailed: false, gitStatus: "Git",
                                   quotaUnavailable: true, at: Date(timeIntervalSince1970: Double(start + 3600)))
    let later = Date(timeIntervalSince1970: Double(start + 4000))
    let finish = later.addingTimeInterval(-5)
    func results(_ from: Date, _ to: Date) -> (passed: Int, failed: Int, unknown: Int)? {
      from <= finish && finish < to ? (0, 1, 0) : nil
    }
    rolling.rows[1].updateActivity(apps: { _, _ in nil }, runs: results)
    precondition(rolling.rows[1].workflows == nil)
    precondition(rolling.advanceActivity(ending: later, days: 1, now: later, calendar: calendar))
    rolling.rows[1].updateActivity(apps: { _, _ in nil }, runs: results)
    precondition(rolling.rows[1].workflows?.failed == 1 && rolling.rows[1].slots == 1)
    precondition(rolling.rows[1].activityEnd == start + 4001)
    precondition(!rolling.advanceActivity(ending: later, days: 1, now: later.addingTimeInterval(3600), calendar: calendar))
    var currentWeek = TimelineSnapshot(rows: TimelineInterval.periods(ending: later, days: 7, now: finish.addingTimeInterval(-1), calendar: calendar),
                                      hardwareFailed: false, gitStatus: "Git", quotaUnavailable: true, at: finish)
    precondition(currentWeek.advanceActivity(ending: later, days: 7, now: later, calendar: calendar))
    currentWeek.rows[6].updateActivity(apps: { _, _ in nil }, runs: results)
    precondition(currentWeek.rows[6].workflows?.failed == 1)
    precondition(!currentWeek.advanceActivity(ending: later, days: 7, now: finish, calendar: calendar))
    var historical = TimelineSnapshot(rows: fall, hardwareFailed: false, gitStatus: "Git",
                                      quotaUnavailable: true, at: now)
    precondition(historical.advanceActivity(ending: later, days: 1, now: now, calendar: calendar))
    precondition(historical.rows.last?.activityEnd == Int(now.timeIntervalSince1970))
    rolling.invalidateSessions(expanded: true)
    let obsolete = rolling.sessionRequest!
    rolling.invalidateSessions(expanded: true)
    rolling.updateSessions(obsolete, now: later, days: 1, calendar: calendar,
                           usage: { _, _ in fatalError() }, gemini: { _, _ in fatalError() })
    let current = rolling.sessionRequest!
    rolling.updateSessions(current, now: later, days: 1, calendar: calendar,
      usage: { from, to in
        precondition(from.timeIntervalSince1970 == Double(start) && to == later.addingTimeInterval(1))
        return [enabled]
      }, gemini: { _, _ in nil })
    precondition(rolling.sessions.lines.count == 1 && rolling.sessions.intervalLabel != nil)
    rolling.invalidateSessions(expanded: false)
    precondition(rolling.sessions.lines.isEmpty && rolling.sessions.range == nil && rolling.sessionRequest == nil)
    rolling.updateSessions(current, now: later, days: 1, calendar: calendar,
                           usage: { _, _ in fatalError() }, gemini: { _, _ in fatalError() })
    published.clearQuota()
    precondition(published.quotaUnavailable && published.rows.allSatisfy { $0.quotas.isEmpty })
    precondition(published.rows[1].commits == 3 && published.rows[1].cpu.peak == 90)
    rows[1].merge(git: nil, peaks: nil)
    precondition(rows[1].commits == nil && rows[1].quotas.isEmpty)
    rows[2].merge(git: [first + 120: 1], peaks: nil)
    precondition(rows[2].hasData && rows[2].samples == 0)
    let missing = GitActivityCounts(repositories: 0, unavailable: 1, perMinute: [:])
    precondition(TimelineSnapshot.gitLabel(missing).contains("Incomplete"))
    let noSelection = GitActivityCounts(repositories: 0, unavailable: 0, perMinute: [:])
    precondition(TimelineSnapshot.gitLabel(noSelection).contains("No repositories"))
    let one = GitActivityCounts(repositories: 1, unavailable: 0, perMinute: [first: 1])
    precondition(TimelineSnapshot.gitLabel(one).contains("1 commit in 1 repository"))
    published.sessions.read(rows, now: now, usage: { _, _ in [enabled] }, gemini: { _, _ in "Gemini CLI" })
    precondition(published.sessions.lines.count == 2)
    published.sessions.read(rows, now: now, usage: { _, _ in [] }, gemini: { _, _ in nil })
    published.finishGit(one, peaks: nil)
    precondition(published.sessions.lines.isEmpty && published.rows[0].commits == 1)
    precondition(published.quotaUnavailable && published.rows[0].quotas.isEmpty)
    calendar.timeZone = TimeZone(identifier: "America/Santiago")!
    let gap = day(9, 6)
    precondition(calendar.component(.hour, from: gap) == 1)
    let shortDay = TimelineInterval.periods(ending: gap, days: 1, now: now, calendar: calendar)
    precondition(shortDay.count == 23 && shortDay.last?.end == Int(day(9, 7).timeIntervalSince1970))
    let shortWeek = TimelineInterval.periods(ending: gap, days: 7, now: now, calendar: calendar)
    precondition(shortWeek.count == 7 && shortWeek.first?.start == Int(day(8, 31).timeIntervalSince1970))
    precondition(shortWeek.last?.end == shortDay.last?.end && shortWeek.last?.slots == 1380)
    calendar.timeZone = TimeZone(identifier: "Australia/Lord_Howe")!
    for (date, minutes) in [(day(4, 5), 1470), (day(10, 4), 1410)] {
      let halfHour = TimelineInterval.periods(ending: date, days: 1, now: now, calendar: calendar)
      precondition(halfHour.map(\.slots).reduce(0, +) == minutes)
      precondition(zip(halfHour, halfHour.dropFirst()).allSatisfy { $0.end == $1.start })
    }
    calendar.timeZone = TimeZone(identifier: "Asia/Kathmandu")!
    let fractional = TimelineInterval.periods(ending: day(10, 30), days: 1, now: now, calendar: calendar)
    precondition(fractional.count == 24 && fractional[0].start % 3600 == 900)
    var offset = fractional[0]
    offset.merge(git: [offset.start/60: 2, offset.end/60: 2], peaks: nil)
    precondition(offset.commits == 2)
    rows[0].updateActivity(apps: { _, _ in (3568, 2) }, runs: { _, _ in (5, 1, 2) })
    let host = NSHostingView(rootView: TimelineRow(item: rows[0], days: 1,
      hardwareFailed: false, gitStatus: "Git", quotaUnavailable: false))
    host.sizingOptions = []
    host.frame = NSRect(x: 0, y: 0, width: 728, height: 104)
    host.layoutSubtreeIfNeeded()
    print("Timeline passed 23/25-hour days, midnight gaps, half-hour transitions, sparse hardware, Git and quota boundaries, open workflow ranges, session refresh coalescing, price coverage, optional activity and revocation, measured zero and missing readings.")
  }
  #endif
}
